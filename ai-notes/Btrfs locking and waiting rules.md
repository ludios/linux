This note lists the locks of fs/btrfs, the order in which code takes them, the waits that behave like locks, and what each context (transaction handle, IRQ, NOFS, NOWAIT) forbids; read it before adding or moving a lock, a wait, an allocation, a space reservation or a transaction start, and when judging whether a change can deadlock.

"Outer" means taken first. "Handle" means a `struct btrfs_trans_handle`, which is a lock in all but name.

## What lockdep sees and what it does not

- Extent buffer locks (`eb->lock`, a rwsem) get their class from the owner root's objectid and the level (`btrfs_set_buffer_lockdep_class()`), and a subclass from `enum btrfs_lock_nesting`. All 8 subclasses that lockdep allows are in use, so a new nesting level can't be a new enum value.
- All `root->log_mutex` share one class: `btrfs_sync_log()` must drop the subvolume's log mutex before taking that of `log_root_tree`.
- Some waits are modelled by maps in `btrfs_fs_info`: `btrfs_trans_num_writers`, `btrfs_trans_num_extwriters`, `btrfs_trans_pending_ordered`, `btrfs_ordered_extent` (not for free space inodes) and `btrfs_state_change_map[]`. The side that others wait for holds the map as a reader (`btrfs_lockdep_acquire()`), and the waiter calls `btrfs_might_wait_for_event()` or `btrfs_might_wait_for_state()`. A new wait of this kind without the call is invisible to lockdep.
- Lockdep does not see extent range locks (bits in an io tree), folio locks, folio and extent buffer writeback, space tickets, the delayed iput wait, the scrub pause, `btrfs_wait_for_dev_io()` (an SRCU wait), and waits on `BTRFS_FS_*` bits. Check these by hand.

## Inode and data locks

| Outer | Inner | Path |
|---|---|---|
| VFS inode lock | `i_mmap_lock` (write) | `btrfs_inode_lock()` with `BTRFS_ILOCK_MMAP`: fsync, fallocate, hole punching, reflink |
| `i_mmap_lock` | folio lock | `btrfs_page_mkwrite()` (read side) |
| `i_mmap_lock` (write) | mapping `invalidate_lock` | `btrfs_clone_files()`, `btrfs_extent_same_range()`, `btrfs_punch_hole_lock_range()`. `invalidate_lock` comes before the extent range lock, because a page cache read holds it when it locks the range. Upstream takes it in none of the three (7.3 only after the clone, in `filemap_invalidate_inode()`): the first two can deadlock with a read, and after the third a read can bring the old data back |
| folio lock | extent range lock | `find_lock_delalloc_range()`, `lock_extents_for_read()`, `lock_and_cleanup_extent()`, `btrfs_page_mkwrite()`, `btrfs_truncate_block()`, `btrfs_invalidate_folio()`, `relocate_one_folio()` |
| `EXTENT_DIO_LOCKED` | `EXTENT_LOCKED` | `lock_extent_direct()` |
| extent range lock | handle (JOIN) | `btrfs_finish_one_ordered()` |
| `io_tree->lock` | `inode->lock` | `btrfs_set_delalloc_extent()` and the other delalloc hooks |
| `root->ordered_extent_lock` | `ordered_tree_lock`; `fs_info->ordered_root_lock` | `btrfs_split_ordered_extent()`; `btrfs_remove_ordered_extent()` |
| `fs_info->ordered_operations_mutex` | `root->ordered_extent_mutex` | `btrfs_wait_ordered_roots()` |
| `fs_info->delalloc_root_mutex` | `root->delalloc_mutex` | `btrfs_start_delalloc_roots()`, held while waiting for the flush workers |

