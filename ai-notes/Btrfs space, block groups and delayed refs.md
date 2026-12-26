How btrfs accounts for space, reserves it, allocates and frees extents and block groups, runs delayed refs, and charges qgroups, with the owner of every byte on every error path; read it before touching space-info.c, block-rsv.c, delalloc-space.c, block-group.c, extent-tree.c, delayed-ref.c, free-space-*.c, discard.c, qgroup.c or the chunk allocation in volumes.c, or any error path between a reservation and a finished ordered extent.

The steps of the commit are in `Btrfs transactions and the commit.md`, snapshot deletion and the remap tree in `Btrfs relocation, backrefs, snapshots and send.md`, and lock order in `Btrfs locking and waiting rules.md`.

## Counters of struct btrfs_space_info

There is one space_info per type: DATA, METADATA, SYSTEM, or DATA|METADATA when mixed (7.3: also METADATA_REMAP with the remap tree feature, 0b4d29fa98ca). `space_info->lock` protects the counters.

| Field | Meaning |
|---|---|
| `total_bytes` | sum of block group lengths, logical (7.3: without block groups whose device extents are gone after remapping) |
| `bytes_used` | allocated by extent items, changed only when a delayed ref runs (or by log replay) |
| `bytes_reserved` | taken from a block group's free space by the allocator, extent item not yet inserted |
| `bytes_pinned` | freed in this transaction, but the last committed trees still refer to it |
| `bytes_may_use` | promised to a reservation, with no address yet |
| `bytes_readonly` | the unused part of read-only block groups, plus the super block stripes (`bytes_super`) |
| `bytes_zone_unusable` | zoned: freed or skipped space behind the write pointer, and zone capacity that is missing from the zone size |

- An allocated, pinned or reserved byte must be in exactly one of the counters from `bytes_used` to `bytes_zone_unusable`. Every transition moves it under one hold of `space_info->lock`, or first adds and then subtracts.
- `bytes_may_use` and `bytes_pinned` change only through the `btrfs_space_info_update_*()` helpers, which warn and clamp to 0 on underflow. `bytes_zone_unusable` has such a helper too, but `btrfs_free_reserved_bytes()` and the zone reset in zoned.c change it directly. `bytes_used`, `bytes_reserved` and `bytes_readonly` are plain u64 and wrap silently.
- Whoever lowers a counter or raises `total_bytes` must call `btrfs_try_granting_tickets()` before it drops the lock, or `btrfs_return_free_space()`, which first refills the global reserve. Otherwise waiters sleep although there is space.
- `max_extent_size` caches the largest hole seen at the last ENOSPC. Code that returns free space must reset it to 0, or later allocations fail early.
- **Sub-groups** exist on zoned filesystems only: `sub_group[0]` of DATA is DATA_RELOC, and that of METADATA is TREELOG. Each is a complete space_info with its own counters, block groups and tickets, but it isn't on `fs_info->space_info`, so a loop over that list misses it. `btrfs_clear_space_info_full()`, `btrfs_reclaim_sweep()` and `force_metadata_allocation()` see only primaries.
- A reservation and its release must use the same space_info. `data_sinfo_for_inode()` and `treelog_rsv.space_info` choose the sub-group.

## Life of a data byte

1. `btrfs_check_data_free_space()` adds it to `bytes_may_use`, then reserves qgroup data. If the qgroup part fails, the function undoes everything itself, and frees and clears `*reserved`. `btrfs_alloc_data_chunk_ondemand()` leaves the qgroup out. `btrfs_delalloc_reserve_space()` undoes the data part itself if the metadata part fails.
2. `btrfs_reserve_extent()` -> `btrfs_add_reserved_bytes()` moves `ram_bytes` out of `bytes_may_use` and `num_bytes` into `bytes_reserved` and `bg->reserved` (and `bg->delalloc_bytes` for delalloc). (They differ with compression.) An ENOSPC retry halves `num_bytes` and lowers `ram_bytes` to it, so use only the returned length.
3. `btrfs_alloc_reserved_file_extent()` creates a delayed ref head with `must_insert_reserved`. From here the head owns the reserved bytes.
4. When the head runs, `alloc_reserved_extent()` removes the range from the free space tree, and `btrfs_update_block_group()` moves it from reserved to used.
5. When the last ref goes, `do_free_extent_accounting()` deletes csums, records the simple quota delta, adds the range to the free space tree, and moves used to pinned. The range is marked in `transaction->pinned_extents`.
6. After the super block is written, `btrfs_finish_extent_commit()` discards the range if the mount option says so, and unpins it. The bytes go to `bytes_readonly` if the block group is read-only, to `bytes_zone_unusable` if zoned, and otherwise to the in-memory free space.

