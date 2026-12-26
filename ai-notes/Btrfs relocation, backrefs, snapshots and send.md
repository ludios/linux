How btrfs moves block groups, walks back references, creates and deletes snapshots, sends subvolumes and shares extents, and what these rely on from each other; read it before touching relocation.c, backref.c, send.c, reflink.c, root-tree.c, `btrfs_drop_snapshot()` or `create_pending_snapshot()`, or any code that reads `root->reloc_root`, `last_snapshot` or commit roots.

## Relocating one block group

- `btrfs_relocate_block_group()` is called with `reclaim_bgs_lock` held and scrub paused. It first waits for `BTRFS_FS_UNFINISHED_DROPS`: a subvolume that was half dropped before the mount must be gone, because relocation would count references that the drop already removed. It refuses block groups with a swapfile (`-ETXTBSY`). For data block groups the caller must hold `sb_start_write()`, or a freeze can deadlock with the ordered extents that relocation creates.
- `reloc_chunk_start()` sets `BTRFS_FS_RELOC_RUNNING` (one relocation at a time, otherwise `-EINPROGRESS`). Call `reloc_chunk_end()` only if it succeeded.
- The block group is made read-only first, and stays so after success. Only then do these waits, in this order, catch every older writer: `btrfs_wait_block_group_reservations()` (data only: space reserved, no ordered extent yet), `btrfs_wait_nocow_writers()` (in-place writes, no ordered extent yet), `btrfs_wait_ordered_roots()` limited to the block group. Each stage hands over to the next, so another order loses writes. Every in-place writer must call `btrfs_inc_nocow_writers()`, which fails on a read-only block group, before it creates its ordered extent.
- The loop calls `relocate_block_group()` until a pass finds no extents. A pass may leave extents behind legitimately (see `replace_file_extents()` below). Each pass, with its merge, holds `cleaner_mutex`, so dead subvolumes can be dropped only between the passes.
- `rc->stage` is MOVE_DATA_EXTENTS in the first pass of a data block group and UPDATE_DATA_PTRS afterwards. Before the change of stage, all writeback of the data reloc inode must have finished, even after an error: `btrfs_reloc_cow_block()` has a `BUG_ON` for a COW of the data reloc tree in UPDATE_DATA_PTRS.
- `prepare_to_relocate()` sets `fs_info->reloc_ctl` and commits, so every subvolume modified later passes through `record_root_in_trans()` again and gets a reloc root. `relocate_block_group()` finds extents in the commit root of the extent tree, and releases the backref cache whenever the transaction id has changed.
- `-EAGAIN` from `relocate_tree_blocks()` means that the metadata reservation was too small: the caller ends the transaction, reserves more and retries the same extent.

## Data extents: the data reloc inode