- Two inodes: `lock_two_nondirectories()`, then `btrfs_double_mmap_lock()` (higher address first). Folios are locked in ascending index order.
- A holder of `i_mmap_lock` (write) that has flushed a range can rely on mmap writes not dirtying it again. The extent map shrinker and `replace_file_extents()` only try to take the lock, because they run in a reclaim-like context or with extent buffers locked. `mmap_lock` is outside it (page fault), so never touch user memory while holding it.
- `EXTENT_LOCKED` protects extent maps, file extent items and ordered extent creation for a range. `EXTENT_DIO_LOCKED` covers the direct IO itself: reads keep it until the bio ends, writes only during `iomap_begin`.
- `EXTENT_FINISHING_ORDERED` marks a range locked by ordered extent completion, the only kind of range lock under which `btrfs_release_folio()` may proceed.
- Ordered extent completion must never need the inode lock, `i_mmap_lock` or a folio lock, because tasks wait for it while holding the first two.
- Before waiting for an ordered extent, drop the range lock (completion needs it) and, as a rule, the folio lock (starting writeback needs it). `btrfs_lock_and_flush_ordered_range()` is the pattern: lock, look up, unlock, wait, retry. `lock_extents_for_read()` alone waits with folios locked. It may, because `btrfs_start_ordered_extent_nowriteback()` leaves its own range out of the writeback, and `can_skip_ordered_extent()` skips ordered extents that can't finish before the folio is unlocked (its blocks are dirty) or that the read doesn't need (its blocks are uptodate).
- `copy_inline_to_page()` (reflink of an inline extent) takes the folio lock inside the destination range lock, against the order above. Do not copy this.
- Do not copy to or from user memory while holding a folio, range or extent buffer lock: the fault can need the same lock, or `mmap_lock`. Existing code uses atomic or nofault copies plus a fault-in outside the lock, `iter->nofault` (direct IO), or a private buffer (fiemap; send clones leaves).
- `root->snapshot_lock` is a `btrfs_drew_lock`: many "readers" (snapshot creation) or many "writers" (NOCOW writes, expanding truncate), never both. In `btrfs_mksnapshot()` it is outside the delalloc flush, the parent directory's inode lock, `subvol_sem` and the transaction. In `btrfs_check_nocow_lock()` it is outside the range lock.
- `BTRFS_INODE_REFLINK_SRC`: reflink downgrades the source inode lock to shared after setting the bit. A direct writer with the shared lock that sees the bit must retry with the exclusive lock.

## Handle, commit and metadata locks

| Outer | Inner | Path |
|---|---|---|
| `cleaner_mutex` | `subvol_sem` (write) | `btrfs_ioctl_quota_ctl()`, disable |
| `subvol_sem` | handle | subvolume rename and `create_snapshot()` (read), `btrfs_delete_subvolume()` (write) |
| `transaction_kthread_mutex` | handle | `transaction_kthread()` |
| handle | `qgroup_ioctl_lock`, then `qgroup_lock` (spin) | `btrfs_create_qgroup()` |
| handle | inode `log_mutex`, then `delayed_node->mutex` or extent buffers | `btrfs_log_inode()`, which can run the inode's delayed items |
| handle | `delayed_node->mutex`, then extent buffers | `btrfs_insert_delayed_dir_index()`, `__btrfs_run_delayed_items()` |
| handle | `ro_block_group_mutex`, then `chunk_mutex` | `btrfs_inc_block_group_ro()` |
| handle | `head->mutex`, then extent buffers | `__btrfs_run_delayed_refs()` |
| `delayed_refs->lock` | `head->lock` | `cleanup_ref_head()` |
| `reloc_mutex` | `commit_root_sem` (write) | `switch_commit_roots()` during commit |
| `reloc_mutex` | `tree_log_mutex` | `btrfs_commit_transaction()`, which then drops `reloc_mutex` |
| `tree_log_mutex` | `device_list_mutex` | `write_all_supers()`, held over `wait_dev_flush()` |
| `chunk_mutex` | `commit_root_sem` (read) | `mark_block_group_to_copy()` |
| `caching_ctl->mutex` | `commit_root_sem` (read) | `caching_thread()` |
| 7.3: handle, `head->mutex` | `remap_mutex`, then remap tree buffers or `free_space_lock` | `btrfs_remove_extent_from_remap_tree()` |

