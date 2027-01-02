What fsync must guarantee on btrfs, how the log tree delivers it, how log replay consumes it, and which rules other code must keep for it; read it before changing `tree-log.c`, `btrfs_sync_file()`, extent map or ordered extent lifetimes, or link, unlink, rename, xattr and reflink code.

Unmarked statements hold for both 6.18 (6.18.71) and 7.3 (7.3.10). "Unfixed" means unfixed upstream as of 2026-12-25. "The log" is the per-subvolume log tree `root->log_root`. EXISTS and ALL are `LOG_INODE_EXISTS` and `LOG_INODE_ALL`.

## What must survive a crash after fsync returns 0

fdatasync is the same as fsync, and the range is always widened to the whole file. Writes to and reflinks of files with O_SYNC, O_DSYNC or the attribute S end in `btrfs_sync_file()` too.

| Guarantee | Delivered by | xfstests |
| --- | --- | --- |
| Data, size and csums of the file | fast: `btrfs_log_changed_extents()`; full: `copy_items()` | generic/311, 325, 547, 703, 757 |
| Holes read as zeros after replay | hole extent items; with NO_HOLES `btrfs_log_holes()` | generic/059, 101, 177, 695; btrfs/159, 201, 209, 231 |
| Prealloc past EOF stays | `btrfs_log_prealloc_extents()` | generic/456, 483, 677; btrfs/211, 240 |
| xattrs, including deleted ones; inherited props are xattrs | `btrfs_log_all_xattrs()`, `replay_xattr_deletes()` | generic/066, 489, 745 |
| All current names of the inode, not only the fsynced one | its INODE_REF and INODE_EXTREF items; `add_inode_ref()` | generic/040, 041, 104, 520 |
| Names removed or renamed in this transaction are gone | `btrfs_log_all_parents()`; `unlink_old_inode_refs()` at replay | generic/039, 106, 107, 322, 335, 336, 343, 510, 557 |
| New parent directories exist | `log_all_new_ancestors()` | generic/498 |
| Fsync of a directory: its new entries, their inodes, and its deleted entries | `log_directory_changes()`, `log_new_dir_dentries()`; DIR_LOG_INDEX ranges | generic/034, 065, 321, 348, 690, 779, 782, 785, 790 |
| An inode whose old name was taken over is not lost | `btrfs_check_ref_name_override()`, `log_conflicting_inodes()` | generic/341, 342, 376, 480, 502, 526, 527, 784 |
| Rename or link of an already logged inode | `btrfs_log_new_name()` | generic/056, 057, 479, 534, 552, 640; btrfs/236, 239, 243 |
| Fsync of an inode with no links left | nlink 0 inode item, skipped at replay; for a directory, a forced commit in this fork | generic/509, 764, 771, 792 |
| Reflinked ranges | `last_reflink_trans`, csum handling in `log_csums()` | generic/501, 588; btrfs/056, 098 |
| Snapshots and subvolumes in the directory | forced commit | btrfs/118, 120, 341 |

## btrfs_sync_file()

- Order: start writeback without locks; take the inode lock and `i_mmap_lock`; start writeback again; read BTRFS_INODE_NEEDS_FULL_SYNC; wait; start a transaction; `btrfs_log_dentry_safe()`; unlock; `btrfs_sync_log()`. A direct IO write already holds the inode lock and says so with BTRFS_TRANS_DIO_WRITE_STUB in `current->journal_info`.
- BTRFS_INODE_NEEDS_FULL_SYNC must not get set between reading it and the end of logging. The extent map shrinker can set it, and therefore takes `i_mmap_lock` (trylock) first.
- A full sync, and every sync on zoned (zone append changes the logical address at completion), waits with `btrfs_wait_ordered_range()`, so all file extent items are in the subvolume tree.
- A fast sync collects ordered extents with `btrfs_get_ordered_extents_for_logging()`, waits only for writeback and (79541ad4ad86, in this fork) for the IO of these ordered extents, and logs from extent maps and ordered extents. File extent items may not exist yet.
- An extent map that points to space that was never written must not be logged. BTRFS_INODE_INCOMPLETE_COW_WRITE (in the releases: BTRFS_INODE_COW_WRITE_ERROR) makes a fast fsync wait for completion, which drops such maps. Every way in which a COW write can fail or be cut short must set the flag before BTRFS_ORDERED_IO_DONE, and fsync must test it after that; both releases fall short of this (last table), this fork has the fixes.
- `skip_inode_logging()` may skip only if the inode has no ordered extent left (or for a full sync, which has waited): `last_trans` is updated at ordered extent completion, so it says nothing about writes still in flight. The list that the fsync collected isn't enough: it lacks those that another fsync has logged already, maybe without syncing the log yet. Upstream looks only at the list, and the second of two fsyncs of a file can return 0 too early.
- Results of logging: 0 means sync the log; BTRFS_NO_LOG_SYNC means it is already durable; anything else means commit. For a fast sync, the commit fallback must end its handle, wait for the ordered extents, and then use `btrfs_attach_transaction_barrier()`: waiting for them with the handle open deadlocks. -ENOENT there means the transaction already committed, which is success.
- Any logging error may be turned into a commit, never into success. After `start_log_trans()`, each error must also call `btrfs_set_log_full_commit()`, because nobody else may sync the half-written log.

