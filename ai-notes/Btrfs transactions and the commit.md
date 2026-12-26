How btrfs transactions are started, committed, aborted and torn down, and how mount, unmount, remount, freeze and shutdown depend on that; read it before touching transaction.c, disk-io.c, super.c, delayed-inode.c or root-tree.c, or any code that holds a transaction handle.

## Which call to use

The state order is RUNNING, COMMIT_PREP, COMMIT_START, COMMIT_DOING, UNBLOCKED, SUPER_COMMITTED, COMPLETED (`enum btrfs_trans_state`; the state comment at the top of transaction.c leaves out SUPER_COMMITTED). From UNBLOCKED on, a START or JOIN creates the next transaction (ATTACH and JOIN_NOSTART return -ENOENT), which runs in parallel with the writing of the old one. "Btrfs locking and waiting rules.md" lists what the commit waits for, and therefore what a task that holds a handle must not wait for.

| Call | Creates a transaction | Blocked from | Reserves | Use |
|---|---|---|---|---|
| `btrfs_start_transaction(root, n)` | yes | COMMIT_START | n items, `FLUSH_ALL`, qgroup limits enforced | normal modification, called with no handle and no lock that a commit or reclaim needs |
| `btrfs_start_transaction_fallback_global_rsv()` | yes | COMMIT_START | n items, `FLUSH_ALL_STEAL` (may take from the global reserve), qgroup limits not enforced | only operations that free space: unlink, orphan cleanup, verity drop, removal of a block group or of the balance item |
| `btrfs_join_transaction()` | yes | COMMIT_DOING | nothing | work that the commit itself waits for (ordered extent completion), and code which must not wait for reclaim |
| `btrfs_join_transaction_spacecache()` (JOIN_NOLOCK) | no, `BUG_ON` if there is none | never while the transaction is running | nothing | only the ordered extents of v1 free space cache inodes, which the commit waits for in COMMIT_DOING |
| `btrfs_join_transaction_nostart()` | no, `-ENOENT` | COMMIT_DOING | nothing | space flushing and backref walking: useful only if something is running |
| `btrfs_attach_transaction()` | no, `-ENOENT` | COMMIT_START | nothing | commit what is running, if anything |
| `btrfs_attach_transaction_barrier()` | no, `-ENOENT` | COMMIT_START | nothing | as above, for sync and fsync |

- `-ENOENT` from `btrfs_attach_transaction()` or `btrfs_join_transaction_nostart()` does not mean that the previous transaction is on disk. Only the barrier variant then waits for COMPLETED, through `btrfs_wait_for_commit(fs_info, 0)`, and returns that commit's error. Code that promises durability must use it.
- `btrfs_commit_current_transaction()` is the barrier attach plus a commit, with `-ENOENT` turned into 0.
- Only START and ATTACH handles count in `num_extwriters`; every handle counts in `num_writers`. The committer first waits for the extwriters while joins are still allowed, then blocks joins and waits for the writers.
- `wait_current_trans()` must take the handle's type into account, or a JOIN from ordered extent completion waits in COMMIT_START for a committer that waits for `pending_ordered` (5037b342825d, in 6.18.y as 9ac63333d600).
- START reserves before it joins, so it can flush delalloc, wait for ordered extents and commit the running transaction. It can fail with `-ENOSPC`, `-EDQUOT`, `-EINTR` (fatal signal while waiting for a reservation) or, after an error, `-EROFS` or the abort's error. `btrfs_drop_snapshot()` joins when relocation calls it, because relocation can't handle `-EINTR`.
- If START finds after joining that the state is already COMMIT_START or later, it calls `btrfs_commit_transaction()`, which ends the handle and waits until the other task has finished the commit. Then it starts over. A START can therefore wait for a whole commit.
- During log replay (`BTRFS_FS_LOG_RECOVERING`) START never waits, and inode updates bypass the delayed inode code.

## Handle rules