- Extent buffers: parent before child. Two buffers of one level may be locked together only with their parent locked (or if one is the new copy of a root); then the order of siblings is free (`push_leaf_left()` locks the left one second, `push_leaf_right()` the right one), and the `BTRFS_NESTING_*` values only tell lockdep so.
- Never sleep on `head->mutex` with an extent buffer locked, because the task that runs the head holds the mutex while it locks extent, csum and free space tree leaves. The pattern in `btrfs_lookup_extent_info()` and `check_delayed_ref()`: trylock under `delayed_refs->lock`; if that fails, take a reference on the head, drop the spinlock, release the path, `mutex_lock()`, and look everything up again.
- `commit_root_sem` held for read keeps the commit roots in place, and the committer waits for it with `reloc_mutex` held. Therefore a reader must not start, join or wait for a transaction, nor wait for block group caching. Long readers drop it when contended (`caching_thread()`, send), and afterwards must restart the search. Send must also check `last_reloc_trans`, because relocation can have moved blocks it still points to.
- `btrfs_create_pending_block_groups()` runs inside `__btrfs_end_transaction()`. It takes `chunk_mutex`, `device_list_mutex` and extent buffers of the chunk, device, extent and free space trees. So do not end a handle with a locked path or either mutex held.
- `qgroup_ioctl_lock` is inside the handle, so `btrfs_quota_enable()` and `btrfs_quota_disable()` drop it before they start a transaction, commit, or wait for the rescan worker (which commits). The commit's critical section doesn't take it: `btrfs_qgroup_inherit()` and `btrfs_run_qgroups()` check for `TRANS_STATE_COMMIT_DOING` instead.

## Space, block group, chunk and device locks

| Outer | Inner | Path |
|---|---|---|
| `uuid_mutex` | `device_list_mutex`, then `chunk_mutex` | "Lock nesting" comment in volumes.c; `btrfs_init_new_device()` |
| extent buffers of every tree but the chunk tree | `chunk_mutex`, then chunk tree buffers | COW through `btrfs_alloc_tree_block()` and `find_free_extent()` to `btrfs_chunk_alloc()` |
| `device_list_mutex` | device tree buffers | `insert_dev_extents()`, `btrfs_remove_chunk()` |
| `reclaim_bgs_lock` | `cleaner_mutex` | `btrfs_relocate_block_group()`, called with the former held |
| `reclaim_bgs_lock` | `groups_sem` (write) | `btrfs_delete_unused_bgs()` |
| `groups_sem` | `space_info->lock`, then `block_group->lock` | `btrfs_delete_unused_bgs()` |
| `space_info->lock` | `global_block_rsv.lock` | `steal_from_global_rsv()` |
| `block_group->lock` | `unused_bgs_lock` | `btrfs_delete_unused_bgs()` through `btrfs_link_bg_list()`; `btrfs_reset_unused_block_groups()` goes the other way and therefore only trylocks |
| `dirty_bgs_lock` | `block_group->lock` | `btrfs_cleanup_dirty_bgs()` |
| `cache_writeout_mutex` | `ctl->tree_lock`, then `cluster->lock` | `__btrfs_write_out_cache()` |
| `cluster->refill_lock` | `data_rwsem` (trylock), `ctl->tree_lock` | `btrfs_lock_cluster()`, which drops `refill_lock` to sleep |
| `device_list_mutex` | `chunk_mutex`, then `dev_replace.rwsem` (write) | `btrfs_dev_replace_finishing()` |
| `device_list_mutex` | `scrub_lock`, then `dev_replace.rwsem` (read) | `btrfs_scrub_dev()` |
| zoned: `chunk_mutex` | `zone_active_bgs_lock` | `btrfs_can_activate_zone()` |
| zoned: `zone_active_bgs_lock` | `block_group->lock` | `btrfs_zone_activate()` |
| zoned: `block_group->lock` | `treelog_bg_lock`, then `relocation_bg_lock`; `ctl->tree_lock` | `do_allocation_zoned()` |