| State of the byte | Undo with | Trap |
|---|---|---|
| after 1 | `btrfs_free_reserved_data_space()` (may_use and qgroup), or `btrfs_free_reserved_data_space_noquota()` (may_use only) | |
| after 2 | `btrfs_free_reserved_extent(start, len, is_delalloc)`, plus the qgroup data by hand | using a `btrfs_free_reserved_data_space*()` function here lowers `bytes_may_use` a second time, and leaks `bytes_reserved` |
| after 3 or 4 | nothing: abort, or drop the ref with `btrfs_free_extent()` | freeing the reserved extent as well gives the range to two owners |

- `is_delalloc` must have the same value in the reserve and the free, or `bg->delalloc_bytes` is wrong forever.
- For data, `btrfs_reserve_extent()` leaves `bg->reservations` raised. The caller must call `btrfs_dec_block_group_reservations()` once the ordered extent exists, and also on error. Relocation waits for this counter, so that it sees either the reservation or the ordered extent. For metadata the function drops it itself.
- `btrfs_finish_one_ordered()` frees the extent on error only if `btrfs_alloc_reserved_file_extent()` didn't happen (`clear_reserved_extent`), and never for NOCOW or PREALLOC ordered extents, which own no reserved extent.

## Accounting through extent bits

`btrfs_set_delalloc_extent()` and `btrfs_clear_delalloc_extent()` run inside `set_extent_bit()` and `clear_extent_bit()` of the inode's io_tree, under its spinlock.

- Setting EXTENT_DELALLOC raises `outstanding_extents` by the number of maximal extents in the range, and `delalloc_bytes`. Clearing it always lowers both, so a leaked bit is a leaked reservation.
- EXTENT_CLEAR_META_RESV and EXTENT_CLEAR_DATA_RESV are requests to the clear, not stored bits, and work only where EXTENT_DELALLOC is being cleared. The first releases `csum_bytes` and the inode's reserve, the second `bytes_may_use` (not where EXTENT_NORESERVE is set, nor for free space inodes and the data reloc tree). EXTENT_DO_ACCOUNTING is both. Neither frees qgroup data: call `btrfs_qgroup_free_data()` yourself.
- What to clear in an error path of `cow_file_range()` and similar code:

| Part of the range | Clear with EXTENT_DELALLOC | Also do |
|---|---|---|
| ordered extent exists | neither RESV bit | mark the ordered extent as failed or finished; it frees everything else |
| extent reserved, no ordered extent | CLEAR_META_RESV, EXTENT_DELALLOC_NEW, EXTENT_DEFRAG | `btrfs_free_reserved_extent()`, `btrfs_dec_block_group_reservations()`, `btrfs_qgroup_free_data()` |
| not reached yet | CLEAR_META_RESV, CLEAR_DATA_RESV, EXTENT_DELALLOC_NEW, EXTENT_DEFRAG | `btrfs_qgroup_free_data()` |

- NOCOW writes pass CLEAR_DATA_RESV on success too, because no new extent takes over `bytes_may_use`. If a NOCOW write fails before its ordered extent exists, CLEAR_META_RESV is needed as well, since nothing else will release `csum_bytes` and the inode's reserve. `nocow_one_range()` forgets it in both trees (fixed after 7.3 by a36ef88035bc).
- Clear EXTENT_DELALLOC before the ordered extent is finished or cleaned up. In the other order the inode's reserve is recomputed while `outstanding_extents` is still 1, and nothing shrinks it later; `btrfs_destroy_inode()` then warns.

## Per-inode delalloc reserve