- `create_reloc_inode()` makes an inode with link count 0 and an orphan item in the data reloc tree, so that a mount after a crash removes it. File offset equals old disk address minus the start of the block group.
- A cluster is a run of up to 128 adjacent extents, with the same owner for simple quotas (`root->relocation_src_root`). `prealloc_file_extent_cluster()` drops the page cache of the range, then preallocates each old extent separately with a minimum size equal to its full size. So each new extent is exactly as long as the old one; `get_new_location()` depends on this and gives `-EUCLEAN` for a nonzero offset or an inline item (6.18: a `BUG_ON`, or no check; a6908f88c9da, 800b51960215).
- `setup_relocation_extent_mapping()` makes the copy work: a pinned extent map points reads at the old disk location, while writeback looks in the tree, finds the prealloc extent and writes there. `relocate_one_folio()` sets `EXTENT_BOUNDARY` at each extent start, so that ordered extents never cross old extents.
- Data is copied as stored, compressed or not, and `btrfs_reloc_clone_csums()` copies the checksum items of the old address instead of computing new ones. A range without checksums gets `EXTENT_NODATASUM` in the inode's io tree, which the read completion consumes. General code in the read and write paths must keep its `btrfs_is_data_reloc_root()` cases.
- `replace_file_extents()` moves the pointers. It runs from `btrfs_reloc_cow_block()` in UPDATE_DATA_PTRS, on the first COW since the last snapshot of a leaf of any shareable tree. Ordinary writers therefore move pointers too, in their own transaction. In a subvolume tree it only trylocks `i_mmap_lock` (shared) and the extent range of a cached inode, and skips the item on contention, since it runs with a leaf locked. It drops the extent maps of what it moves.
- Consequence: the `disk_bytenr` of an extent item can change without any change of the inode item, the item's generation or the file's data. Code that remembers a `disk_bytenr` across an unlock of the leaf must keep the extent range locked, hold `i_mmap_lock` exclusively (shared doesn't help), or be ready for a stale value.

## Tree blocks

- `relocate_tree_blocks()` treats blocks by owner. Blocks of trees that aren't subvolumes, and of the data reloc tree, are simply COWed by `relocate_cowonly_block()`, a search with `cow` set. Others need `build_backref_tree()` and `relocate_tree_block()`.
- `select_one_root()` returns NULL for a block that needs `do_relocation()`, `-ENOENT` for the root of a reloc tree (nothing to do), or a subvolume root: then recording that root in the transaction creates its reloc root, which copies, and so relocates, the root node.
- `do_relocation()` COWs the lowest block through one reloc tree; `btrfs_reloc_cow_block()` stores the new buffer in the backref node through `backref_cache.path[]`. Every other parent is then pointed at the new block, with an added reference, and its old reference is dropped with `btrfs_drop_subtree()`. `finish_pending_nodes()` does this for the upper levels in the same transaction: a pending node must never survive its transaction.

## Reloc roots

- A reloc root has the key (`BTRFS_TREE_RELOC_OBJECTID`, ROOT_ITEM, subvolume id). It is a snapshot of the subvolume's commit root; it shares all blocks below its root at first, and those that are COWed for it carry `BTRFS_HEADER_FLAG_RELOC` and use full back references.
- `btrfs_init_reloc_root()` runs only from `record_root_in_trans()`, under `reloc_mutex`, before the root's first change in the transaction, since it copies `root->commit_root`. A forced recording (`qgroup_account_snapshot()`) must not create one: the root has changed by then and the old commit root's blocks may be freed (cacf35832292, in both trees).
- `create_reloc_root()` sets the subvolume's `last_snapshot` to the generation of the commit root, so that `btrfs_block_can_be_shared()` says yes for all copied blocks. Once `btrfs_copy_root()` has succeeded, every failure must abort the transaction. It refuses a root with `drop_progress` set.
- Reloc roots are never recorded in a transaction themselves. Their subvolume is, and the commit writes their root item through `btrfs_update_reloc_root()`, which finds them only through `root->reloc_root`. If that pointer is cleared while the reloc tree has uncommitted COWs, the root item on disk keeps an old, freed root node.

| Reference | Taken by | Dropped by |
|---|---|---|
| `root->reloc_root` | `btrfs_init_reloc_root()`, `btrfs_reloc_post_snapshot()`, mount recovery | whoever clears the pointer. `clean_dirty_subvols()` hands it to `btrfs_drop_snapshot()`, which consumes it on success only; after failure the caller puts it |
| membership in `rc->reloc_roots` (the reference returned when the root was read) | same functions, `__add_reloc_root()` | `__del_reloc_root()`, only if the root is on a list. Code that took it off the list owns the reference. For roots with refs 0 it moves to `rc->dirty_subvol_roots` and is consumed by the drop |
| subvolume on `rc->dirty_subvol_roots` | `insert_dirty_subvol()` | `clean_dirty_subvols()` |

- `rc->reloc_root_tree` maps the start of the reloc root's commit root node to the root, without a reference. `__update_reloc_root()` must change the key whenever the node changes, or `find_reloc_root()`, and so the backref cache, fails with `-ENOENT`.
- `BTRFS_ROOT_DEAD_RELOC_TREE` on the subvolume means: merged, don't touch `root->reloc_root`. Read the pointer only after `reloc_root_is_dead()` or `have_reloc_root()`, which test the bit and issue `smp_rmb()`, unless `reloc_mutex` or the relocation itself excludes the change. Writers set the bit before the reloc root changes, and `clear_reloc_root()` writes NULL, issues `smp_wmb()`, then clears the bit. When the last reference of a subvolume goes, the bit must be clear (`btrfs_put_root()` warns).
- 7.3: `fs_info->reloc_ctl` is reference counted; use `get_reloc_control()` and `put_reloc_control()`. 6.18 reads it bare, so a COW in another task can use it after a failed relocation freed it (ae2eb64bfd97).

## Merging

- `prepare_to_merge()` sets refs to 1 in each reloc root item and commits. After that a crash leads to a resumed merge. If relocation failed, refs stay 0 and the reloc roots are only dropped.
- `drop_progress` and `drop_level` have two meanings: with refs above 0 the progress of the merge, with refs 0 the progress of the drop. `insert_dirty_subvol()` must therefore zero them when it sets refs to 0.
- `replace_path()` swaps a pointer in the subvolume tree with the one in the reloc tree only if the subvolume's pointer isn't newer than the reloc root's `last_snapshot` (a newer block has been COWed since, so it already lives elsewhere) and both have the same first key. The swap needs four reference changes: each block gains a reference under its new parent and loses the old one. Blocks under the reloc tree are referenced by parent address.
- For qgroups the swap changes nothing in sum, but moves whole subtrees between roots. So the four references skip qgroup tracing, and `btrfs_qgroup_add_swapped_blocks()` records the pair first; the trace happens only if someone later COWs the subvolume block in the same transaction. Another order breaks the qgroup numbers silently.
- After a swap in UPDATE_DATA_PTRS, `invalidate_extent_cache()` must drop the stale extent maps of the range.
- `merge_reloc_root()` ends by COWing the subvolume's root node, then calls `insert_dirty_subvol()`. The comment there that says that there is no reloc_control any more is wrong.
- The end has a fixed order: `merge_reloc_roots()`, `unset_reloc_control()`, one more commit, `clean_dirty_subvols()`, which drops the old trees. At `unset_reloc_control()` every subvolume must have a NULL `reloc_root` or the DEAD bit, because `__update_reloc_root()`, called by a later commit, uses `fs_info->reloc_ctl`.
- A failed merge clears `root->reloc_root` and turns the filesystem read-only. 7.3, zoned only: `-EAGAIN` goes to `abort_reloc_roots()` instead, which turns the remaining reloc roots into roots to drop, and reclaim retries the block group later (e549093c11a2). 6.18 loses the error of `merge_reloc_roots()`.

## What others can see during relocation

- `start_transaction()` reserves one node more (`need_reserve_reloc_root()`, `trans->reloc_reserved`) for the first change of a root. Code that records a root without START pays from `rc->block_rsv`.
- Snapshots: `btrfs_reloc_pre_snapshot()` asks for more space while merging, and `btrfs_reloc_post_snapshot()` gives the snapshot its own reloc root, a copy of the source's, with its refs and progress. So a new reloc root can appear while `merge_reloc_roots()` works; it splices the list again until it is empty.
- Commit root walkers see every change only after a commit. `fs_info->last_reloc_trans`, set in `switch_commit_roots()` while relocation runs, tells them that addresses may have moved.

## Recovery at mount

- `btrfs_recover_relocation()` runs under `cleaner_mutex`, after the orphan cleanup. It reads all reloc root items. Roots with refs 0, or whose subvolume is gone (`mark_garbage_root()`), are only dropped; for the others it attaches `root->reloc_root` and resumes the merge. Then it cleans the orphan inodes in the data reloc tree.
- `rc->reloc_roots` can hold both kinds here, in ascending order of subvolume id. In a normal relocation all roots are of one kind.

## 7.3: relocation with a remap tree

Only with the REMAP_TREE incompat bit, which needs `CONFIG_BTRFS_EXPERIMENTAL`. What the tree means for everyone else is in `Btrfs source map and on-disk structures.md`.

- Items: IDENTITY_REMAP (still at the old address), REMAP (old address and length, payload new address) and REMAP_BACKREF (new address and length, payload old address). Each REMAP has exactly one REMAP_BACKREF of the same length. Every allocated byte of a REMAPPED block group is covered by exactly one of the first two; a miss in `btrfs_translate_remap()` is `-ENOENT` and an I/O error.
- The space that a remap takes in its destination is known only from the free space tree. Code that derives free space from extent items is wrong with this feature.
- `identity_remap_count` must equal the number of identity items of the block group; each split or removal adjusts it.
- Order for one block group: read-only and the waits as above; `move_existing_remaps()` until `remap_bytes` is 0, one commit per remap (one that vanished meanwhile was freed); `start_block_group_remapping()`; then `do_remap_reloc_trans()` for one identity range at a time.
- `start_block_group_remapping()` builds the identity items as the complement of the free space tree. So all delayed refs must have run, and the free space tree must be exact, in the same transaction. It then sets the REMAPPED flag on the block group, chunk map and chunk item, and removes the block group from the free space tree.
- The copy happens under `remap_mutex` with a transaction open. Nothing locks the file ranges: only the read-only flag and the waits keep writers away, and both go by nominal address. After a mount a REMAPPED block group isn't read-only any more, so in-place writes to its extents aren't kept out while `move_existing_remaps()` copies them from another block group.
- Freeing an extent goes through `btrfs_remove_extent_from_remap_tree()`. It returns 1 if it handled the free space (of the destination), and then the caller must not add the nominal range to the free space tree. 0 means that the block group isn't remapped.
- When `identity_remap_count` reaches 0, the block group gets `BLOCK_GROUP_FLAG_FULLY_REMAPPED` and is queued once, for the cleaner (`fully_remapped_bgs`) or for async discard. Then the old stripes are discarded (`btrfs_discard_extent()` with `do_remap` false), and `btrfs_last_identity_remap_gone()` removes the device extents and stripes and commits. After that `map->num_stripes` is 0, and code that uses stripes must expect it. At mount, `btrfs_populate_fully_remapped_bgs_list()` queues what a crash left over.
- That discard is safe only once the transaction that removed the last identity item is committed, since until then the remap tree on disk points at the old stripes. Nothing in 7.3 waits for that commit.
- METADATA_REMAP chunks can't be remapped: `balance_remap_chunks()` makes them read-only and COWs the whole remap tree.

## Backref cache

- `struct btrfs_backref_cache` serves relocation only, always with `is_reloc` set. It describes commit roots, so it needs an open transaction and is worthless after a commit.
- `btrfs_backref_add_tree_node()` handles one block. A SHARED_BLOCK_REF whose parent is the block itself marks the root of a reloc tree. A ref from a root that isn't shareable is `-EUCLEAN`, because `relocate_tree_blocks()` has sent such blocks elsewhere.
- `btrfs_should_ignore_reloc_root()` says that the subvolume's path is useless, because the reloc tree, created in an earlier transaction, already covers the block. The upper nodes of such paths stay in the cache as `detached`.
- An edge belongs to its lower node, and is linked to the upper node only in `btrfs_backref_finish_upper_links()`. Until then only the `pending_edge` and `useless_node` lists know the nodes, so an error must go through `btrfs_backref_error_cleanup()`. A node holds a reference on `node->root` and, while in use, on `node->eb`, with its lock if `locked` is set.

## Resolving walkers

`find_parent_nodes()` collects refs in three trees (`struct preftrees`): direct (parent known), indirect, and indirect without a key. Three modes:

| `ctx->trans` | `ctx->time_seq` | Sees |
|---|---|---|
| NULL | 0 | commit roots, no tree locks, no delayed refs. The caller holds `commit_root_sem`, or a transaction handle that stops the roots from being switched |
| set | from `btrfs_get_tree_mod_seq()` | the state at that sequence: old tree versions through the tree mod log, and delayed refs up to the sequence |
| set | `BTRFS_SEQ_LAST` | current roots without locks or delayed refs. Only for qgroup accounting in the commit. The comment in backref.h that says commit roots is wrong |

- A sequence blocks the running of newer delayed refs and grows the tree mod log. Every exit must call `btrfs_put_tree_mod_seq()` before ending the transaction.
- Counts of merged refs can be 0 or negative once delayed refs are included; 0 means no reference.
- `-ENOENT` from `resolve_indirect_ref()` means that the root is gone or has `BTRFS_ROOT_DELETING`; the ref is kept without a parent and counts as a tree root. So a root id in `ctx->roots` need not be readable any more, and callers treat `-ENOENT` from `btrfs_get_fs_root()` as normal.
- The offset in an EXTENT_DATA_REF wraps below zero after partial clones; `resolve_indirect_ref()` then searches from 0. The items behind one ref can be spread over several leaves. Refs of the data reloc tree are skipped.
- `iterate_extent_inodes()` runs its callbacks with a transaction or `commit_root_sem` held: they must not start a transaction, copy to user space or allocate without `GFP_NOFS`.
- `ctx->refs` nodes hold inode lists in `aux`, to be freed with `free_leaf_list()`, unless `skip_inode_ref_list` was set. After an error `ctx->refs` is NULL.
- `btrfs_is_data_extent_shared()` caches results per tree path. "Not shared" is valid while the root's `last_snapshot` is unchanged, "shared" while `fs_info->last_root_drop_gen` is. So every drop of a tree that isn't a reloc root must set the latter.

## Creating a snapshot

- `btrfs_mksnapshot()` switches NOCOW writers to COW first (`Btrfs file data and the page cache.md`). `snapshot_force_cow` must stay up until the commit has raised `last_snapshot`, otherwise an in-place write changes the snapshot.
- `create_snapshot()` puts a `btrfs_pending_snapshot` on its handle and commits. The committer runs `create_pending_snapshot()` in state COMMIT_DOING, with `reloc_mutex` held. An error that is only stored in `pending->error` (name exists, no space for the reloc tree) fails this snapshot; a returned one aborts the commit. Only while no tree has been modified may an error be of the first kind.
- The order: delayed items first, or the snapshot lacks earlier changes; `record_root_in_trans()` before the new `last_snapshot`, because it may create the reloc root, which sets `last_snapshot` too; then `last_snapshot` becomes the running transaction id, the root item is copied, `btrfs_copy_root()` takes a reference on every child, and `BTRFS_ROOT_FORCE_COW` protects the now shared blocks of the current generation; then the root item, the snapshot's reloc root and the qgroup accounting; the parent's dir item last.
- In 7.3 the live root node can be older than `last_snapshot`, although it is never shared: the copy no longer COWs it first (1fce8eec9f89).
- Anything that adds a reference to existing blocks of a tree must raise the root's `last_snapshot`, the only cheap test for sharing.
- When its owner COWs a shared block, the old block becomes FULL_BACKREF for ever. So the owner in a block's header needn't be a root that references it, or one that still exists.
- `received_uuid`, `stransid` and the related times survive only in a read-only snapshot. So many snapshots can have the same received uuid that the uuid tree item is full, and that `-EOVERFLOW` is ignored on purpose.
- With full qgroups `qgroup_account_snapshot()` performs a small commit without a super block, including `switch_commit_roots()`. Roots changed before it must be recorded again by force, or their later changes in the same transaction never reach the disk.

## Deleting a subvolume

- `btrfs_delete_subvolume()` refuses while `send_in_progress` is not 0 or a swapfile is active. It sets refs to 0 and adds an orphan item in the tree root. The root goes to `dead_roots`, which holds its own reference, when its last inode is evicted, or at mount.
- `btrfs_drop_snapshot()` with `for_reloc` puts the reloc root on success and leaves it to the caller after an error. Without, it hands a dropped root to `transaction->dropped_roots`, and puts it back on `dead_roots` after an error or when it stops early with `-EAGAIN` because the cleaner must sleep. The function's comment has `-EAGAIN` the wrong way round.
- `BTRFS_ROOT_DELETING` keeps walks of current roots away (`resolve_indirect_ref()`; walks of commit roots still enter), and `btrfs_cow_block()` treats a COW in such a tree as an error, since the drop unlocks parents and assumes that nothing changes.
- In DROP_REFERENCE, a block with more than one reference loses only ours. But if this root created it (its generation is above `btrfs_root_origin_generation()`) and `update_ref` is set, the walk first switches to UPDATE_BACKREF for that subtree and converts it to full back references, because those of its children would otherwise name a root that no longer exists. `btrfs_drop_subtree()` uses the walk without this stage.
- A count of 1 can't grow, because only the tree being dropped references the block. A higher count can fall at any time, so it is read again under the block's lock.
- `parent` in a dropped ref must be the parent block's address if that block has FULL_BACKREF, and otherwise 0 with the root's id. The wrong kind gives "unable to find ref byte nr" and an abort.
- `drop_progress` and `drop_level` name the next key to drop, and are saved in the root item before each transaction ends. They may only move forward: everything to the left has lost its references. They change only in DROP_REFERENCE, and `drop_level` is never 0 with a key set. A resumed drop must write back the old values until it drops something; both releases write zeroes (fixed by 99466ea15348, in this fork).
- For a root found dead at mount (`BTRFS_ROOT_DEAD_TREE`), `drop_progress` can lag behind what was really dropped, so `maybe_drop_reference()` skips references until `check_ref_exists()` finds the first that exists.

## Send: a consistent view

- `alloc_path_for_send()` gives a path for commit roots, without tree locks, and with `need_commit_sem`, which clones the leaf under `commit_root_sem`. `btrfs_compare_trees()` instead takes the semaphore itself and drops it around `changed_cb()`. It must not be held while writing to the pipe or reading file data, since the reader of the pipe may need a commit.
- Because the semaphore is dropped, relocation can move blocks, and later transactions can reuse them. `full_send_tree()` and `btrfs_compare_trees()` compare `last_reloc_trans` with the value they saved: if it grew, they search the current key again (`restart_after_relocation()`) and never touch the old nodes. Nodes that must outlive the semaphore are clones. Any new loop over commit roots needs the same check.
- An address from a leaf is valid only while no such commit has happened. `find_extent_clone()` checks this after its walk and falls back to writes with `-ENOENT`; the cache of leaf to roots is emptied when `last_reloc_trans` grows.
- Send, parent and clone roots must be read-only and stay so: `send_in_progress` blocks deletion, making them writable, and dedupe into them. Dedupe is the one operation that modifies a read-only subvolume, so `dedupe_in_progress` blocks send. All are checked under `root_item_lock`.
- Before starting, delalloc is flushed and `ensure_commit_roots_uptodate()` commits if a root differs from its commit root, because file data is read through ordinary inodes, that is, the current root.
- An extent item can differ between the snapshots while the inode item is equal (relocation or dedupe), so `changed_extent()` must accept extents of an inode that wasn't reported as changed. For other items this is an error.

## Send: names and directories

- Inodes are processed in ascending number. `send_progress` says which names are in force on the receiver: below it the send root's, from it on the parent root's. Functions that move it temporarily must restore it, and entries of `name_cache` stored too early carry `need_later_update`.
- The same inode number with another generation, or a link count of 0 on one side, is treated as a deletion followed by a creation (`cur_inode_new_gen`).
- `process_recorded_refs()` works in a fixed order: orphanize or unlink every unprocessed inode whose name a new ref takes; create missing parent directories out of order; rename or link; then delete old refs; then try rmdir on the parents. After orphanizing a directory, `valid_path`, `cur_inode_path`, the name cache entry and the refs' `full_path` must be recomputed.
- A directory whose new parent, or whose new name, depends on a directory with a higher number waits: `pending_dir_moves` is keyed by the inode waited for, `waiting_dir_moves` by the waiting one. Until then its old path is in force (or its orphan name, if `orphanized` is set). `apply_dir_move()` can find a new loop and queue it again.
- A deleted directory is removed only when `can_rmdir()` says that all its children in the parent root were processed and none is waiting; until then it has an orphan name and an entry in `orphan_dirs`.

## Send: extents and the stream

- Clone sources come from `clone_roots`, sorted for `bsearch()`, always including the send root. From the send root only lower inodes, or ranges of the current inode below `cur_inode_next_write_offset`, are allowed, so that variable must never be beyond what the receiver already has. Extents with more than 1024 refs are not cloned.
- `clone_range()` must check that the source item has the same `disk_bytenr` and a matching offset, and writes the rest. It must not read `disk_bytenr` from an inline item (beed53bd3cb5, in both trees). A length that isn't block aligned can be cloned only if it ends at the size of both files, and in an incremental send the target is truncated to the start of the range first.
- `range_is_hole_in_parent()` returns 1, 0 or a negative error, and an inline item is data. Protocol 2 and later punch holes with fallocate, protocol 1 writes zeroes up to the file size.
- A compressed extent is sent as stored only with `BTRFS_SEND_FLAG_COMPRESSED` and if it isn't larger than the wanted range. An inline extent must also not end before the range does (only in this fork). 6.18 doesn't do it for blocks larger than a page (ec20799064c8).
- Protocol 1 has a 64K buffer and 16 bit attribute lengths. In protocol 2 the data attribute has no length field, so it must be the last one in the command. Protocol 3 (verity) needs `CONFIG_BTRFS_EXPERIMENTAL`.
- Any negative return ends the ioctl without an END command, and the receiver has a partial subvolume; only `-ENOENT` from `find_extent_clone()` means "no clone source" instead. A lost error produces a stream that looks complete and is wrong.
- 6.18 lacks two checks: extents on inodes that aren't regular files are rejected (0853dc4f2678), and `is_current_inode_path()` compares the whole path, not a prefix (bd3dddec1b78).

## Reflink and dedupe

- `btrfs_remap_file_range()` writes out the source before it takes locks, only as an optimisation. What counts is the second flush, in `btrfs_remap_file_range_prep()`, with both inodes and both `i_mmap_lock` held exclusively. It flushes the whole source, so that in-place writes land before the extent becomes shared.
- The source's inode lock is then downgraded; `BTRFS_INODE_REFLINK_SRC` makes direct writers with a shared lock retry with an exclusive one.
- Only the destination's extent range is locked. The exclusive `i_mmap_lock` keeps relocation from moving the source's pointers, since `replace_file_extents()` must take it.
- An inline extent that can't be copied as an item becomes a dirty folio in a locked range. The inode has `BTRFS_INODE_NO_DELALLOC_FLUSH` until the end, and nothing after the folio is dirtied may wait for delalloc. With `flushoncommit` the commit itself waits, so the file size is raised before the next transaction start. A smaller window is left in both trees (see `Btrfs locking and waiting rules.md`).
- `last_reflink_trans` must be set on the destination always, and on the source if the extent is of the current transaction. Fsync uses it to avoid logging overlapping checksum items.
- Dedupe doesn't update times, but it changes the iversion. Source and destination must agree on `BTRFS_INODE_NODATASUM`.
- 7.3: the locked range is rounded up to the block size (e7f4c05a8307). After waiting for ordered extents, the destination's page cache is invalidated instead of truncated, and a failure is returned (882680774933).