- `balance_mutex` is dropped while chunks are relocated, so holding it says nothing about a running balance; look at `BTRFS_FS_BALANCE_RUNNING`.
- Reserve system space before changing the chunk tree. Chunk allocation and removal call `check_system_chunk()` and keep `chunk_mutex` until the change is done. Other changes (device add, remove and resize, relocation of a system chunk) call `btrfs_reserve_chunk_metadata()`, which takes and drops the mutex itself.
- Never take `chunk_mutex` with a chunk tree buffer locked, and never COW a buffer of another tree under it, because that COW can allocate a chunk and lock the mutex again. That is why creation has a second phase in `btrfs_create_pending_block_groups()`, and why `btrfs_remove_chunk()` (7.3: its helper `btrfs_remove_dev_extents()`) deletes device extents under `device_list_mutex` and takes `chunk_mutex` only around the in-memory accounting.
- `btrfs_inc_block_group_ro()` can wait for the running commit when `BTRFS_TRANS_DIRTY_BG_RUN` is set. It ends its own handle first, which helps only if the task has no outer handle. So never call it, or anything that reaches it such as `do_zone_finish()` without `fully_written`, with a handle open.
- `btrfs_map_block()` holds `dev_replace.rwsem` for read while it maps when a replace is running. 7.3: for a remapped chunk it also read-locks remap tree buffers (`btrfs_translate_remap()`), so no IO to a remapped chunk may be submitted with remap tree buffers write-locked.
- `btrfs_wait_for_dev_io()` waits for all sections between `btrfs_dev_io_start()` and `btrfs_dev_io_end()`. Such a section may read checksum tree blocks, and the holder of a tree lock may wait for `chunk_mutex`, so don't call it with `chunk_mutex`, `device_list_mutex`, `dev_replace.rwsem` or a tree lock held. Upstream has the bio counter instead, waits for it with both mutexes held, and also makes new I/O wait: see "Btrfs devices, RAID, scrub and bios.md".
- Zoned: `zoned_meta_io_lock` is held over all btree writeback, but `check_bg_is_active()` drops and retakes it. After that call, read `meta_write_pointer` and the active block group again. 6.18: `do_allocation_zoned()` also takes `space_info->lock` outside `block_group->lock`.

## Waiting for a transaction

The state decides who blocks (`btrfs_blocked_trans_types[]`):

| State | Now also blocked |
|---|---|
| `COMMIT_START` | START, ATTACH |
| `COMMIT_DOING` | JOIN, JOIN_NOSTART |
| `UNBLOCKED` and later | JOIN_NOLOCK (a new transaction can start for the others) |