- `btrfs_calculate_inode_block_rsv_size()` computes the size of `inode->block_rsv` under `inode->lock` from `outstanding_extents` and `csum_bytes`. Recompute it after every change to these two and, when they fall, release the excess.
- Protocol for `outstanding_extents`: `btrfs_delalloc_reserve_metadata()` adds n; setting EXTENT_DELALLOC adds its own; `btrfs_delalloc_release_extents()` takes the first n back. The last call must follow every successful reserve, on success and on error. Creating an ordered extent adds 1, clearing EXTENT_DELALLOC takes away the delalloc part, and `btrfs_remove_ordered_extent()` takes away the 1.
- `btrfs_delalloc_release_metadata()` lowers `csum_bytes`. It is for errors before an ordered extent exists, and for the removal of the ordered extent. Its `qgroup_free` is true when nothing was written (free the PREALLOC reservation), and false when the metadata was written (convert it to PERTRANS).

## Life of a metadata byte

- Bytes in any `block_rsv->reserved` are already in `bytes_may_use`. `btrfs_alloc_tree_block()` takes a node's worth out of the reserve with `btrfs_use_block_rsv()`, and then `btrfs_reserve_extent()` turns may_use into reserved.
- `btrfs_unuse_block_rsv()` gives the bytes back to the reserve, so it is right only if `btrfs_reserve_extent()` failed. After a success the correct undo is `btrfs_free_reserved_extent()` alone. Both trees do both on the later error paths (fixed by 4c929dbbced16, in this fork).
- Log tree blocks get no delayed ref and no extent item. They stay in `bytes_reserved` until the log is freed.
- `btrfs_free_tree_block()` can return a block of the current transaction to the free space at once ("Btrfs trees, paths and extent buffers.md" says when). Otherwise a freed block is pinned.
- `btrfs_pin_extent()` takes bytes that are reserved. `btrfs_pin_extent_for_log_replay()` takes bytes that nothing accounts for, and removes them from the free space.

## Block reserves

| Reserve | Used by |
|---|---|
| global | root, dev and quota trees; last resort for others in the same space_info |
| trans | the handle's reservation, one shared object for all handles; `trans->bytes_reserved` is the handle's part |
| delayed refs | extent, csum, free space, block group and raid stripe trees |
| delayed inode | delayed items and inode updates |
| delalloc | one per inode |
| chunk | chunk tree, filled only by `reserve_chunk_space()` |
| treelog | log trees |
| remap (7.3) | remap tree |
| empty | roots without a reserve; its size is 0, so each block is reserved on the spot |
| temp | private ones, for example truncate, with `failfast`: `-ENOSPC` instead of falling back |

- `get_block_rsv()` uses `trans->block_rsv` for shareable roots, the uuid tree, and the csum tree while `trans->adding_csums` is set. Other roots use `root->block_rsv`.
- Order in `btrfs_use_block_rsv()`: the reserve; `-ENOSPC` if failfast; for the global one, recompute its size once; a NO_FLUSH reservation; the global reserve if it has the same space_info; and FLUSH_EMERGENCY, which ignores `bytes_may_use`. 7.3: log trees stop before the global reserve, and the fsync falls back to a commit (40f2b11c1b7c).
- `btrfs_block_rsv_release()` hands excess to the delayed refs reserve first if that one isn't full (excess of the delayed refs reserve goes to the global one), and only the rest leaves `bytes_may_use`.
- The global reserve is sized from the used bytes of the root, extent, csum, free space, block group and raid stripe trees, with a minimum, and up to 512M. `btrfs_update_global_block_rsv()` may push `bytes_may_use` beyond the available space, and that is intended.
- The delayed refs reserve: adding refs must be followed by `btrfs_update_delayed_refs_rsv()`, which raises `size` and moves what the handle has in `trans->delayed_rsv`. Each node that is run, merged away or cancelled releases one unit. New and dirty block groups add units too, through `btrfs_inc_delayed_refs_rsv_bg_inserts()` and `btrfs_inc_delayed_refs_rsv_bg_updates()`, and whoever takes a block group off `dirty_bgs` or `new_bgs` must do the matching decrement.
- `btrfs_delayed_refs_rsv_refill()` refills at most one unit per call. 7.3, zoned: it returns `-EAGAIN` if the reserve's size is above half of the usable metadata (7bcb04de982f), which `start_transaction()` and `btrfs_truncate_inode_items()` handle. Its kernel-doc stands above `btrfs_zoned_cap_metadata_reservation()` by mistake.