## What forces the full path, or a commit

NEEDS_FULL_SYNC means "the modified extents list isn't complete". Whoever changes file extent items without leaving a matching extent map on `extent_tree.modified_extents` must call `btrfs_set_inode_full_sync()`. Examples: inline extents, a truncate that dropped extents, cloning, an extent map that couldn't be allocated or split, a prealloc that failed after its first transaction (bc01295f2aec in `for-next`, and in this fork), the shrinker when it drops a map of the running transaction, and the reload of an inode whose `last_trans` is the running transaction. New inodes start with the flag.

A transaction commit is forced (BTRFS_LOG_FORCE_COMMIT, or `fs_info->last_trans_log_full_commit == trans->transid`) by:

- the `notreelog` mount option; a deleted subvolume; a subvolume created in this transaction (its root item isn't on disk);
- a new block group in this transaction (`btrfs_make_block_group()`): the log could point into a chunk that the committed chunk tree lacks;
- rename or exchange of a subvolume root; a conflicting name that belonged to a subvolume;
- in this fork: a rename over a file whose name may be only in the log, an fsync that finds an old file's new name in a new directory, and moving a committed file with link and unlink (see "Hooks" and "What a commit costs");
- a directory logged with ALL whose `last_unlink_trans` is the running transaction;
- a parent directory that was deleted; in this fork, a directory that was removed (its own fsync), or is being removed while it is logged; an inode with INODE_EXTREF items that needs its new ancestors logged (-EMLINK);
- more than MAX_CONFLICT_INODES (10) conflicting inodes; more than 32768 counted modified extents (-EFBIG);
- zoned: the first log of a subvolume when the log root tree already existed;
- any error, including a failed write of a log block.

`btrfs_set_log_full_commit()` must come before the change that the log can't express, while holding a handle, or at least before the log is unpinned or its writer ends: `btrfs_sync_log()` checks it after its writers are gone, and again before writing the log root tree.

RAID stripe tree items are not logged, so an extent that needs them can't be read after replay. Neither tree forces a commit for it (last table).

## Fields

On `struct btrfs_inode`:

| Field | Meaning and writer | Lock | After eviction and reload |
| --- | --- | --- | --- |
| `last_trans` | transaction of the last inode item update; `btrfs_set_inode_last_trans()` | `lock` | from the inode item |
| `last_sub_trans` | `root->log_transid` at the last change; also `btrfs_set_inode_last_sub_trans()` after writes | `lock` | 0 |
| `last_log_commit` | set to `last_sub_trans` when logged with ALL, not from `btrfs_log_new_name()`; lowered by `btrfs_set_inode_last_trans()` | `lock` | -1 (0 in the releases, cdf31e7ac250) |
| `logged_trans` | transaction in which the inode was last logged, in any mode; 0 means unknown | `lock` | 0; `inode_logged()` then searches the log and stores the answer. A field equal to the running transaction means yes, but never take another value for a no: upstream's `btrfs_log_new_name()` did that for the old directory, left the old name in the log, and the filesystem couldn't be mounted after a crash |
| `last_unlink_trans` | transaction of the last unlink, link or rename of the inode (of a directory: only its removal and a rename to another directory), or of a change under a directory that the log can't express | `log_mutex`, but `btrfs_log_new_name()` sets it without | `last_trans` |
| `last_reflink_trans` | extents or csums may be shared or older than the transaction | VFS lock | `last_trans` |
| `last_dir_index_offset` | highest dir index logged; shares storage with `new_delalloc_bytes` | `log_mutex` | 0; read back from the log |
| `first_dir_index_to_log` | where `log_new_dir_dentries()` starts; shares storage with `delalloc_bytes` | READ_ONCE/WRITE_ONCE | 0 |

- Reload must be pessimistic: a field used to skip logging must come back as "something may have happened in `last_trans`" (`btrfs_read_locked_inode()`). generic/106, 552, 557 and 640 evict inodes to test this. So don't add a field that makes the fsync of a file commit: after memory pressure, each fsync of a file that was changed before in the transaction would commit.
- BTRFS_INODE_LINKED_ACROSS_DIRS (this fork): the inode got a link in another directory than that of the linked name, or from an open file whose name was gone. Only valid if `last_unlink_trans` is the running transaction (`set_last_unlink_trans()` clears it otherwise). After a reload it is set if the inode has several names.
- BTRFS_INODE_DIR_LOGGED_ALL (this fork): the directory was logged with ALL. Only valid if `logged_trans` is the running transaction. Not set after a reload; then `need_log_old_parent()` looks in the log for a range that ends at (u64)-1, which only ALL writes. Logging the directory again to be safe would commit, as its `last_unlink_trans` is pessimistic after a reload.
- BTRFS_INODE_COPY_EVERYTHING (set by `btrfs_setxattr()` and `btrfs_log_new_name()`): refs or xattrs changed, so a fast sync must log all items up to the xattrs again. Who adds an xattr must also clear BTRFS_INODE_NO_XATTRS.

On `struct btrfs_root` (for a subvolume, and for `log_root_tree` itself), all under `root->log_mutex` unless noted: `log_transid` (the sub-transaction that new writers join), `log_transid_committed` (last one finished, whether or not it succeeded), `last_log_commit` (last one that succeeded, read and written without the mutex; only the task that writes the super block sets it, and only for its own root), `log_commit[2]`, `log_ctxs[2]` (contexts waiting for a result), `log_writers` (atomic). 6.18 also has `log_batch`, `log_start_pid` and BTRFS_ROOT_MULTI_LOG_TASKS, which let a sync wait for more writers to join; 7.3 dropped that (5093038fc21d9, 4bdec1b14b1f0).

## Logging one inode

- The `log_mutex` of two inodes is never nested: `btrfs_log_inode()` queues conflicting inodes and new dentries, and logs them after it released the mutex.
- EXISTS logs inode item, refs and xattrs, but no extents and no dir entries. Symlinks are always logged with ALL, since an EXISTS symlink would be empty.
- The inode item with EXISTS: generation 0 unless the inode was already logged in this transaction, and `i_size` from `get_inode_size_to_log()` (the size already in the log, otherwise the committed one, otherwise 0; never more than the size in memory). Logging the in-memory size without the extents would make a hole or lose the size of an earlier fsync. This also goes for the item that `btrfs_log_inode()` logs separately when the leaf with it wasn't changed in the transaction; upstream logs the current size there. Generation 0 tells replay not to overwrite the item. `nbytes` isn't set in the log; replay recomputes it.
- Every mode must log all xattrs, because replay deletes each subvolume xattr that the log lacks.
- For `i_nlink == 0`, the delayed inode must be flushed first, or the last ref would be logged and replay would bring the name back. Replay ignores everything that the log has about such an inode, so a directory must not be logged in this state: what was moved or removed from it before would be forgotten. In this fork, `btrfs_log_inode()` commits instead, and the code for conflicting inodes treats such a directory as if it were gone already (`iget_conflicting_inode()`), which needs no commit. Upstream relies on `last_unlink_trans`, which a rename over the directory doesn't set there, and which isn't looked at again when the directory has been logged, though another task can move something out of it and remove it until then.
- Never modify the log tree while holding a lock on a subvolume tree leaf, which can deadlock: clone the leaf first (`clone_leaf()`).
- Load inodes with `btrfs_iget_logging()` (NOFS, and in this fork -ENOENT for a deleted inode that is still being evicted, see "Eviction" in "Btrfs locking and waiting rules.md") and drop them with `btrfs_add_delayed_iput()`: a final iput would evict the inode under our locks and handle.

Extents:

- `btrfs_log_changed_extents()` walks `modified_extents` and logs maps with `generation >= trans->transid`. A pinned map has generation `(u64)-1` until `btrfs_unpin_extent_cache()`. While a map is EXTENT_FLAG_LOGGING, PINNED or on the modified list, it must not be merged.
- Csums come from the collected ordered extents first (BTRFS_ORDERED_LOGGED_CSUM says that they were taken) and from the csum tree for the rest. For a compressed extent, log the csums of the whole extent.
- Csum items in the log must not overlap, or lookups miss some and replay loses them. When `last_reflink_trans` is the running transaction, `log_csums()` deletes the range first, with `log_csum_range` locked.
- An ordered extent that was logged but isn't complete gets BTRFS_ORDERED_PENDING and a count in `transaction->pending_ordered` (tested and set under `ordered_tree_lock`; `btrfs_remove_ordered_extent()` drops it). The commit frees the log, so it waits until the count is 0, or the only record of the extent would go away.
- With NO_HOLES, a full sync must log explicit holes (`btrfs_log_holes()`), since replay can't otherwise know that old extents must go. 7.3 skips the search if the inode has no BTRFS_INODE_PREALLOC flag and `i_size <= inode_get_bytes()` (4096e2a06f43f): this relies on `nbytes` counting each logical block once.
- Prealloc at or past `i_size` is logged only by `btrfs_log_prealloc_extents()`, from the subvolume tree, and only with BTRFS_INODE_PREALLOC.

Directories:

- Only DIR_INDEX items are logged, plus DIR_LOG_INDEX items, each saying "the log is complete for this range of indexes". Replay deletes subvolume entries that are in a range but not in the log: a range that is too wide deletes live files, one that is too narrow brings deleted names back.
- `btrfs_log_get_delayed_items()` must run before the subvolume tree is searched: an item that moves from the delayed node to the tree in between is then seen twice, and not missed. Below a directory whose delayed items are being logged, `btrfs_log_inode()` runs a subdirectory's delayed items instead, to limit the recursion.
- An item of this transaction can be in the subvolume tree while its deletion is still a delayed item, if a worker ran in between. The first log of a directory copies it, and must then delete it from the log, not only add a range item for the deletion. Upstream only does the latter, so a name that was removed before the fsync comes back.
- An index at or below `last_dir_index_offset` counts as already logged and is skipped without a warning, so indexes must be logged in ascending order.
- Inodes of new entries, and parent directories, are logged without their VFS lock, so keys can vanish between two searches. A search that goes on from a remembered key must take the next key that exists, no more (`btrfs_search_slot_for_read()`): `btrfs_search_slot()` that returns 1 is already there, and `btrfs_next_item()` after it skips one, whose file replay then deletes. Upstream does that in `log_dir_items()`.
- Only the directory's `log_mutex` keeps out a rename or unlink, and only their part that updates the log. So everything that is read of the directory, including the flush of its delayed items, must be read under it.

Parents and conflicts:

- If `last_unlink_trans` is the running transaction, `btrfs_log_all_parents()` logs with ALL each parent that the commit root knows, because one that is no longer a parent must lose the name. `need_log_inode()` doesn't tell whether a directory was logged with ALL or only with EXISTS, for example as a conflicting inode or because it was renamed itself. Upstream then skips the directory, and replay leaves the inode with both names; if the inode is a directory, the filesystem can't be mounted (`guest/fsync-old-parent.sh`). This fork checks BTRFS_INODE_DIR_LOGGED_ALL, too.
- `log_all_new_ancestors()` may follow the dentry only if the inode has one link and `last_unlink_trans < transid`, since the dentry used for the fsync may be unlinked. 6.18.y lacks the second condition and loses the file (c0c1d820ec64, in this fork).
- The same holds for an inode that is logged only because its name was taken over: log replay skips a ref whose directory doesn't exist and then deletes an inode without names. Upstream doesn't look at the new directories of these inodes and loses committed files; this fork forces a commit (`log_all_new_ancestors()` with a NULL `parent`). An inode that is logged because its directory is logged has the same problem, but the check for that made too many fsyncs commit, so it is open: (5) in "Btrfs changes from 6.18 to 7.3.md". It needn't look above a directory that is in the log: whatever logs a directory also logs its new ancestors, or forces a commit, before the log can be synced.
- Conflict rule: for each name logged for an inode, if the commit root has another inode under that parent and name, that inode must be logged too (or, if it is a directory that was deleted since, its parent with ALL). Otherwise replay removes the old name and then deletes the other inode, which has no name in the log. An INODE_REF item holds all names of the inode in one directory, but for those that don't fit, and an INODE_EXTREF item can hold several: check every one. Upstream's `btrfs_check_ref_name_override()` stops at the first name of an item that the commit root knows; this fork checks all. With `mv b b2; mv e e2; echo x > b; ln b e; fsync b` (`b` and `e` committed earlier, same directory), a crash lost `e2`.

## Hooks in link, unlink and rename

- `btrfs_record_unlink_dir()` must run before the unlink. For a rename to another directory where neither the old directory nor the inode was logged, it also sets the old directory's `last_unlink_trans`, so that its fsync commits: the log couldn't tell where the file went. A link into another directory followed by an unlink moves a file too; upstream ignores that and loses the file, even one that was committed long ago. This fork treats it like a rename if the inode is old and has BTRFS_INODE_LINKED_ACROSS_DIRS. "Has other names and changed in this transaction" isn't enough as a condition: it made each fsync of a directory commit after dpkg's backup links, after rsync into a tree of hard links, and after the removal of two links of a file.
- A rename over a file that got its name in this transaction removes the name from the log. If it doesn't log the new name, because neither the renamed inode nor its old directory is in the log, then nothing has the name any more. So this fork calls `btrfs_set_log_full_commit()` if the replaced file is in the log (`btrfs_record_replaced_inode()`); upstream loses the name. It does the same if a replaced directory is in the log, as `last_unlink_trans` doesn't tell that it was renamed within its parent. If a replaced file has other names, it can also be logged later in the transaction, and with another name in the same directory (which it can get after the rename), its INODE_REF item without the replaced name removes the committed name at replay. That is open: to notice it takes a field that a reload must set pessimistically, and that costs more than the bug.
- `btrfs_rename()` doesn't call `btrfs_record_unlink_dir()` for a file that it replaces, though unlink does (for a directory, this fork does it, as rmdir). So a hard-linked file can lose a name that no log mentions, and `ln t/a n/a; mv c t/a; rm t/a; fsync t` loses the old file (open). The call alone only helps if the old file is fsynced afterwards, and treating the rename like an unlink commits after each backup with a link (`ln f backup/f; mv new f; fsync .`), where nothing is lost.
- An exchange changes two inodes and two directory entries, and the log would need all of them. A whiteout is a third inode in a rename. The kernel logs only what `btrfs_log_new_name()` knows about, so one of the paths can be missing after a crash (open). After an exchange, it takes one of the two that was created, linked or renamed in the same transaction and not fsynced since: in thousands of random exchanges, all cases that lost a path had that, so to write a file or tree, fsync it, and swap it in is safe. After a rename with a whiteout, it is the whiteout, so that a file of a lower layer of overlayfs is visible again. A forced commit fixes both, but overlayfs and programs that swap files do this regularly, and each time the next fsync is a full commit.
- Deleting or creating a subvolume or snapshot must set `last_unlink_trans` of the parent (`btrfs_record_snapshot_destroy()`, `btrfs_record_new_subvolume()`), because replay can't handle dentries that point to root items. rmdir passes it on to the parent; a rename that replaces such a directory must do that, too. If the directory itself is in the log already, only a full commit helps: its old name is gone from the log's view, and nothing looks at the directory again (`btrfs_record_dir_removal()` in this fork does both). The stub that a snapshot has in the place of a nested subvolume is such a dentry as well, though it looks like an empty directory (`btrfs_unlink_subvol()`). Upstream misses the last two, and then the filesystem can't be mounted after a crash: `failed to delete reference to NAME` or -ENOENT.
- A dir index that the committed tree has must not be used again in the same transaction: the log can have the new entry without knowing that the old one is gone, and replay fails with -EEXIST. `index_cnt` only grows while the inode is in memory, so what matters is `btrfs_set_inode_index_count()` after a reload; this fork looks at the commit root, too, if the directory was changed in this transaction.
- Unlink removes the name from the log if the inode or directory is logged (`btrfs_del_inode_ref_in_log()`, `btrfs_del_dir_entries_in_log()`). For the renamed inode, `btrfs_log_new_name()` does it instead. The deletion of an inode's last INODE_REF is a delayed item (`btrfs_delayed_delete_inode_ref()`), so the subvolume tree still has the name, and `btrfs_log_inode()` runs the item only if `i_nlink` is 0. So this fork removes the ref from the log after `drop_nlink()` and `btrfs_update_inode()`; upstream does it before, and another task can log the name again in between.
- Rename and exchange must hold `btrfs_pin_log_trans()` on the old and the new root from before the first unlink until after `btrfs_log_new_name()`. Otherwise a concurrent log sync can persist the file with neither name. Each pin needs a `btrfs_end_log_trans()` on every path.
- The pin keeps the log from being synced, not from being written: another fsync can log one of the directories in the middle of the rename, and see that the old names are gone but not the new one. `logged_trans` is set only at the end of `btrfs_log_inode()`, so `inode_logged()` says no about a directory that is being logged. Who decides by it not to update the log must wait for the `log_mutex` first (`inode_logged_or_logging()` in this fork; `btrfs_record_unlink_dir()` waits for the inode's anyway). If the answer decides what a later logger must do, check and set under the same lock. Upstream loses the name. The wait doesn't help if a file from another directory takes a name, as the rename has no reason to log anything: if the new directory is logged during these few microseconds, the name is lost (open; it needs a loop of renames next to a loop of fsyncs to see it).
- `btrfs_log_new_name()` must not update `last_log_commit` or join `log_ctxs`: nobody syncs the log for it, so a later fsync must not think that it is done.

## What a commit costs

An fsync that syncs the log writes a few blocks. One that commits writes all that changed in the filesystem since the last commit, and holds up everyone who starts a transaction meanwhile. On an idle filesystem the two take the same time, so a benchmark of one program shows nothing: count commits instead (first line of `/sys/fs/btrfs/UUID/commit_stats`).

`btrfs_set_log_full_commit()` or a pessimistic `last_unlink_trans` is an easy fix for anything that the log can't express, and each looks rare until you count what dpkg, rsync, git, a mail server, overlayfs or a database do. So force a commit only where the file or name is lost otherwise, run `btrfs-tests/guest/fsync-commits.sh` after each change, and add to it what the change could touch. In December 2026, five fixes in this fork were taken back, one was narrowed, and one was replaced by a truncate of the log, because of that: in 13 of 72 patterns (the test has the 54 that say most), they turned up to every fsync into a commit, against bugs that mostly lose only a name (the contents still exist under another one, or were never fsynced). Four patterns commit more often than upstream, because it loses a file or a name in them: a file that moves into a new directory while another one takes its old name and is fsynced (once per directory); replacing a file that was fsynced a moment ago with one that wasn't, before some other fsync; and the same when the next fsync is that of the directory, which saves the name in upstream, too, but too late to tell; and an fsync of a directory after files in it that were changed and evicted are unlinked (twice as often).

A wait for an inode's `log_mutex` in link, unlink or rename (`inode_logged_or_logging()`) is cheap: with eight tasks that rename or unlink and four that fsync, all in one directory, the added waits were at most 2.3 ms of the tasks' 8 s. That was counted in the kernel. Comparing the throughput of two kernels in VMs doesn't show such things, unless the machine is idle: the same kernel varied by 20% against itself.

## Syncing the log

- `start_log_trans()` increments `log_writers` and puts the context on `log_ctxs[log_transid % 2]`. One task commits that sub-transaction and hands its result to all contexts on the list.
- `btrfs_sync_log()`: under `root->log_mutex`, wait for the previous sub-transaction and for `log_writers == 0`, start IO on the log's blocks (EXTENT_DIRTY_LOG1 for even ids, LOG2 for odd), copy the log's root item, and advance `log_transid`. Only now may new writers in; they COW, because written blocks have the WRITTEN flag. Then, under `log_root_tree->log_mutex`, it does the same for the log root tree (whose blocks of both marks it writes), and waits for both sets of blocks before writing the super block.
- The super block is written under `tree_log_mutex` from `super_for_commit`, only the primary copy, and not if BTRFS_FS_ERROR is set after taking the mutex ("Btrfs transactions and the commit.md" says why).
- Every failure must set full commit, before others can sync the same log. Two don't (unfixed): `btrfs_alloc_log_tree_node()` on zoned, and `btrfs_wait_tree_log_extents()` when another task commits the log root tree.
- Write errors of log blocks are in BTRFS_FS_LOG1_ERR and LOG2_ERR, which belong to the filesystem, not to a root. Whoever waits first clears them.
- Lock order: inode lock and `i_mmap_lock`; transaction handle; then either `root->log_mutex` alone, or (as a log writer) `inode->log_mutex`, the delayed node mutex, log tree blocks. The `log_mutex` of two roots, and `tree_log_mutex`, are never nested in each other.

## Lifetime of log blocks and logged extents

- Log blocks have no extent items and no delayed refs. A block that COW replaces goes back to free space, or is pinned if it was written; freeing a whole log pins all its blocks (`clean_log_buffer()`). Logs are freed in `commit_fs_roots()` (which expects no writers), `switch_commit_roots()` for dropped roots, and `btrfs_drop_all_logs()` on abort.
- Log trees take no references on data extents; replay does. Space freed in this transaction must therefore stay pinned until the commit, even space allocated in the same transaction, if a synced log may point to it.
- The comments in `btrfs_log_inode()` and `btrfs_alloc_log_tree_node()` that say the log takes references on extents are wrong, and so is the -EAGAIN remark above `btrfs_sync_log()`.
- Zoned: log blocks go to one dedicated block group (`fs_info->treelog_bg`, `treelog_bg_lock`) and the log root node is allocated in `btrfs_sync_log()`, to keep writes sequential. -EAGAIN from writing (a hole) is tolerated for the subvolume's log, and forces a commit for the log root tree.

## Replay

`btrfs_replay_log()` runs at mount, also a read-only one, and an error fails the mount. It is skipped with `rescue=nologreplay` and after falling back to a backup root. Everything is one transaction, with BTRFS_FS_LOG_RECOVERING set: inode updates aren't delayed, eviction doesn't delete, and link and unlink don't touch directory times.

Each stage runs over all logs:

1. `LOG_WALK_PIN_ONLY`: pin all log blocks, so that replay can't allocate over them. With mixed block groups, logged data extents are excluded here too.
2. `LOG_WALK_REPLAY_INODES`: for each inode item with links: delete xattrs and dir entries that the log lacks, `overwrite_item()`, drop extents from the aligned `i_size` on, put the inode on the fixup list. The extent drop happens for EXISTS inodes too, although their prealloc past EOF isn't logged, so committed prealloc is lost (`xfs_io -c "falloc -k ..."`, sync, `ln` into a directory, fsync the directory; unfixed).
3. `LOG_WALK_REPLAY_DIR_INDEX`: add entries whose inode exists. A name whose ref is in the log is left to stage 4.
4. `LOG_WALK_REPLAY_ALL`: xattrs, `add_inode_ref()`, extents. Then `fixup_inode_link_counts()`: set `i_nlink` to the number of refs, and add an orphan item if there are none. Until then the count means nothing: `unlink_inode_for_log_replay()` leaves it as it is, so every inode that it takes a name from must be on the fixup list. This is where an inode that lost its name without being logged gets deleted.

- The log can have extents beyond the logged `i_size`: a file that was fsynced, truncated, and logged again with EXISTS for a new name has the new size and the old extents. Upstream adds them, and the old data shows up when the file grows; this fork truncates the log to the new size (`get_inode_size_to_log()`). If the file grew again before it got the name, the old data is still there up to the new size, as nothing remembers how small the file was. Prealloc past EOF is logged on purpose.
- `overwrite_item()`: a directory's `i_size` is rebuilt from the names and not taken from the log. For generation 0 and an existing item, it only takes a nonzero `i_size` of a regular file.
- `btrfs_insert_empty_item()` returns -EOVERFLOW if the existing item and the new one don't fit in a leaf together, and hasn't split anything then. Upstream extends the item in place and can hit the BUG in `btrfs_extend_item()` at each mount; this fork deletes the item and inserts the new one.
- `replay_one_extent()` adds a ref if the extent item exists, and otherwise creates it with `btrfs_alloc_logged_file_extent()`, which first takes the range out of free space. Delete csums of the range from the csum tree before inserting the logged ones, or they overlap.
- After an unlink, delayed items must run before the next lookup in the tree (`unlink_inode_for_log_replay()` does this).
- Errors must go through `btrfs_abort_log_replay()`, which prints the leaves once.

Other changes in 7.3: `wait_log_commit()` tests `log_commit` itself and returns whether it waited (31ffb32245be3, 3ccdd23e9f8f3), and a missing csum root gives -EUCLEAN (2b4cb4e58f346).

## Fixes after v7.3

In linus/master as of 2026-12-24. The columns say whether the release has the bug. This fork has the fixes marked with *.

| Commit | Bug | 6.18.71 | 7.3.10 |
| --- | --- | --- | --- |
| 1dc49a72e4375 * | fsync returns before another task's sync of the same inode's log is on disk | yes | yes |
| 5e6bc6250f7f1 * | `btrfs_sync_log()` returns 0 after another task gave up on the log root tree | yes | yes |
| 79541ad4ad860 * | fast fsync tests COW_WRITE_ERROR before the write's end IO sets it, and misses direct IO in flight | yes | yes |
| e8e6ad5eda8c8 * | COW_WRITE_ERROR isn't set for failures before bio submission or for truncated ordered extents | yes | yes |
| f2f4336e8a1cc | extents that need the RAID stripe tree are logged; reads give EIO after replay (btrfs/363) | yes | yes |
| c0c1d820ec648 * | fsynced file lost after link into a new directory and unlink of the old name | yes | no (a35354402a298) |
| eb11039d8a3ca | `walk_up_log_tree()` stops one level early; needs a log of 8 levels | yes | yes |
| 0d8c05fe050ab | `overwrite_item()` allocates up to a node size with kmalloc; replay can fail | yes | yes |
| 4ef2c403d24c3 | modified extents are counted twice, so the commit comes at half the limit | yes | yes |
| bc609aaa4af67, 5ca52e0195533, a41f25c877c16 | missing csums aren't noticed when logging (now: warn and commit) | yes | yes |

## Testing

- dm-flakey: `_flakey_drop_and_remount` drops all writes from then on, unmounts, and mounts again, which replays the log. Nearly all tests in the first table do this.
- dm-log-writes (needs LOGWRITES_DEV) records every write, flush and discard, so each FUA can be replayed and checked: generic/455, 457 (fsx), 482 (fsstress), 757 (async direct IO); btrfs/172, 192 (snapshots), 196 (fsync in several subvolumes), 206, 291. Only these see bugs in the order of log blocks, log root tree and super block.
- btrfs/119 and 166 cover replay with qgroups. generic/547 fsyncs a whole fsstress tree and compares it after the crash.
- `./check -g log` runs nearly all dm-flakey tests (not generic/348, 456 and btrfs/166), `-g replay` most dm-log-writes tests (not generic/757, btrfs/196 and 291).
- By hand: mount with `commit=300`, fsync, copy the idle device with `dd iflag=direct`, unmount, `btrfs device scan --forget`, and mount the copy.
- A plain crash test can't find a missing wait or flush. Those need delays in the code, or failing IO.
- `btrfs-tests/run-crashfuzz` makes random link, rename, unlink, exchange, whiteout, subvolume and fsync calls in a few directories, copies the disk after an fsync, mounts the copy, and compares it with what was fsynced or committed. It found most of the name bugs above in a few thousand rounds. Drop the caches between calls, and add enough entries to run the delayed items (more than 500), or the bugs with evicted inodes don't show.