- The commit waits, in this order, for: the previous transaction; `num_extwriters` (START and ATTACH handles) to reach 0; with flushoncommit, all ordered extents (it started writeback of all inodes just before); `pending_ordered` (fast fsync); the scrub pause; `num_writers` to reach 1.
- Consequence 1: work that the commit waits for may only JOIN. Ordered extent completion uses JOIN, because with START it would block at `COMMIT_START` while the commit waits for that ordered extent.
- Consequence 2: a holder of a START handle must not wait for anything that needs `COMMIT_START` to pass: another transaction commit, a flushing space ticket, delayed iputs, a scrub pause.
- Consequence 3: a holder of any handle must not wait for an ordered extent. With a JOIN handle, the completion's own join blocks from `COMMIT_DOING` on, while the commit waits for the holder. With a START handle the join still works, but a third task can close the circle: it holds the range lock that the completion needs and sleeps in START, which waits for the commit, which waits for the holder (comment in `btrfs_sync_file()`). fsync therefore waits for ordered extents only without a handle.
- Consequence 4: do not take an extent range lock with a handle, because `btrfs_finish_one_ordered()` holds that lock while it joins. `btrfs_truncate()` is the exception; it is safe because the page cache is truncated, ordered extents are gone, the inode lock keeps new ones out, and its START handle keeps the commit from `COMMIT_DOING`. Free space inodes, `log_csum_range` (its own io tree) and the trylock in `replace_file_extents()` are the other cases.
- Consequence 5: a START under a range lock is safe only if the range has no dirty data. Both the ticket flusher and a flushoncommit commit write back delalloc and need the range lock for it. fallocate and hole punching flush the range first, with the inode lock and `i_mmap_lock` held. Reflink dirties a folio itself, so it sets `BTRFS_INODE_NO_DELALLOC_FLUSH`, which stops the space and qgroup flushers, but not flushoncommit (deadlock in both releases; Linus's tree has the fix, d70033b25409).
- Ending a nested use of `current->journal_info` does not end the handle, so a helper that ends "its" handle and then waits for the commit deadlocks if a caller up the stack has one open.
- A task that starts a transaction may not hold anything that is below the handle in the tables, `commit_root_sem`, `tree_log_mutex` or `reloc_mutex`.
- `wait_for_commit()` for `COMPLETED` also waits for every older transaction; for `SUPER_COMMITTED` (fsync) it doesn't.
- `btrfs_sync_log()` and `btrfs_log_inode()` run with a handle, and tasks sleep in `wait_log_commit()` and `wait_for_writer()` with one, after dropping `root->log_mutex`. So no log writer may wait for a commit. Whatever cannot be logged returns `BTRFS_LOG_FORCE_COMMIT`, and the fsync task commits once it is out of the log code.
- `tree_log_mutex` keeps a log commit from writing superblocks between the commit's `UNBLOCKED` state and its own superblock write. The log commit must check `BTRFS_FS_ERROR()` after taking it.

## Other waits that act as locks

- **Space tickets** (`reserve_bytes()`; 6.18: `__reserve_bytes()`). `FLUSH_ALL`, `FLUSH_ALL_STEAL` and `FLUSH_DATA` sleep until the async worker makes space. The worker writes back delalloc, waits for ordered extents, runs and waits for delayed iputs, and commits. The waiter may therefore hold no folio lock, range lock over dirty data, extent buffer lock, handle, `delalloc_root_mutex` or `ordered_operations_mutex`. With a handle open, asserts refuse these three and `FLUSH_EVICT`. Eviction uses `FLUSH_EVICT`, whose states leave out delayed iputs, because eviction itself can run from a delayed iput. "Btrfs space, block groups and delayed refs.md" lists all modes.
- Writers that hold `sb_start_write()` sleep on tickets, so the flusher must not block in `sb_start_write()`. 7.3 breaks this: `RECLAIM_ZONES` reaches the blocking `super_write` guard in `btrfs_reclaim_block_groups()` (fixed in Linus's tree by 8ef083375aff).
- 7.3, zoned: the DATA flusher also relocates block groups (`RECLAIM_ZONES`), so a data ticket waits for whatever relocation waits for. Data relocation has its own ticket type (`FLUSH_ZONED_RELOCATION`, 814c3b4ea3572) so that it does not wait on itself.
- `try_flush_qgroup()` flushes in the same way for a qgroup reservation, with the same rules.
- **Delayed iputs.** The last `iput()` evicts: it waits for folio locks and range locks, reserves space, joins a transaction. Use `btrfs_add_delayed_iput()` in completion paths, in writeback, with a handle or with an extent buffer lock held. Do not call `btrfs_wait_on_delayed_iputs()` from code that eviction can reach.
- **Eviction.** `btrfs_iget()` waits for an inode that is being evicted. If the inode was deleted, its eviction reserves space with `FLUSH_EVICT`, which can commit the transaction, so nobody may wait for it with any kind of handle. With a handle, load an inode that may have been deleted with `btrfs_iget_in_trans()` (only in this fork; the log code and relocation with the v1 space cache do), which returns -ENOENT instead, except during log replay, when no eviction deletes anything. Upstream waits and deadlocks. Lockdep doesn't see this wait.
- **Evicting with a handle** is worse than a deadlock: the eviction of a deleted inode joins the handle of its own task, leaks its reservation into it, and can commit and free it, or wait for the handle of another task. In this fork, `btrfs_drop_inode()` turns such a last `iput()`, also one from a `dput()`, into a delayed one.
- **Writeback.** Btree writeback takes the extent buffer lock (`lock_extent_buffer_for_io()`), so never wait for btree writeback with that lock held.
- **Scrub pause.** `btrfs_scrub_pause()` (each commit, relocation) waits until every running scrub is paused. Scrub must call `scrub_pause_on()` before anything that can wait for a commit, and hold no lock that a commit needs. Scrub runs with `memalloc_nofs_save()`, because reclaim could wait for a commit that waits for the scrub. Whoever holds the pause over a commit (relocation) sets `BTRFS_FS_RELOC_RUNNING`, so that `cleanup_transaction()` doesn't cancel scrub, which would wait forever. A failed commit also waits until every scrub has ended (`btrfs_scrub_cancel()` in `cleanup_transaction()`), so the task that runs a scrub must not commit.
- **Kthreads.** A kthread that sleeps until `kthread_park()` must look at `kthread_should_park()` after it has set TASK_INTERRUPTIBLE, or it can miss the wakeup and sleep on (the cleaner, up to a commit interval at unmount; fixed in this fork). `kthread_stop()` can't be missed: it sets TIF_NOTIFY_SIGNAL as well.
- **Freeze.** The order is `sb_start_write()` or `mnt_want_write_file()`, then `sb_start_pagefault()`, then `sb_start_intwrite()` (inside START and JOIN; ATTACH, JOIN_NOLOCK and JOIN_NOSTART take none). A kthread that creates ordered extents outside a syscall needs `sb_start_write()`; otherwise the freeze can complete with ordered extents pending that can no longer join, and syncfs hangs. `btrfs_relocate_block_group()` asserts this for data. Code that must not start a transaction on a frozen filesystem uses attach, or checks with `sb_start_write_trylock()` as `btrfs_sync_fs()` does.

## Context rules

- **NOFS.** Reclaim can evict inodes (which joins transactions) and write back btree folios. Allocate with GFP_NOFS, or inside `memalloc_nofs_save()`, whenever you hold a handle, an extent buffer lock, a range lock, or any mutex or rwsem that a commit or writeback also takes; and in anything a commit waits for. Calls that allocate internally with GFP_KERNEL (`blkdev_zone_mgmt()`, `blkdev_report_zones()`, `kobject_add()`, an inode lookup, for which `btrfs_iget_in_trans()` does it) need the scope form.
- `blkdev_report_zones()` must not run under `dev_replace.rwsem`: readahead submission takes that rwsem inside `invalidate_lock`, which closes a cycle through the block layer (04df03585f0d8).
- **Bio completion.** `btrfs_bio_end_io()` always runs in task context (it asserts `in_task()`). Raw block completions such as `btrfs_simple_end_io()`, `btrfs_orig_write_end_io()`, `raid_wait_read_end_io()` and `btrfs_end_super_write()` can be IRQ or softirq context and must only queue work or touch atomics and wake-ups.
- Locks that need the irqsave or irq form: subpage `bfs->lock`, the xa_lock of `fs_info->buffer_tree` (`XA_FLAGS_LOCK_IRQ`), `delayed_iput_lock` (its comments about IRQ callers are stale, but the locking is unchanged), the workqueue `list_lock`, scrub `write_error_lock`; 6.18 also `ordered_tree_lock` (7.3: plain, 39bc80216a36). The zstd workspace lock is `_bh`, for its timer. The other btrfs spinlocks (delayed refs, space_info, block group, free space, `io_tree->lock`, `qgroup_lock`) are plain: never take them from a raw completion.
- Code that needs memory under `qgroup_lock` or the delayed ref lock preallocates (`xa_reserve()` before the lock).
- **NOWAIT.** `path->nowait` is for reads only (`btrfs_search_slot()` asserts it) and makes every tree lock, `commit_root_sem` and `head->mutex` a trylock with -EAGAIN. Direct IO and encoded reads try the range locks and return -EAGAIN on ordered extents. Gate each new lock, reservation, allocation or wait on such a path. Known gap in both trees: `copy_one_range()` passes `nowait` as false to `prepare_one_folio()`, so a buffered NOWAIT write can block there.
- A direct read never waits for an ordered extent of a buffered write. It falls back to buffered IO (-ENOTBLK), because it can already hold the range lock of an earlier extent map, and a buffered write that holds folio locks can be waiting for that range (comment in `lock_extent_direct()`).
- An encoded read through io_uring returns to userspace with the inode lock (shared) and the range lock held until completion. `btrfs_lockdep_inode_release()` tells lockdep that the owner changed.

## Lockless patterns

- `btrfs_record_root_in_trans()`: the writer, under `reloc_mutex`, sets `BTRFS_ROOT_IN_TRANS_SETUP`, issues `smp_wmb()`, sets `last_trans`, creates the reloc root, then clears the bit behind a barrier. The reader checks `last_trans` first, then the bit after `smp_rmb()`. While the bit is set, `last_trans` proves nothing and the reader must take `reloc_mutex`.
- `BTRFS_ROOT_DEAD_RELOC_TREE` guards `root->reloc_root` in the same way: test it through `reloc_root_is_dead()` before reading the pointer ("Btrfs relocation, backrefs, snapshots and send.md").
- `trans->aborted` and `BTRFS_FS_ERROR()` use READ_ONCE and WRITE_ONCE; a check is only a hint unless made after the wait or under the lock that orders it (`tree_log_mutex` for log commits).
- `fs_info->generation` may be read plainly only with a handle, else through `btrfs_get_fs_generation()`. `last_trans_committed` has accessors. `last_reloc_trans` is under `commit_root_sem`.

## Shapes to look for in a diff that the rules above don't name

- A space reservation after dirtying a folio: reserve first (defrag, ba02eab28041).
- A zone finish on a metadata or log path: it can wait for a commit, so only data allocation without a handle may do it.
- A callee that drops and retakes the caller's lock (`check_bg_is_active()`, `insert_into_bitmap()`, `btrfs_lock_cluster()`, `run_delayed_iput_locked()`): the caller must check again what it read before.