## Tickets and flushing

| Flush mode | Waits | May do |
|---|---|---|
| NO_FLUSH | no | nothing; for atomic or nowait callers, or with reclaim-critical locks held |
| FLUSH_EMERGENCY | no | ignores may_use; only from `btrfs_use_block_rsv()` |
| FLUSH_LIMIT | flushes itself | delayed items, chunk allocation; allowed inside a transaction |
| FLUSH_EVICT | flushes itself | the above, delayed refs, delalloc, commit; may steal from the global reserve; no handle |
| FLUSH_FREE_SPACE_INODE | flushes itself | data chunk allocation only |
| FLUSH_DATA, FLUSH_ALL | async worker, killable | everything; no handle |
| FLUSH_ALL_STEAL | async worker, killable | the same, then steals from the global reserve; for operations that free space |
| FLUSH_ZONED_RELOCATION (7.3, 814c3b4ea357) | flushes itself | data chunk allocation only, as it must not start another relocation; used by data relocation on zoned |

- What a waiter may hold, above all no handle in a mode that can commit, is in `Btrfs locking and waiting rules.md`.
- NO_FLUSH, FLUSH_ALL and FLUSH_ALL_STEAL yield to any waiting ticket. The other modes yield only to `priority_tickets`.
- Tickets live on the waiter's stack. After a ticket is granted or failed, nobody else may touch it. `bytes == 0` means granted, and an error may be set only while `bytes > 0`; a ticket with both leaks its bytes, because the caller sees the error. 7.3 sets the result and wakes the waiter in `remove_ticket()`, under `ticket->lock` (f912f0af13ae, 50a51b53782a). In 6.18, `space_info->lock` protects the ticket, and the callers set the fields.
- The async workers serve only DATA and METADATA with their sub-groups. On SYSTEM and METADATA_REMAP space_infos use NO_FLUSH: a normal ticket there is never served.
- `btrfs_async_reclaim_metadata_space()` goes through `enum btrfs_flush_state` in order and restarts whenever a ticket was granted (`tickets_id`). After more than two cycles without progress `maybe_fail_all_tickets()` fails or steals. The data worker allocates chunks until `full` is set, then goes through `data_flush_states`.

**Overcommit** (`btrfs_can_overcommit()`, `calc_available_free_space()`) is only for metadata and system, never for data or mixed. It lets reservations exceed `total_bytes` by a part of the unallocated space, after subtracting one data chunk.