- `current->journal_info` is the task's handle. A second start or join in the same task returns the same handle with `use_count` 2, `block_rsv` NULL and no reservation, whatever `n` was. Only join types may nest (a START or ATTACH warns), and only one level deep. The inner `btrfs_end_transaction()` restores `block_rsv` and always returns 0, so it hides an abort: check `TRANS_ABORTED()` or the outer end. A nested handle can't commit.
- `journal_info` can also hold `BTRFS_TRANS_DIO_WRITE_STUB`, which direct-io.c sets around the completion of a synchronous direct write, and which `btrfs_sync_file()` clears first and takes to mean that the inode lock is already held. Nothing between those two points may start a transaction or dereference `journal_info`.
- Units: one item is a full path that may split at every level, `btrfs_calc_insert_metadata_size()` (nodesize * 8 * 2). Updates and deletions need half (`btrfs_calc_metadata_size()`), but START always charges the insert size. It adds as much again for delayed refs (`trans->delayed_rsv`; twice that with a free space tree), one node if a relocation root may have to be created, and `n * nodesize` of qgroup metadata. Count each item: the inode item, dir item, dir index, inode ref, orphan item.
- `start(root, 0)` reserves nothing for the caller, but may refill `delayed_refs_rsv` and so may flush. On zoned filesystems in 7.3 the refill returns `-EAGAIN` when the delayed refs reserve is too large, and `start_transaction()` then commits and retries (7bcb04de982f). A second `-EAGAIN` is ignored (86c76a3fcde5, in 7.3.y as 3ba1371f9b6a).
- `trans->bytes_reserved != 0` tells the delayed item code that the handle has a reservation to migrate from, and then `trans->block_rsv` must be `&fs_info->trans_block_rsv` when the handle ends. Code that brings its own reserve (`create_subvol()`, `btrfs_delete_subvolume()`) starts with 0 units, sets `block_rsv` and `bytes_reserved`, sets them back to NULL and 0 on every path before it ends the handle, then releases its reserve itself.
- A qgroup reservation is `META_PREALLOC` until the handle has joined, then `btrfs_qgroup_convert_reserved_meta()` makes it `META_PERTRANS`. The commit frees all PERTRANS of a root in `commit_fs_roots()`, so converting before joining lets another commit free it too early. Reserve, convert and free must all name the same root.
- Every handle must be ended exactly once, also after an abort. `btrfs_commit_transaction()` ends it too, on success and on error.
- `btrfs_end_transaction()` runs `btrfs_create_pending_block_groups()`, which inserts the items of block groups that this handle allocated, takes locks and can abort. Its return value reports an abort of this handle, or `-EROFS` for any filesystem error.
- `btrfs_end_transaction_throttle()` also runs delayed iputs, so it may evict inodes. Don't call it with an inode or tree block locked.
- 7.3: `btrfs_uninhibit_all_eb_writeback()` (see "Btrfs trees, paths and extent buffers.md") must run before `num_writers` drops, before the commit writes metadata, and in `cleanup_transaction()`.

## Transaction lifetime

- A transaction starts with two references: the first handle's, and the one for `fs_info->trans_list`, which the committer or the cleanup drops. `trans_lock` protects `trans_list`, `running_transaction`, the state changes up to UNBLOCKED and `fs_info->generation`.
- `trans_list` can hold the running transaction and older ones that are still being written. A commit waits for the previous entry before it goes to COMMIT_START, so supers are written in order. A transaction must leave the list before it becomes COMPLETED, or `wait_for_commit()` can spin (6b456f4640f5; in 6.18.71 and 7.3.10).
- `btrfs_wait_for_commit(transid)` returns 0 if `transid <= last_trans_committed`, `-EINVAL` if it isn't known, and otherwise `transaction->aborted`. With `transid` 0 it waits for the newest transaction that is committing, and returns 0 at once if there is none.
- Only a waiter with `trans->in_fsync` set goes on at SUPER_COMMITTED. COMPLETED includes unpinning, so code that needs the space freed by a commit must wait for that.

## The commit, step by step

`btrfs_commit_transaction()`:

1. Release the handle's reservation. The first committer runs the delayed refs queued so far (`BTRFS_DELAYED_REFS_FLUSHING`), each committer creates its own pending block groups, and one task (`BTRFS_TRANS_DIRTY_BG_RUN`, set under `ro_block_group_mutex`) runs `btrfs_start_dirty_block_groups()`. All this repeats later; doing it now, while others can still join, shortens the critical section. Once DIRTY_BG_RUN is set, `btrfs_inc_block_group_ro()` waits for the whole commit. An error here only ends the handle and leaves the transaction running, so the helper that failed must have aborted it, unless it hadn't changed anything yet.
2. Under `trans_lock`: if the state is already COMMIT_PREP or later, hand over the pending snapshot, end the handle and wait for the other committer. Otherwise set COMMIT_PREP and wait for the previous transaction. If that one failed, or this one is first in the list and `BTRFS_FS_ERROR` is set, fail: an aborted predecessor has been removed from the list, and a super block written now would point to its unwritten blocks.
3. COMMIT_START: START and ATTACH now block. With flushoncommit, start writeback of all inodes (not during an unmount or a freeze, which hold `s_umount` and have synced already). Run the delayed items, wait for `num_extwriters` to be 0, and run the delayed items again, because extwriters may have added some. With flushoncommit, wait for the ordered extents. Then wait for `pending_ordered`: a fast fsync logs extents whose ordered extents aren't finished, and this commit discards that log, so their file extent items must be in this transaction.
4. Pause scrub, set COMMIT_DOING, wait for `num_writers == 1`. From here to UNBLOCKED no other handle exists, except JOIN_NOLOCK ones.
5. Take `reloc_mutex` (held until UNBLOCKED; it keeps `btrfs_record_root_in_trans()` and relocation out). Create the pending snapshots first, because they modify the tree root, the parent directory and the qgroups. Then run the delayed items that they added, then all delayed refs. After this point nothing may queue delayed items (`btrfs_assert_delayed_root_empty()`), but nearly everything below queues delayed refs.
6. `commit_fs_roots()`: for each root tagged in `fs_roots_radix`, free the PERTRANS qgroup reservation, free its log, update its reloc root, and write the new root node into its root item. A subvolume tree that was modified without `btrfs_record_root_in_trans()` in this transaction isn't tagged, and its changes are lost.
7. Free the log root tree. `btrfs_qgroup_account_extents()`: it compares the old roots (through `commit_root`) with the new ones, so it must come after the fs roots are final and before `switch_commit_roots()`.
8. `commit_cowonly_roots()`: device stats, device replace item, `btrfs_run_qgroups()`, then a loop over `dirty_cowonly_roots`, delayed refs and dirty block groups until nothing is left, because each of these dirties the others. The extent root goes last. Trees changed after this loop would not reach the super block.
9. `switch_commit_roots()` under `commit_root_sem`: `commit_root` becomes the new root for every tree in `switch_commits`, the dropped roots are released. Then `update_super_roots()`, log root 0, copy `super_copy` to `super_for_commit`, `btrfs_commit_device_sizes()`.
10. Take `tree_log_mutex`, then set UNBLOCKED and `running_transaction = NULL`, then drop `reloc_mutex`. Taken after UNBLOCKED, the mutex would let a log sync of the next transaction write its super first, for a generation that isn't on disk.
11. `btrfs_write_and_wait_transaction()`, then `write_all_supers()`, both under `tree_log_mutex`. If either fails, the filesystem error must be set before the mutex is released, because `btrfs_sync_log()` checks `BTRFS_FS_ERROR` right after taking it and otherwise writes `super_for_commit`. 7.3 lost this for metadata errors in 68d4ece9c30e and got it back in 529c01c3dc0d. `dirty_pages` may be released only if the writes succeeded, since the cleanup needs it (4066c55e1094, in 6.18.y as 9ebb7eba1237).
12. SUPER_COMMITTED (fsync waiters go on), `btrfs_finish_extent_commit()` (discard, unpin, delete block groups), `btrfs_set_last_trans_committed()`, off the list, COMPLETED, drop both references, continue scrub.

An error after step 1 goes to `cleanup_transaction()`.

## Crash consistency

