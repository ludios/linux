This note is a checklist, drawn from the bugs that btrfs fixes really repaired, for reviewing a diff that touches fs/btrfs; read it before you review one, and use the tables to look up range ends, helper contracts and feature combinations.

The rules come from the 433 btrfs commits with a `Fixes:` tag between v6.12 and 2026-12-24, in Linus's tree and `for-next`. "Grave" counts those that lost or corrupted data, used freed memory, deadlocked or aborted a transaction; the classes, which cover 426 of them, are one reader's judgement. Each commit named here is a fix, given as an example of the mistake it repaired. Many are newer than 6.18.71 and 7.3.10, so the code around your diff may still have the mistake. A name in quotes ending in ".md" is a sibling note.

## Where the bugs are

| Main class of the fix | Fixes | Grave |
|---|---|---|
| Error path that skips a cleanup, does it twice or does it in the wrong order | 90 | 24 |
| Plain logic: inverted or dropped condition, wrong variable, lost side effect | 71 | 8 |
| Return value lost, positive value misread, or an error returned where none is due | 54 | 18 |
| Race, or a commit root read without protection | 39 | 19 |
| Block, folio and byte units, integer width, range ends | 29 | 6 |
| Counter not adjusted, field not initialized or not reset | 28 | 7 |
| A feature or profile the author didn't think of | 27 | 10 |
| Deadlock, or an allocation or wait forbidden in its context | 24 | 17 |
| Lifetime: use after put, after unlock, after wake-up | 22 | 20 |
| ioctl, sysfs and stream contracts; missing validation of disk data | 22 | 1 |
| fsync and the log tree | 12 | 12 |
| Missing, needless or late transaction abort | 8 | 8 |

- Review "no functional change" patches and small fixes as strictly as features: many of these bugs came in with a cleanup or an earlier fix.
- Half of the bugs were at least 2.5 years old when fixed: code around the diff isn't right because it is old.
- The files that most of the fixes touch are inode.c (52), zoned.c (41), volumes.c (25), ioctl.c and extent_io.c (24 each), disk-io.c (22) and tree-log.c (21).

## First steps

1. Read whole functions, not hunks: `git show -W SHA -- fs/btrfs`. The broken line of an error path is often an unchanged one, such as an old `return` below a new acquisition.
2. For each function whose contract changes (what it consumes, frees, locks or returns), read every caller: `rg -n '\bNAME\(' fs/btrfs`. Then read every callee whose result the diff starts to use.
3. If the diff fixes a bug, look for the same mistake in sibling functions and in the other callers, and ask what the fix now does twice. a11224a016d6 (leaks in `create_space_info()`) freed what the sysfs helper had already freed, and needed 3f487be81292.
4. If the diff removes code, list each side effect of the removed lines (a flag set, a statistic, a lock released early, a dirty tag cleared) and find where it happens now. Losses: ec1f3a207cdf (scrub no longer counted device errors), 14f9161e8720 (all direct writes became serialized).

## Error paths