- Unallocated space is `fs_devices->per_profile_avail[]`, from a simulated allocation (2672a26a7551, in this fork, but not in 6.18.y, which keeps the array up to date without using it, and divides `free_chunk_space` by the profile's factor, which is wrong on uneven devices). FLUSH_ALL may use an eighth of it in 6.18; in 7.3, FLUSH_ALL and FLUSH_ALL_STEAL may use 1/64 (574d93fc62e2). All other modes may use half.
- `Btrfs devices, RAID, scrub and bios.md` says who must update it. U64_MAX means unknown (always on zoned, or after `-ENOMEM`); callers then use the old estimate.

**Preemptive reclaim** is for the metadata primary only and does nothing while tickets wait, so it can't be what unblocks them.

**Periodic and dynamic reclaim** (`btrfs_reclaim_sweep()`) covers all primary space_infos but SYSTEM. A sweep queues a group below the threshold only if `bg->reclaim_mark` is still set from the sweep before; an allocation in the group clears the mark.

## Block group references and lists

- References: 1 for the rbtree; 1 for `bg_list`, whichever list that is (`new_bgs`, `unused_bgs`, `reclaim_bgs`, `deleted_bgs`, a retry list, 7.3: `fully_remapped_bgs`); 1 each for `dirty_list`, `io_list`, the caching control, the discard list, a cluster, and the list of active zones. The space_info's list holds none.
- `unused_bgs_lock` protects `bg_list`, except that `new_bgs` belongs to the handle. BLOCK_GROUP_FLAG_NEW keeps `btrfs_mark_bg_unused()` from stealing a group off `new_bgs`. Moving between lists keeps the reference.
- `btrfs_make_block_group()` must set `bg->space_info` before the group is in the rbtree, where others find it, and before it adds free space. 6.18 gets the second wrong, which on zoned can dereference NULL (776924b2d9c4, in this fork).
- **Read-only** is a counter, `bg->ro`. `inc_block_group_ro()` moves the free part (and zone_unusable) to `bytes_readonly`; `btrfs_dec_block_group_ro()` moves it back. While `ro` is raised, every byte that becomes free must go to `bytes_readonly`, as `btrfs_free_reserved_bytes()` and `unpin_extent_range()` do. A group with `swap_extents` can't become read-only (`-ETXTBSY`). Call `btrfs_inc_block_group_ro()` without a handle: unless the mount is read-only, it joins a transaction and may wait for a commit.
- **Caching**: `caching_thread()` reads commit roots under `commit_root_sem`, from the v1 cache if enabled, then from the free space tree, and otherwise from the extent tree. An error in the free space tree gives CACHE_ERROR; there is no fallback to the extent tree. Zoned groups are never cached this way. Before a range is pinned or excluded, the group must be cached at least up to it, or the range is later added as free.
- **Size classes** (data, not zoned): up to 128K, up to 8M, larger. The first allocation sets the class, and a group that becomes empty loses it. Under pressure (LOOP_WRONG_SIZE_CLASS) an allocation may enter a group of another class. `btrfs_add_reserved_bytes()` returns `-EAGAIN` if another task set a different class or the group became read-only. Nothing is reserved then, and the allocator must go on searching.
- Dirty groups: `update_block_group_item()` skips the write if nothing changed since `last_used` (6.18: `commit_used`). `-ENOENT` means that another handle hasn't inserted the item yet. The commit's critical section then waits until it is the only writer and tries once more; only a second `-ENOENT` aborts.

**Removal** (`btrfs_delete_unused_bgs()`, under `reclaim_bgs_lock`):

1. Check under `groups_sem` for write, `space_info->lock` and `bg->lock` that nothing is used, reserved or pinned (7.3: nor remapped into it), that `bytes_may_use` doesn't need the space, and that it isn't the last group of its profile. The allocator derives the profile from existing groups, so removing the last one would change the profile of the filesystem. A group that is skipped here leaves the list, and returns only when it is emptied again, so one that was just pinned stays allocated (an open bug).
2. Make it read-only, start a transaction, and remove its range from the pinned extents of the running and the previous transaction under `unused_bg_unpin_mutex`; pinned becomes readonly.
3. With sync discard or on zoned, raise `frozen`. Call `btrfs_remove_chunk()`. A frozen group goes to `trans->transaction->deleted_bgs`; `btrfs_finish_extent_commit()` discards, unfreezes and puts it, and `btrfs_put_transaction()` does the last two after an abort.

- While `frozen` is raised, the chunk map stays, so neither the logical nor the physical range is reused. Trim and scrub rely on it. The last `btrfs_unfreeze_block_group()` of a REMOVED group removes the map. A missing unfreeze loses the space until the next mount.
- With async discard an unused group must be fully trimmed first, so it goes to the discard list and returns from there.

**Reclaim** (6.18: `btrfs_reclaim_bgs_work()`, 7.3: `btrfs_reclaim_block_groups()` with a limit) holds the superblock write guard, the exclusive operation BALANCE and `reclaim_bgs_lock`, which it drops between groups. If relocation fails, the group goes back on the list only without periodic reclaim, or (7.3, zoned) after `-EAGAIN` (e549093c11a2).

## Chunk allocation

- Two phases. Phase 1, `do_chunk_alloc()` under `chunk_mutex`, creates the chunk map and block group in memory and inserts the chunk item. Phase 2, `btrfs_create_pending_block_groups()`, inserts the block group item, device extents and free space tree items when the handle ends or delayed refs run to completion.
- Until phase 2 has run, code that looks up these items must accept `-ENOENT`.
- `btrfs_chunk_alloc()` returns 1 if it allocated, 0 if it wasn't needed, and a negative error. It returns `-ENOSPC` at once if `trans->allocating_chunk` is set, for SYSTEM, and if a chunk is needed but `space_info->full` is set.
- Reserve system space before every change to the chunk tree, and call `btrfs_trans_release_chunk_metadata()` after it. Code that holds `chunk_mutex` (chunk allocation and removal) calls `check_system_chunk()`, which asserts the mutex. All other code calls `btrfs_reserve_chunk_metadata()`, which takes and drops the mutex itself, so calling it with the mutex held deadlocks. Both create a system chunk if needed but swallow errors, so the chunk tree change can still fail with `-ENOSPC`; `do_chunk_alloc()` and `btrfs_remove_chunk()` then create a system chunk themselves and retry once.
- System chunks also go to the superblock's `sys_chunk_array`. If that is full (seen after many chunk allocations in one transaction), the result is `-EFBIG` and an abort.
- `full` is set after a failed allocation. Only a new or grown device, removed device extents, a commit with BTRFS_TRANS_HAVE_FREE_BGS, or a new block group clear it. On zoned sub-groups only the last one does.
- The hole search, and why `bg->flags` and the chunk item must contain `map->on_disk_type` and not `map->type`, are in `Btrfs devices, RAID, scrub and bios.md`.
- `btrfs_remove_chunk()` removes the device extents before it takes `chunk_mutex`, because COW in the device tree may itself allocate a chunk.

## Allocator (find_free_extent)

- ENOSPC from its chunk allocation only moves the search to the next loop stage; any other error aborts the transaction.
- It can be called with or without a handle: it uses `current->journal_info`, or joins a transaction for the chunk allocation.
- With `delalloc` it holds `bg->data_rwsem` for read during the search. The v1 cache writeout takes it for write.
- Free space that was found and then rejected goes back through `btrfs_add_free_space_unused()`, not `btrfs_add_free_space()`: on zoned the first one rewinds `alloc_offset`, and the second one turns the range into zone_unusable.
- The entries of a cluster are not in the block group's free space tree but still count in `ctl->free_space`.
- Zoned: allocation is only at `alloc_offset`. `fs_info->treelog_bg` and `fs_info->data_reloc_bg` name the dedicated groups. They must be empty when chosen, and no other allocation may enter them, since log and relocation writes have their own order. `-EAGAIN` from the allocator means that a zone must be finished first, and `cow_file_range()` waits for it.

## Free space tree

- It changes together with the extent tree, when a delayed ref runs. On disk, pinned space is therefore free, which is right for the state after the commit.
- `extent_count` must be exact, since conversion and loading return `-EIO` if it isn't. `update_free_space_extent_count()` converts a group to bitmaps above `bitmap_high_thresh` and back 100 extents below it. `bg->free_space_lock` serialises this. 7.3 skips a conversion that fails with `-ENOMEM` (828ec765f796), where 6.18 aborts.
- New groups have BLOCK_GROUP_FLAG_NEEDS_FREE_SPACE, and get their items with the first change or in phase 2, whichever comes first. BLOCK_GROUP_FLAG_FREE_SPACE_ADDED tells a running rebuild to skip them.
- The tree is trusted only with FREE_SPACE_TREE_VALID in `compat_ro_flags`. A writer that doesn't maintain the tree must clear the bit. A missing bit causes a rebuild at the next read-write mount, or, with the block group tree or remap tree features, a refused mount.
- BTRFS_FS_FREE_SPACE_TREE_UNTRUSTED makes caching use the extent tree, until the new tree is in the commit root. A failed rebuild leaves it set on purpose (3565893cc72c, in both trees).
- **While `BTRFS_FS_CREATING_FREE_SPACE_TREE` is set, `btrfs_run_delayed_refs()` returns 0 without running anything, so nothing may commit.** Such a commit writes trees whose blocks have no extent items, and a later drop of one aborts with "unable to find ref byte nr". `btrfs_create_free_space_tree()` keeps the rule by using one transaction. `btrfs_rebuild_free_space_tree()` has used several since 882af9f13e83 and breaks it in both releases; tests showed that the next mount fails. It also doesn't clear FREE_SPACE_TREE_VALID first, so after a crash in the middle a partial tree is trusted. This fork uses one transaction again.

## Free space cache v1

- 6.18 uses the v1 cache if a mount option says so, or without an option if the super block has an active one. 7.3 never does (545e560a5b0f): the options `space_cache` and `space_cache=v1` only warn, and the first read-write mount deletes an existing cache. af8841bbe1f8 and 324ad3a98975 remove the code after 7.3.
- A cache file is valid only if its generation matches the inode item, and `cache_save_setup()` first sets the generation to 0, so that a crash leaves an invalid cache and not a stale one. `load_free_space_cache()` also needs free space equal to length minus used minus `bytes_super`; otherwise the group is cached from the extent tree.
- In memory, `ctl->tree_lock` protects extents and bitmaps. A range that is being trimmed is in neither, but on `trimming_ranges` under `cache_writeout_mutex`, or the cache on disk would lack it.

## Pinned extents and discard

- Unpinning before the super block is on disk would let new data overwrite trees that a crash needs. Only `btrfs_finish_extent_commit()` and the cleanup after an abort unpin, and the latter (`btrfs_error_unpin_extent_range()`) fixes counters without returning free space, so nothing can be allocated over live data.
- Sync discard happens before the unpin, while nobody can allocate the range. Discard errors are not commit errors (7.3: an error from the unpin itself is returned, 2970525f789c).
- Trimming free space (`do_trimming()`): remove the range from the free space, count it as reserved while the bio runs, then add it again with its new trim state. If the group became read-only meanwhile, the bytes go to `bytes_readonly`.
- Async discard: lists are under `discard_ctl->lock`, which nests inside `unused_bgs_lock`. `btrfs_discard_cancel_work()` waits for a running work item, so call it without locks that the worker takes.
- `btrfs_lookup_first_block_group()` returns the group at or after the address, so check the start of the result, as `btrfs_trim_fs()` must.

## Delayed refs

- One head per extent and transaction, in `delayed_refs->head_refs`, with nodes per backref. `delayed_refs->lock` protects the heads, `head->mutex` means that somebody is running the head, and `head->lock` protects its nodes. How to wait for `head->mutex` is in `Btrfs locking and waiting rules.md`.
- `head->ref_mod` is what is still outstanding: the refs in the extent item plus `ref_mod` is the true count, and `btrfs_lookup_extent_info()` depends on that. `head->total_ref_mod` is never reduced by running. For data its sign decides whether csum deletion is reserved (`pending_csums`).
- At insertion a node merges only with one of the same type, root or parent, offset and `seq`. Just before a tree block's head runs, `btrfs_merge_delayed_refs()` merges the others whatever their `seq`, as long as it is below the lowest one that a tree mod log user holds. A node at or above that must stay, or backref walks at that point in time would be wrong. Its head is put back (`-EAGAIN`), and `btrfs_run_delayed_refs()` with U64_MAX loops until the user is gone.
- ADD nodes run before DROP nodes, so that the extent item doesn't vanish between them.
- **must_insert_reserved** means that no extent item exists and the head owns reserved bytes. Running the first node clears the flag, and that code path must then insert the item, or pin the bytes and release the simple quota reservation (`free_head_ref_squota_rsv()`). If ADD and DROP cancel, `cleanup_ref_head()` pins the bytes and deletes csums. After an abort `btrfs_destroy_delayed_refs()` does it.
- `extent_op`: after a successful add the head owns it. If the add fails, the caller frees it. The same holds for the qgroup record, except that the caller frees it if one for this extent existed already.
- Tree blocks: `node->ref_mod` must be 1. A larger value means a wrong count somewhere.
- `btrfs_run_delayed_refs(trans, min_bytes)`: 0 runs what is ready now; U64_MAX runs until nothing is left, and creates pending block groups. Running refs queues more refs, because it changes trees. It aborts the transaction itself on an error.
- `btrfs_ref`: exactly one of `ref_root` and `parent` identifies the backref. `owning_root` is only for simple quotas. `btrfs_init_tree_ref()` and `btrfs_init_data_ref()` set `skip_qgroup` unless `ref_root` is a subvolume, and `mod_root` too if it isn't 0.
- `btrfs_cross_ref_exist()` (NOCOW): a false "shared" only costs a COW, a false "not shared" corrupts a snapshot. When `check_committed_ref()` counts inline refs, it must skip the owner ref of simple quotas.
- 7.3: blocks of the remap tree have delayed refs but no extent items (efcab3176eb2).

## Qgroups

- Modes: disabled, full, simple (squota). Many functions return 0 at once in the wrong mode, so a mode change with reservations outstanding needs `flush_reservations()`.
- `qgroup_lock` (spin) protects the tree of qgroups, their counters and reservations. `qgroup_ioctl_lock` protects configuration changes and `quota_root`; don't start a transaction with it held.

| Reservation | Taken | Ends |
|---|---|---|
| DATA | with EXTENT_QGROUP_RESERVED in the io_tree | `btrfs_qgroup_free_data()` clears the bit and frees, for data that wasn't written; `btrfs_qgroup_release_data()` only clears the bit, and the bytes travel on in `ordered->qgroup_rsv` and the delayed ref head |
| META_PREALLOC | before joining a transaction | freed, or converted |
| META_PERTRANS | by conversion after joining | all freed at once in `commit_fs_roots()` |

- Full mode frees the travelling DATA bytes in the accounting at the commit, simple mode when the head runs (`free_head_ref_squota_rsv()`). Every path that destroys an ordered extent or a head without running it must free them.
- `btrfs_qgroup_reserve_data()` flushes once on `-EDQUOT` and may commit for that, so don't call it with a handle or an extent lock.
- **Full accounting.** Each extent whose refs change needs one record in `dirty_extents` per transaction. `btrfs_qgroup_trace_extent_post()` finds the old roots in the commit roots, and `btrfs_qgroup_account_extents()` finds the new roots at the commit. Code that changes who refers to an extent without a delayed ref (a subtree swap, a snapshot, dropping a shared subtree) must trace the extents itself, or the numbers drift silently.
- `btrfs_qgroup_trace_extent_nolock()` needs an earlier `xa_reserve()`, and returns 1 if a record exists already; the caller then frees its own.
- When tracing costs too much or fails, `qgroup_mark_inconsistent()` stops the accounting until a rescan. That is always legal in full mode, and does nothing in simple mode.
- Rescan: the worker goes through the extent tree's commit root in order. Live accounting skips extents at or above `qgroup_rescan_progress`, and handles those below. Moving the progress without holding both sides consistent counts extents twice or never.
- **Simple mode** charges each extent to the root that allocated it, for its whole life. Data extents need an owner ref item, inserted by `alloc_reserved_file_extent()`; metadata uses the block's owner. Only extents from generation `qgroup_enable_gen` on count. Each delta goes to all ancestors, and `excl` equals `rfer`. 7.3 warns and returns 0 for a missing qgroup, and clamps on underflow (f13342e15dea, 99aacd195141); 6.18 returns `-ENOENT` (not in this fork) and wraps.
- A subvolume's qgroup may go only when its root item is gone, and in simple mode only when its usage is 0, since its extents can outlive it in snapshots.

## Fixes after v7.3 that neither tree has

Judged by subject in each release's log; compare the code before you report one of these as new. `*`: in this fork.

| Commit | Problem |
|---|---|
| 8260573179813 | inode reserve leak in `cow_one_range()` (6.18 has the same order inside `cow_file_range()`) |
| 7458d4a43d21e | wrong range cleaned up after an error in `run_delalloc_nocow()` |
| 81462598d6122 | `btrfs_zero_range()` frees the data reservation twice |
| 3bb5ed05c1ead | the rest of the unused block groups is dropped from the list after one error |
| 94973b2c09147 | block group reference leak between scrub and `btrfs_delete_unused_bgs()` |
| 5612507486cdb, cd5e2d2f2ea2b | system chunk ENOSPC when many groups are deleted |
| b6064073f5e33 * | `space_info->full` and, in 7.3, the per-profile space are stale after a failed shrink |
| 9caa079fe66b1 | periodic reclaim never starts on a growing filesystem |
| d263246fbde6c * | trim of a device replace target |
| a22acd489f3e8, 4b085509c59e7, e9dadc7699246 | zoned: zone_unusable underflow, `alloc_offset` rewound past another allocation, chunk allocation race |
| 58e844c3ba387, b64271a138d60 | qgroup: use after free when enabling fails, removal racing with sysfs |
| 65583d4749af1 | qgroup: `quick_update_accounting()` marks inconsistent without stopping the accounting |