- Order on disk: all metadata of the transaction written and waited for; an empty flush to every device; the primary super with FUA. Data is written before its ordered extent inserts file extent items, so the same flush covers it.
- With `nobarrier` neither the flush nor FUA is sent. The mirror supers are written without FUA and may be older after a crash.
- `super_copy` is the next super, changed by the running transaction. `super_for_commit` is what is written, protected by `tree_log_mutex`. An fsync writes `super_for_commit` of the last commit with only the log root changed, and only mirror 0.
- 6.18: `write_all_supers(fs_info, max_mirrors)`, 0 for a commit and 1 for fsync; an error goes to `btrfs_handle_fs_error()`. 7.3: it takes the handle, treats a state below UNBLOCKED as fsync (8f3fc2d8973a), and aborts the transaction on errors (3810ab40afa5).
- A failed flush is tolerated if `btrfs_check_rw_degradable()` still holds. Super writes may fail on up to `num_devices - 1` devices, whatever the profiles are. At least one device must have got the new super block (only in this fork). A device without a bdev counts as one failure (in this fork, a missing replace target doesn't); one with a bdev that isn't IN_FS_METADATA and WRITEABLE is skipped and not counted.
- Whoever changes `disk_total_bytes` or `bytes_used` of a device must put it on `dev_update_list`, or its super disagrees with its device item.
- Blocks freed in a transaction, data and metadata, stay pinned until its super is written, since the previous super still points to them ("Pinned extents and discard" in `Btrfs space, block groups and delayed refs.md`).
- `fs_info->generation` goes up when a transaction is created, `last_trans_committed` only at the end of a commit. Between UNBLOCKED and COMPLETED there can be two uncommitted generations.
- Each commit writes one of four backup root slots, in rotation; fsync doesn't. `backup_super_roots()` runs after UNBLOCKED, so it must use the commit roots, as this fork does. Upstream reads `root->node`, which the next transaction may already have COWed: a slot can then name a block that was never written, or have the generation of the next transaction. `rescue=usebackuproot` refuses all four if none has the super's generation (`find_newest_super_backup()`).

## Errors

- `btrfs_abort_transaction(trans, err)` marks the handle and the transaction, sets `fs_info->fs_error`, makes the superblock read-only and wakes waiters. It does not end the handle, release a path or a lock, free a reservation, or undo anything.
- Call it at the first place that knows that the trees are now inconsistent, so that the logged line is useful. If something has been modified, returning the error without an abort is a bug: the transaction commits the half-done change. "Reviewing btrfs changes.md" has more on when to abort and with which values.
- `TRANS_ABORTED(trans)` sees only this handle's abort. Another task's abort is in `trans->transaction->aborted` and `BTRFS_FS_ERROR`.
- `btrfs_handle_fs_error()` sets the error without marking the transaction. New starts fail with `-EROFS`. Once `fs_error` is set, metadata writeback isn't submitted any more and `btree_writepages()` returns an error, so a commit in progress fails in step 11 at the latest; only one whose metadata was already written can still finish. Where the running transaction is inconsistent, abort it all the same: only then do its waiters get the error.
- `cleanup_transaction()` (the committer): abort, block joins, wait for the other writers, take the transaction off `trans_list` *before* cleaning up, so that the transaction kthread doesn't also clean it, then `btrfs_cleanup_one_transaction()`. It cancels scrub unless relocation is running, which would deadlock.
- `btrfs_cleanup_transaction()` (the transaction kthread after any error, `close_ctree()`, failed mounts) does it for transactions that nobody commits: it waits for all handles, then destroys ordered extents, delayed inodes, delalloc, logs and PERTRANS reservations. Any new per-transaction or per-root state needs a place in one of these two functions.
- `btrfs_cleanup_one_transaction()` doesn't set `->aborted`, and in both trees it doesn't empty `switch_commits` or `dropped_roots`. Linus's tree fixes these after 7.3: 940983a30003 (use after free) and cb5d7ae2566a (leak).

## Shutdown, rescue and read-only

- 7.3 only: `btrfs_force_shutdown()` sets `fs_error = -EIO` and `BTRFS_FS_STATE_EMERGENCY_SHUTDOWN` (ioctl `BTRFS_IOC_SHUTDOWN`, `->shutdown`; 803e115657dd, out of experimental in 304076527c38). It doesn't abort the running transaction and doesn't set SB_RDONLY. Starts, joins, attaches and ends return `-EROFS` (the first three `-EIO` since e5e5a4c1981e in 7.4), and the transaction kthread throws the running transaction away. The default and LOGFLUSH modes freeze first, which commits; NOLOGFLUSH doesn't.
- 7.3: `btrfs_is_shutdown()` is checked at the entry of file operations, ioctls and reflink, in delalloc writeback, and in `close_ctree()`, which then skips the last commit. Other code relies on failing to start a transaction.
- 7.3: `->remove_bdev` marks the device missing and not writeable and goes on degraded if `btrfs_check_rw_degradable()` allows it; otherwise it returns `-EIO` and the VFS shuts the filesystem down. Device state can therefore change at any time, under `device_list_mutex` only.
- `start_transaction()` never looks at SB_RDONLY. A read-only mount can and does start transactions (log replay). What stops them is `fs_error`. A full read-only rescue mount (`BTRFS_MOUNT_FULL_RO_MASK`: nologreplay, ignorebadroots, ignoredatacsums, ignoremetacsums, ignoresuperflags; 7.3 adds usebackuproot, ce5d6709ebfa) therefore sets `fs_error = -EROFS` in `open_ctree()` (1972f44c189c, in 6.18.y as 3228b2eceb6c). On such a mount, trees may be missing, so `btrfs_extent_root()` and `btrfs_csum_root()` can return NULL.
- 6.18: `usebackuproot` is a one-shot option and may mount read-write. 7.3: only `rescue=usebackuproot`, which must be read-only (ee2851074b4a), and `rescue=all` includes it (2fd3f6a2711b).

## Mount

- `open_ctree()` reads the primary super into `super_copy` and `super_for_commit`, then reads the sys array, chunk tree, `init_tree_roots()`, device items, balance and replace state, space info and block groups, starts the cleaner and then the transaction kthread, reads the qgroup configuration, replays the log, and reads the fs root. A read-only mount stops there.
- A transaction needs all of this first: block groups (to allocate), the global reserve, and both kthreads (`btrfs_end_transaction()` and delayed iputs wake them). 7.3 moved `btrfs_zoned_reserve_data_reloc_bg()` after the kthreads for that reason (17da926ca875).
- `init_tree_roots()` tries the super's roots and then, only with usebackuproot and only if the tree root or a root that it names can't be read, the three older backup slots. It doesn't check all deeper blocks, never takes the chunk root from a backup, and drops the log root.
- `btrfs_start_pre_rw_mount()` serves the read-write mount and the remount to read-write. `btrfs_find_orphan_roots()` must run before the orphan cleanup of the tree root, or the orphan item of a half-deleted subvolume is removed and the subvolume leaks. Balance, device replace and qgroup rescan are resumed last, each in its own thread, and can start transactions before the mount returns.
- The cleaner does nothing until `BTRFS_FS_OPEN` is set, at the very end.

## Unmount

`close_ctree()` must stop each producer of work before the consumer that it depends on:

1. Set `BTRFS_FS_CLOSING_START`, then cancel block group reclaim before parking the cleaner, because reclaim can wait for delayed iputs that only the cleaner runs. Park, don't stop, the cleaner: others still wake it.
2. Stop qgroup rescan, UUID scan, balance, device replace, scrub and defrag.
3. 7.3 only: flush the fixup workers, then `btrfs_start_delalloc_roots()` and `btrfs_wait_ordered_roots()`, because delalloc left by autodefrag would later create ordered extents and delayed iputs (0429b343f165). 6.18 flushes the fixup workers after step 4.
4. `btrfs_error_commit_super()` if there is an error. It comes before the queue flushes, since destroying ordered extents creates delayed iputs.
5. Flush the queues in the order in which bios pass through them: delalloc, workers, `rmw_workers` and `rmw_meta_workers` (only in this fork), `endio_workers` (7.3, 4bbdce84175d, and this fork's 6.18), `compressed_write_workers` (6.18), `endio_write_workers`, `endio_freespace_worker`. Run delayed iputs, then cancel the reclaim works (they may be waiting for iputs), then run the iputs that they added. 7.3 flushes the fixup workers once more after the cancel.
6. Set `BTRFS_FS_STATE_NO_DELAYED_IPUT`. A delayed iput after this warns and leaks the inode or uses a freed cleaner task. A new workqueue that can drop the last reference of an ordered extent needs a flush before this point.
7. If not read-only: delete unused block groups, flush `delayed_workers` (they can create a transaction), and `btrfs_commit_super()`. No transaction may be started after it. Then stop the transaction kthread and the cleaner, in this order, because the former wakes the latter.
8. Free the qgroup configuration, roots, btree inode folios, workers, block groups, in this order.

The last commit is not certain to happen. `btrfs_commit_super()` only attaches (cab0d8623fb4, 6.11), so if no transaction is running, unmount writes nothing. In-memory state that only a commit writes (`dev_replace->item_needs_writeback`, `dev_stats_ccnt`) is then lost, unless whoever changes it starts and commits a transaction. `BTRFS_FS_NEED_TRANS_COMMIT`, which the sysfs files for the label and the features set, is weaker: only `btrfs_sync_fs()` with `wait` set looks at it, and if no transaction is running and the filesystem isn't frozen, starts an empty one and commits it. Unmount and remount to read-only sync the filesystem first, so the flag covers a change made before that sync, but none made inside `close_ctree()`, such as that of `btrfs_dev_replace_suspend_for_unmount()`. The transaction kthread ignores the flag, and every commit clears it when it begins.

## Remount and freeze

- Remount to read-only sets SB_RDONLY and `BTRFS_FS_STATE_RO`, then waits for `BTRFS_FS_CLEANER_RUNNING` to clear, then runs the delayed iputs, stops replace, scrub, balance and qgroup rescan, and commits. Every background task that can start a transaction needs a stop here as well as in `close_ctree()`, or it leaves a transaction open that no one commits.
- Remount to read-write is refused after an error, without writeable devices, if not degradable, or with a log root in the super. `btrfs_start_pre_rw_mount()` runs before SB_RDONLY is cleared.
- Freeze commits the running transaction. A path reachable while frozen must not start a transaction, which is why `btrfs_sync_fs()` tests with `sb_start_write_trylock()`. Which calls block is in `Btrfs locking and waiting rules.md`.
- `btrfs_unfreeze()` compares each device's primary super (in this fork, not that of a lost disk) with memory (generation must be `last_trans_committed`), sets the filesystem error on a mismatch, and returns 0 all the same.

## Kernel threads

- The transaction kthread commits when the transaction is older than `commit_interval`, or on `BTRFS_FS_COMMIT_TRANS` (`btrfs_commit_transaction_async()`). It only attaches, never starts, so an idle filesystem isn't written. It wakes the cleaner on every pass, and after an error it runs `btrfs_cleanup_transaction()`.
- The cleaner, under `cleaner_mutex` (trylock), runs delayed iputs and drops one dead root per pass. Then, without the mutex, it does defrag, deletes unused block groups and reclaims block groups. The lock order is `reclaim_bgs_lock`, then `cleaner_mutex`, because relocation takes them that way.
- While another task holds `cleaner_mutex` (relocation does for all of `relocate_block_group()`), the cleaner skips its pass, so it runs no delayed iputs. The holder can wait for the flush worker (a space ticket), which waits for `nr_delayed_iputs` to reach 0, so the waiter must run the iputs itself: upstream only waits, and hangs with every writer behind it (since 034f784d7cab); this fork's `btrfs_wait_on_delayed_iputs()` runs them.

## Delayed items

- Dir index insertions and deletions and inode item updates of subvolume trees are queued per inode (`struct btrfs_delayed_node`) and run at the commit, by `btrfs_run_delayed_items()`, or by async workers. A reader of the tree must merge them (`btrfs_readdir_get_delayed_items()`) or run them first, as `create_pending_snapshot()` does.
- Reservations move from the handle's reserve to `delayed_block_rsv`, only if `trans->bytes_reserved` is set. Insertions are charged per leaf, not per item; the surplus is released with `btrfs_release_dir_index_item_space()`.
- An inode update with a JOIN handle reserves for itself without flushing, and can fail with `-ENOSPC` or `-EDQUOT` where the START version can't. `btrfs_update_inode_fallback()` then updates the item directly, but only after `-ENOSPC`.
- Release the path before releasing or locking a delayed node: running the items takes the node's mutex first and then leaf locks.
- A failed insertion or deletion stays queued for the commit to retry. The async worker ignores the error.

## Subvolumes and snapshots

- `btrfs_record_root_in_trans()` must precede the first change to a subvolume tree in each transaction. Starting, joining or attaching does it only for the `root` that was passed. It can fail, and creates the relocation root. Its fast path without a lock is in `Btrfs locking and waiting rules.md`.
- What `create_pending_snapshot()` and `btrfs_drop_snapshot()` must do in which order is in `Btrfs relocation, backrefs, snapshots and send.md`.