- **Every early exit must undo everything above it, state as well as memory.** For each `return`, `goto`, `break` and `continue` after the first acquisition, list what is held: references, locks, reserved bytes, a transaction handle, a filesystem state bit, a saved NOFS scope. State bits are easy to forget: 6881f45d0eb5 (`BTRFS_FS_STATE_REMOUNTING`), 3565893cc72c (`BTRFS_FS_CREATING_FREE_SPACE_TREE`, which makes `btrfs_run_delayed_refs()` return 0 without running anything).
- **An acquisition that moves up passes old exits.** Look for a `return` between the new place and the old one: f15fb3d41543. The same happens when a function starts to own an argument: f260c6aff0b8.
- **Loops:** what do the earlier iterations still own when a later one fails, and does the cleanup after the loop also run when the body returns? 6d8ba4572922, 5a4041f2c472.
- **A failure after publication needs a rollback, not only a free.** Lists, counters, sysfs entries and superblock copies that others can already see must be restored: f5166f53b60b (sprout after a failed device add).
- **Find out who releases on failure before adding a release.** After an error a callee may have released the argument, and after a success it may have taken it over: see the table.
- **An end function runs only if its start function succeeded**, unless the start function says otherwise: 7e5a5983edda (a failed `reloc_chunk_start()` cleared another task's running flag).
- **Conversions to `BTRFS_PATH_AUTO_FREE`, `AUTO_KFREE` or `__free()`:** look for a leftover explicit free (564d59410c39), and for order. The automatic release runs at the end of the scope, so the path still holds its tree locks during `btrfs_end_transaction()` (6397813cc604) or `iget_failed()` (1e1f2055ad5a) unless `btrfs_release_path()` comes first.
- **Clearing extent bits is a release too.** Once a callee has unlocked a range, another task may have locked it or made it delalloc again, and clearing the bits a second time takes away that task's state: 7458d4a43d21 (`run_delalloc_nocow()`).
- **`extent_clear_unlock_delalloc()` must run before the ordered extent of the same range is finished**, otherwise the inode's block reserve leaks: 826057317981, a36ef88035bc. 6.18.71 and 7.3.10 lack both fixes and still have the wrong order.

| Helper | Contract |
|---|---|
| `btrfs_reserve_extent()` | On success the bytes have moved from `bytes_may_use` to `bytes_reserved`, so later failures must call `btrfs_free_reserved_extent()` and must not lower `bytes_may_use` again (82323b1a7088). On failure `bytes_may_use` is untouched. It may return less than was asked for. For data, the caller must also call `btrfs_dec_block_group_reservations()`. |
| `btrfs_free_reserved_extent()`, `btrfs_free_reserved_bytes()` | The first also returns the range to the free space cache; the second only changes counters. `is_delalloc` must be the value that the reservation used. |
| `btrfs_prealloc_file_range()` | Consumes or releases the data reservation on success and on failure (81462598d612). |
| `btrfs_check_data_free_space()`, `btrfs_delalloc_reserve_space()` | If the qgroup or metadata reservation fails, they free the changeset and set the pointer to NULL. If there is no data space, they leave it alone. |
| `btrfs_add_chunk_map()` | On failure the caller still owns the map. |
| `btrfs_sysfs_add_space_info_type()` | On failure it has freed the space_info, because `kobject_put()` calls its release function; a `kfree()` after it is a double free (a7449edf9614). |
| `btrfs_orphan_add()` | Aborts the transaction itself on failure. |
| `btrfs_put_block_group()`, `btrfs_put_ordered_extent()`, `btrfs_put_transaction()` | Don't accept NULL, unlike `btrfs_free_path()`, `btrfs_put_root()`, `btrfs_put_bioc()`, `free_extent_buffer()`, `btrfs_free_extent_map()` and `btrfs_free_chunk_map()`. |

## Return values

- **Follow each error to the `return`.** Look for `ret` assigned again before it is tested (9db9c7dd5b4e), a second variable that is never merged, `break` that leaves only the inner loop (41c8899d5989), `goto out` turned into `continue` (2d83ed6c6c46), and an initial value such as `-ENOTTY` that a new first call overwrites (9985f1643ac3).
- **Positive values must not leak** to callers, or into `btrfs_abort_transaction()`: 75a41e3e51eb (an ioctl returned 1), a03fa6518454 (abort with 1). For each new `return ret` ask whether `ret` can be positive. Check these:
  - `btrfs_search_slot()`, `btrfs_search_slot_for_read()`, `btrfs_find_root()`, `btrfs_next_leaf()` and `btrfs_previous_item()`: 1 means "not found".
  - `btrfs_zone_finish_one_bg()` and, before 4f07b5c0da3e, `btrfs_zoned_activate_one_bg()`: 1 means that one was finished or activated. 8bc4d7209611 skipped a metadata reservation because of this.
  - `quick_update_accounting()` and `__del_qgroup_relation()`: 1 means that qgroups are now inconsistent.
- **NULL, `ERR_PTR` and "not found" differ by function.** `btrfs_find_chunk_map()` returns NULL, `btrfs_get_chunk_map()` returns an `ERR_PTR`. `btrfs_lookup_dir_item()` returns NULL for a miss, and before 3ddc4c9b8ec2 (in neither release) the path still holds its locks then. `btrfs_select_ref_head()` can return `ERR_PTR(-EAGAIN)`; keeping that pointer across a `continue` crashed in 486f8298b618. `&ptr->member` of an `ERR_PTR` is no longer an `ERR_PTR` (50fecb8cf069).
- **A new errno meets old tests.** When a callee starts to return an error it used to hide, or a different one, search all callers for `-ENOENT`, `-EEXIST`, `-EAGAIN` and `-ENOSPC`: 7ebf381a6942 (log replay skips `-ENOENT`, which a helper began to return for a missing inode).
- **`BTRFS_LOG_FORCE_COMMIT` is -(MAX_ERRNO + 1)**: `ret < 0` is true for it, `IS_ERR(ERR_PTR(ret))` is false. `BTRFS_NO_LOG_SYNC` is a positive number. Neither may reach user space.
- **A zero return isn't proof of work.** `btrfs_run_delayed_refs()` returns 0 on an aborted transaction, and `btrfs_end_transaction()` on a nested handle returns 0 even after an abort.
- **Is the new error really an error?** Races with a commit, an aborted filesystem and optional state often make it a normal outcome: 86c76a3fcde5 (an `-EAGAIN` meant to trigger a commit reached fsync callers), d00b85308abe (raid56 checked data without checksums).

## Accounting and initialization

- For each counter changed, name the statement that undoes it on success, on failure, and when less was allocated than was reserved (forgotten in 68a135013bf7). What is reserved only in some cases is released under exactly the same condition: d3914d6030aa. "Btrfs space, block groups and delayed refs.md" follows each byte.
- Compare signed and unsigned carefully where a counter can dip below zero: d459ee05a113 (a negative zone count read as free zones), 19eff93dc738 (a reclaim threshold).
- A new field must be set in every constructor, including the path for cached or reused objects: 0ef349734a93. It must also be reset where the object starts a new life, such as a zone reset: 5fabb1cf25d7, 8b773f7853cb.
- A new flag or extent bit must be added to every mask that lists its siblings: `rg -n 'SIBLING' fs/btrfs`. 2095bed19b78: folio release dropped a direct IO lock, because `try_release_extent_state()` didn't preserve `EXTENT_DIO_LOCKED`.

## Lifetime

- **A waiter that owns the memory may free it as soon as the condition is true.** `if (atomic_dec_and_test(&obj->pending)) wake_up(&obj->wait);` touches `obj` after the waiter could have seen zero and freed it: 3414d910c42d (raid56), 47e9ac2ba2aa (scrub), d29662695ed7 (encoded read). An equivalent atomic operation doesn't help (05b36b04d74a did only that); use a completion, or wake up under a lock that the waiter also takes. Search: `rg -n -A3 'dec_and_test|dec_return' fs/btrfs | rg wake_up`, then ask who frees the object.
- **Take the reference, or read the field, before you drop the lock that keeps the object alive:** 5eba960ca42f, e2f0943cf373. The same holds before a release that another thread will do: 59f37036bb7a used `inode->root` after it queued the inode for a delayed iput.
- **sysfs:** an open sysfs file can still run its show function until the kobject is deleted. Delete the kobject before you free or change what it shows: b64271a138d6 (qgroups), 9383a7fdcb27 (missing device).
- **Devices:** a `struct btrfs_device` found under RCU is valid only until `rcu_read_unlock()`, and its name only under RCU. To keep the device, hold `device_list_mutex`: 178b4827fb82, aa62a1c9bab9.
- **A callee must not end a transaction handle that its caller still owns:** a8813a923f9e.

## Races, commit roots and deadlocks

- **When a patch narrows or removes a lock, list everything the lock protected,** also by accident: values now read before it is taken (`i_size` in efa11fd269c1), what another path assumes of its holders (fsync relied on direct writers to finish their IO under the inode lock, ad4bb983915d), objects replaced between lookup and erase (f6a6c280059c needed `xa_cmpxchg()`).
- **Bitfields that share a word need the same lock for every write:** 38e818718c5e (`btrfs_space_info::full`).
- **A search with `search_commit_root` and `skip_locking`** needs one of the protections that "Btrfs trees, paths and extent buffers.md" lists under "Commit roots". Without one, a commit frees the nodes under the reader: 0594e3423f4b. A path filled this way doesn't stay valid across a scrub pause: 0f2933376f41. Search: `rg -n 'search_commit_root = ' fs/btrfs`.
- **State that must agree on disk belongs in one transaction:** f2363e6fcc79 set an incompat bit only after the commit that needed it.
- **Unmount:** a new worker, or a new way to queue work, must have a place in `close_ctree()` after which nothing can queue it again: a26bf338cdad.
- **For each wait or reservation, ask what the caller already holds.** "Btrfs locking and waiting rules.md" has the full order. The shapes that occurred: reserving space with folios or extents locked, while flushing needs them (ba02eab28041); starting a transaction with an extent range locked over a dirty folio (d70033b25409); locking an extent range after joining a transaction instead of before (7d6872ccbd56); `GFP_KERNEL` with a leaf locked (8731f2c50b0b); waiting for a space ticket that only the waiter's own work, here relocation, can fill (814c3b4ea357); path lookup under `device_list_mutex` (108cc8733989).
- **`btrfs_end_transaction()` takes locks:** it creates pending block groups, which needs `chunk_mutex` and locks in several trees. Release paths first.
- **Allocations:** `kvmalloc()` of more than a page can fail just because a fatal signal is pending; where a failure aborts, killing a process then turns the filesystem read-only (b915605b2d7f). With `IOCB_NOWAIT` or `IO_URING_F_NONBLOCK`, each allocation, lock and folio lookup must be non-blocking (31ac0b8de66b, 85c98fd512bb).

## Transactions and aborts

- After the first change to a tree, a failure must abort unless the function restores what it changed. Before the first change, return the error without an abort, unless an earlier step of the same transaction depends on this one. Missing aborts: 97fcd34aa9fd (inode update after punching a hole), 0f475ee0ebce. Look in particular for a `btrfs_update_inode()` whose error is ignored, or returned without an abort, after items were dropped.
- An abort that a user can provoke with valid input is a bug. Test for the condition first: 2d1ababdedd4 (file names with the same hash), e1b18b959025 (item overflow in the UUID tree), 576cbaa2dc02 (rename exchange with a subvolume stub).
- Abort before you drop a lock whose waiters must see the abort: 529c01c3dc0d (a log sync waits for `tree_log_mutex`).
- Cleanup that must work on a full filesystem starts its transaction with `btrfs_start_transaction_fallback_global_rsv()`: 76bf149cd029.
- `btrfs_abort_transaction()` must get a negative errno. 6.18 stores a positive one as it is, and `btrfs_end_transaction()` returns it. 7.3 negates it, but uses the sign to mark the first abort, which then isn't logged; only constants, and variables under `CONFIG_BTRFS_DEBUG`, are checked.

## fsync and the log tree

If a diff touches any of the following, read "Btrfs fsync and the log tree.md" and construct a crash after each step:

- The fields that let fsync skip work: `logged_trans`, `last_sub_trans`, `last_log_commit`, `last_unlink_trans`, `last_dir_index_offset`. Ask who sets them, in which order, and what an inode has after eviction and reload: 1dc49a72e437, cdf31e7ac250, ef07b74e1be5.
- What link, unlink, rename and rmdir record, and whether they do so before a concurrent fsync can log the directory: 3ca864de852b, c466e33e729a, bf5bcf9a6fa0.
- A way for a write to fail or to be cut short, for which a fast fsync must wait: e8e6ad5eda8c, 79541ad4ad86.
- A shortcut that skips logging a dentry, an inode or a parent. Think of new directories and conflicting inodes: 5630f7557de6, 9573a365ff9f.
- An item that the logging side can write and replay must cope with: 24e066ded45b, 0a32e4f0025a.

## Range ends

Off-by-one errors arise where one convention meets another: deaf895212da passed an inclusive end as a length. Wherever the diff passes an end or a difference of two offsets, look up what the callee expects.

| Convention | Where |
|---|---|
| Inclusive end | `extent_state::end` and every function of the extent-io tree, so also ranges in `pinned_extents`, `dirty_pages`, `excluded_extents` and `alloc_state`; `ulist_node::aux` in an `extent_changeset`; `btrfs_set_extent_delalloc()`; `extent_clear_unlock_delalloc()`; `btrfs_run_delalloc_range()`, `cow_file_range()` and `run_delalloc_nocow()`; `find_lock_delalloc_range()`; `btrfs_find_delalloc_in_range()`; `btrfs_drop_extent_map_range()`; `btrfs_replace_file_extents()`; `btrfs_truncate_block()`; `btrfs_assert_inode_range_clean()`; `btrfs_lock_and_flush_ordered_range()`; `btrfs_fdatawrite_range()` and the kernel's `filemap_*_range()`; `btrfs_lookup_csums_list()`; the `end` of a `btrfs_dir_log_item` |
| Exclusive end | `btrfs_drop_extents_args::end` and `::drop_end`; `btrfs_extent_map_end()`; `btrfs_file_extent_end()`; `btrfs_block_group_end()`; `btrfs_mark_extent_written()`; `btrfs_add_new_free_space()`; `btrfs_trim_block_group()`; `btrfs_scrub_dev()`; `i_size` |
| Start and length | Parameters called `len`, `bytes` or `num_bytes`: all `btrfs_folio_*()` helpers (32-bit length); the ordered extent functions, except `btrfs_lock_and_flush_ordered_range()` and `btrfs_try_lock_ordered_range()`; `btrfs_cleanup_ordered_extents()`; `btrfs_inode_set_file_extent_range()`; `btrfs_lookup_extent_mapping()`; `btrfs_unpin_extent_cache()`; the data functions of qgroup.c and delalloc-space.c |

`btrfs_replace_file_extents()` takes an inclusive end and passes `end + 1` to `btrfs_drop_extents()`, whose end is exclusive.

## Units, widths and folios

- Say for each number whether it counts bytes, blocks (`sectorsize`), tree blocks (`nodesize`), pages, folio bytes, 64K stripes or bits. Mixed up: dc61d97b0ba0 (buffer index shifted by the wrong size), 6a1ab50135ce (chunk stripe size taken for `BTRFS_STRIPE_LEN`), d1d74665ab9a (`sizeof` used as a number of bits).
- One folio can hold many blocks: always when blocks are smaller than pages, and with large data folios also with 4K pages (7.3: by default, since 9bce95edb1b4; 6.18: with `CONFIG_BTRFS_EXPERIMENTAL`).
- Folio-wide operations are wrong while other blocks of the folio are in another state. The folio dirty flag, the per-block dirty bitmap, the page cache tags and the write protection of mappings must agree: 9b73625a4f24, 3b112e854286, 5376c9db4536.
- Clamp every range to the folio at both ends: 254e15591ee4 (verity checked data outside the range).
- A `u32` length that is negated, shifted left or multiplied before it is widened gives a wrong 64-bit result: 8b5a09ceb61b (`-eb->len` added to an `s64`), 0279bed34c22 (`pgoff_t` shift on 32-bit machines).

## Feature combinations

For each changed function, ask what it does in each setup.

| Setup | What differs | Examples |
|---|---|---|
| `rescue=` mounts | Extent and checksum roots can be NULL; `btrfs_extent_root()` and `btrfs_csum_root()` return NULL | 51a0e8399858, 547e83666155 |
| no-holes off | `disk_i_size` stops at the first gap in the inode's file extent tree, so each new extent must be marked there | 3b1a4a59a208, 080ecbd05432 |
| Inline extents | No disk address, and the fields after the header are data | 08b096c1372c, beed53bd3cb5 |
| Compressed or partly referenced extents | `disk_num_bytes`, `ram_bytes`, `num_bytes` and `offset` all differ | 8ab2fa69691b, 980fbbd041ac |
| Degraded mount, missing or read-only device | A missing device has a NULL `bdev`. A seed device has one, but isn't `BTRFS_DEV_STATE_WRITEABLE`. Writes and discards must skip both | 1b1937eb08f5, 35fec1089ebb |
| Device replace running | The target has devid 0, no device item, and no extents recorded for what was copied to it | d263246fbde6, 3c0c45a4dff7 |
| Simple quotas | No backref walk; usage follows the owner recorded in the extent | 7ee19a59a75e, de134cb54c3a |
| Subvolume stubs in snapshots | A directory with inode number 2 and no inode item | 576cbaa2dc02 |
| Data relocation inode | Offsets are block group offsets; compression and ordinary COW rules don't apply | ae4316f332e0 |
| NODATASUM | Nothing to verify or repair against. The flag can also come from the mount option, without NODATACOW | d00b85308abe, 15f7c86215e8 |
| Zoned (13% of all fixes) | Writes only at the write pointer, freed space unusable until reset, limited active zones, conventional zones mixed in | 2620bd97e034, 5e79f39fbeea |
| raid-stripe-tree (experimental) | Another tree must be updated for each data write of a mirrored or striped profile, and the log tree doesn't hold its items, so fsync needs a commit | f2f4336e8a1c |

## User interface, disk data and assertions

- Copy a user structure once, and validate and use the copy: c21b89d495ba. A count from a first pass can be too high in the second, which then returns uninitialized memory: 973e57c726c1. An ID that is turned into a name and back can name something else by then: 1960146913b3 (deleted the wrong subvolume).
- Check the 32-bit compat structure, the copied size, NUL termination, the errno for "unknown" and the meaning of each flag: 9420a407be0c, 871e7cab39fc.
- A path that changes data must honor `FMODE_NOCMTIME`: d4792e61fd74.
- Lengths and counts from disk need a bound before their first use, also when a checksum covers the block: 3cf004c763bc, b0d27d43791b (LZO segment). For a new tree-checker rule, ask which old kernels and which running operations write items that break it.
- An `ASSERT()` must hold after an abort, for concurrent callers, for every device geometry and for disk data. Reachable ones: 0d85f5c2dd91, 5b8d29647541. Its message arguments are evaluated even if the condition holds, so they must not dereference what it checks (f0c1f14cc103).
- 6.18: with assertions off, the condition is still evaluated. 7.3: it is only compiled, so a side effect in it disappears.

## What looks like a bug but isn't

- **Ignored result of `btrfs_set_extent_bit()` or `btrfs_clear_extent_bit()`.** They retry failed allocations themselves and don't fail. `btrfs_try_lock_extent()` can return false, and `btrfs_convert_extent_bit()` -ENOMEM.
- **`btrfs_end_transaction()` after `btrfs_abort_transaction()`.** This is required.
- **An error without an abort in a function that only the commit calls**, after it has changed something. After `btrfs_start_dirty_block_groups()`, `btrfs_commit_transaction()` aborts for it (599fdbf3e309). An error up to there only ends the handle, so the callee must abort.
- **`btrfs_qgroup_free_data()` twice for one range.** It frees only what still carries `EXTENT_QGROUP_RESERVED`. A second release of `bytes_may_use` for that range is a real bug (71d71bd5f9d0).
- **Lockless reads with `READ_ONCE()` or `data_race()`** whose result only steers a heuristic or is checked again under the lock. The comparison must also tolerate a torn value: in 986bf6ed44df a test for equality with the running transaction is safe where "greater than zero" isn't.
- **`btrfs_mark_bg_unused()` after `bg->lock` was dropped.** Deletion checks again whether the group is used.
- **No abort when a leaf search fails before the first modification**, and `-ENOENT` ignored while deleting something optional, such as one direction of a qgroup relation.

Before you report, name a caller, a setup and an order of events that reach the state. If a comment is your only evidence, read the code it describes.

## Is it already fixed?

1. `git fetch` Linus's tree and the `for-next` branch of https://github.com/btrfs/linux (`btrfs-devel` below). Search both for follow-ups to the commit that brought the bug: `git log --oneline --grep=FIRST_12_DIGITS linus/master btrfs-devel/for-next -- fs/btrfs`. This finds `Fixes:` lines, reverts and mentions.
2. Read the later history of the function, whatever the messages say: `git log -L:FUNCTION:fs/btrfs/FILE.c v7.3..linus/master`. Many fixes have no `Fixes:` tag, among them 940983a30003 (roots left on a freed transaction's `switch_commits` list) and c0c1d820ec64 (file lost after link, unlink and fsync).
3. For-next commits usually have another hash in Linus's tree, so compare by subject. A stable backport names its origin in a line `commit SHA upstream.` or `[ Upstream commit SHA ]`.
4. Check the code as well as the log: a stable backport may hold only part of the fix. `git log -S'CODE'` shows when a line came or went.
5. Look for a fix of the fix, with step 1 on the fix's own hash. Chains are common: b48c980b6a7e, 532085d00eb5, d70033b25409; or 19eff93dc738, b8883b61f2fc, 9caa079fe66b.
6. Search the linux-btrfs list on lore.kernel.org for the function name: a fix may be posted and not merged.
