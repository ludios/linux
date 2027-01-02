What changed in fs/btrfs between 6.18.y and 7.3.y, how each area was checked in December 2026, which bugs that found, and which of them are still open. Read it before moving a branch or a machine from 6.18 to 7.3, and before you take a btrfs fix, so that you don't check the same thing twice.

State: 6.18.71 and 7.3.10 (7.3.11 has no btrfs change), Linus's tree of 2026-12-24, btrfs `for-next` of 2026-12-25. "Both" means both releases. "Tested" means that a script failed in a VM without the fix, or showed the bug if there is no fix; "argued" means that the code was read to the end but nothing was run.

## Size and how to list it

`git log --no-merges v6.18..v7.3 -- fs/btrfs` has 855 commits, and `v6.18.71..v7.3.10` still differs in 103 files (+14,200 −7,100 lines), since 6.18.y gets only fixes. The biggest rewrites are in relocation.c, inode.c, ioctl.c, extent_io.c, raid56.c, block-group.c, volumes.c, disk-io.c, extent-tree.c, tree-log.c, space-info.c and subpage.c.

| Area | What is new in 7.3 | Checked by |
|---|---|---|
| Page cache, writeback | Large data folios for everyone (9bce95edb1b4; 256K with 4K blocks), COW fixup by a bitmap (0680cbbf39ca), no Ordered and Checked folio bits | reading, mmap/GUP/direct I/O/truncate races, xfstests |
| Write path | Direct writes to files with checksums are bounced and no longer buffered (e9b7b9d9e78e), inline extents are made before the NOCOW check (3eaf5f082c4c), encoded I/O through io_uring | reading, partial and nowait direct writes, failed allocations |
| Bios, compression | `end_io` always in task context (4591c3ef751d, in 6.18.y, too), compression works on bios and folios, checksums from the crypto library | reading, random files with all compressors, replace under load |
| Fsync log | Mostly refactoring: `walk_control`, fewer searches, full commit in more cases | a crash fuzzer (`btrfs-tests/run-crashfuzz`) that compares names and contents after replay with what fsync promised |
| Reflink, defrag, fiemap | Invalidate in place of truncate (882680774933), fiemap restarts | reading, races with readers and mmap |
| Space, block groups | Per-profile estimate of the space that can be allocated (52fead5eb8a7, 2672a26a7551), new ticket and flush code, reclaim split, trim rework | stress on nearly full filesystems, on equal and uneven devices, with verification |
| Transactions, mount | `->shutdown`, `->remove_bdev` and the shutdown ioctl (803e115657dd, 304076527c38), writeback of COWed blocks held back (f9a48549a15a), backup roots only for read-only mounts | failing super blocks, rescue mounts, freeze, unplug |
| Volumes, replace, scrub | Orderly loss of a device, scrub and replace stop for a freeze (c7b478504b2e), RAID5/6 with one data stripe handled as RAID1/RAID1C3 (49ba3a3c0d67), raid56.c by physical address | fuzzer with an offline check of every P and Q, replace with failing and unplugged disks |
| Trees, checker | More checks for corrupt items, preallocated extent buffers | images of old mkfs versions going 6.18 → 7.3 → 6.18 |
| Send, qgroups, ioctls | GET_CSUMS, compat and cleanup work | random snapshot trees sent and compared, one failed allocation at a time |
| Relocation | Remap tree (experimental) | reading, crash during balance; the remap tree wasn't run |
| Zoned | Many fixes; device with few active zones | null_blk |

## What behaves differently in 7.3

- `usebackuproot` is refused on a read-write mount. Use `ro,rescue=usebackuproot` (ee2851074b4a).
- A mirrored filesystem that loses a disk goes degraded at once, and new data chunks can be `single` if one device is left. After replacing the disk, run `btrfs balance start -dconvert=raid1,soft -mconvert=raid1,soft MOUNTPOINT` (with your profile).
- A freeze of the filesystem or a suspend cancels a running scrub or device replace. A replace must then be started again, and begins at 0.
- The v1 space cache is gone (545e560a5b0f). Convert first with one mount with `space_cache=v2`; otherwise the first read-write mount deletes the cache and every later mount scans the extent tree.
- `check_chunk_block_group_mappings()` looks at all chunks (fc51cba3ebae), and a corrupt root of the free space tree refuses the mount that 6.18 repaired. Run `btrfs check --readonly` before the move.
- Near ENOSPC, more fsyncs turn into full commits (40f2b11c1b7c).
- One mmap write dirties a whole large folio, so sparse mmap writes cost more I/O and space (see "Open").
- `btrfs receive --force-decompress` of btrfs-progs 7.3 can't read the small zlib extents that 7.3 writes. Nothing is lost; the fix belongs in btrfs-progs.

## Bugs that were found and fixed in this fork

Not in Linus's tree as of 2026-12-25. `git log --grep=SUBJECT` gives the details; each has a test in `btrfs-tests/guest/`, except where marked. "7.3:" marks regressions, whose fixes only a branch for 7.3 has.

Fsync and transactions:

- Log replay deleted committed files or directories after swaps of names, or failed ("check all names of a ref item for conflicting inodes when logging").
- More ways to lose a file or a name that was committed or fsynced, all much older than 6.18: "don't lose a conflicting inode that moved to a new directory", "don't lose a file that was moved with link and unlink" (with "only treat an unlink as a move after a link to another directory" and "don't lose a file that is linked again after its name was removed"), "don't lose the name of a fsynced file that is replaced", "don't log a new i_size when only logging that an inode exists" (zeros at the end of the file).
- An fsync that logs a directory (its own, or that of a file in it) while another task changes the directory: log replay after a power failure deleted a file that nobody had touched, the neighbour of one that was unlinked or replaced ("don't lose an entry when logging a directory races with a delete", only in kernels since 8bb6898da627), or a replaced name was gone, with the old file and the new one ("don't lose a name when its directory is logged during a rename"), or a fsynced file was gone after it was renamed over one that was just being logged, or a deleted name came back ("wait for a task that logs an inode when a name of it is removed"; tested with delays in the kernel, no test here).
- A name that was created and removed in one transaction came back after an fsync of its directory, if the file had another name ("don't log a directory entry that has a delayed deletion").
- After a file lost several names and was fsynced, log replay could make its link count drop below 0 for a moment. Then the filesystem couldn't be remounted read-only, and a kernel with `panic_on_warn` crashed ("don't let a link count drop below 0 during log replay").
- If a read or an allocation failed while log replay counted the names of a file, the count was too low. If it was 0, replay deleted the file and the mount succeeded ("don't use a partial link count after an error in log replay"; tested with an injected error, no test here).
- If a search failed, an fsync of a directory left out new entries and returned 0 ("don't ignore an error of the search for new directory entries"; argued).
- Logs that no mount could replay, so that the whole filesystem was inaccessible after a power failure until `btrfs rescue zero-log`; all old, and all possible for an ordinary user who may create files and, for the first two, subvolumes: "fix log replay after removing a directory that had a snapshot", "fix log replay failure after removing the stub of a subvolume", "fix log replay failure after a rename from an evicted directory", "don't reuse the index of a dir entry deleted since the commit", "log an old parent directory again if the log only says it exists" (two renames of directories are enough; with "don't commit because a logged directory was evicted").
- "don't extend an item in a full leaf during log replay": a BUG at every mount until the log is zeroed, which any user can set up with xattrs.
- "don't persist an i_size past an unwritten block in fallocate" (only since c562ba61fc5e) and "don't persist an i_size past an unwritten block over old prealloc": only without no-holes.
- Data that was truncated away came back after a power failure once the file grew again ("truncate the logged extents of a file that has shrunk", which replaces "don't bring truncated data back when a logged file gets a new name" and "don't replay logged extents beyond the size of the file": in a rebase, squash the three).
- A super block write that failed was not noticed if other devices are missing or seeds, or without REQ_FUA ("fail a commit if no device has the new super block", "notice a failed primary super block write without REQ_FUA"). Then everything since the last good one is lost.
- `rescue=usebackuproot` could refuse all backup slots ("take the backup roots from the commit roots").
- A commit in the middle of a rebuild of the free space tree wrote trees whose new blocks had no extent items, and no later mount worked ("rebuild the free space tree in a single transaction").
- Use after free at mount after a crash during balance ("take an orphan reloc root off the dirty list before freeing it"; no test here, it needs dm-log-writes and KASAN).
- After one failed allocation in a commit, block group items said too little space was used, and the next mount wrote over live extents ("don't lose the dirty block groups when a path allocation fails").
- 7.3: an fsync of a reflinked file aborted the transaction when metadata was nearly full ("don't abort when splitting a checksum item of a log tree fails").
- An fsync waited for the eviction of a deleted inode, whose name its file had taken over, while the eviction committed the transaction to get metadata space and waited for the fsync: every task that writes hangs until a reboot ("fix deadlock between fsync and eviction of a deleted inode", and "never wait for the eviction of a deleted inode with a handle" for the rarer ways into it, which was tested with a widened window; in a rebase, squash the two; not in `for-next` of 2027-01-02 either). Programs that replace files by rename and fsync them are enough, if something like random writes to big files makes metadata space short.
- An fsync of a new file evicted a directory above it that was emptied and removed meanwhile, with its own handle: each time, 1 MiB of metadata space was lost until the next mount, and the unmount warned; or, with metadata space short, the eviction committed the transaction and freed the handle, which the fsync then still used ("don't evict deleted inodes while holding a transaction handle"; not in `for-next` of 2027-01-02 either).
- Every writer of a nearly full filesystem hung during a balance, until a commit happened to free space ("run delayed iputs that are added while we wait for them"; tested with a widened window, no test here).
- An inode was never released, or freed memory was used, when a data write completed late in an unmount: "flush rmw_workers at unmount before stopping the cleaner" (RAID5/6), 6.18: "flush endio_workers at unmount before stopping the cleaner". Both tested with a widened window; no test here.
- 6.18, from a backport that lacks a companion: "add the missing entry to the table of filesystem state characters" (no test here).

Devices, replace, RAID:

- A replace finished although writes to its target had failed ("don't finish a device replace whose target failed a write"; "wait for writes in flight before finishing a device replace" for those that take long to fail, no test here), or although the commit before had failed ("don't finish a device replace if the commit before failed"). The second one lost the whole filesystem if the replaced disk, the only one with the metadata, failed writes: the replace reported success, and no disk could be mounted.
- A replace that was interrupted by an unmount or a crash and resumed at the next mount left out the rest of the block group ("scrub: copy a block group again if its replace was interrupted"), or much more if another device was being scrubbed ("scrub: only let a device replace move its own cursor").
- After a cancel or an error, or a power failure at the end of a replace, only a degraded mount was possible, or none if there is only one device ("commit the state of a device replace that was cancelled or failed", "wipe the source of a device replace after the commit").
- If a commit failed during a replace on a zoned filesystem, the replace hung for ever, and so did the unmount ("scrub: let another task commit during a device replace").
- If the target of a suspended replace is known, but can't be opened, the first commit after `mount -o degraded` failed on a filesystem with one device ("don't fail commits because a replace target is missing"), and on a zoned one, the removal of a block group dereferenced NULL ("zoned: don't reset zones of a missing replace target"). `btrfs device remove` of the source of a suspended replace freed a device that was still in use, and the next mount dereferenced NULL ("don't remove the source of a suspended device replace").
- Zoned: a replace failed once the last extents of a full zone were freed, or if btrfs finished a zone early, because a full zone has no valid write pointer ("zoned: don't use the write pointer of a full zone"). 7.3: on all disks without a native zone append, like SMR hard disks, since ad3c1188b401. Both: on zones with less capacity than their size.
- A replace waited for I/O that waited for the replace ("don't let IO wait for a device replace that waits for it"). `btrfs device remove` didn't wait for I/O at all, and a slow read of the disk that failed later, or an fstrim at the same time, used the freed device ("wait for IO in flight before freeing a removed device").
- `btrfs device add` to a full filesystem could abort the transaction, because another task used the new device before its item existed ("insert the item of a new device before using the device").
- RAID5/6 wrote wrong parity after a chunk was removed and a new one got its address ("raid56: drop the cached stripes of a chunk that is removed"). A scrub finds that only after a remount.
- A failed `btrfs device add` to a seed filesystem left chunk maps that point to freed memory ("drop the chunk maps of a device that couldn't be added"), and an error after the commit undid in memory what was on disk ("don't undo a sprout that was committed"; no test here).
- The target of a replace that was unplugged took the place of the source ("don't finish a device replace whose target was removed"), and a freeze made a filesystem that had lost a disk read-only ("don't check the super blocks of missing devices at thaw time"; in 6.18 "... of lost disks ...").
- 7.3, all in what follows the loss of a device: "write dirty data back before a device that is needed goes away" (an orderly unplug of a single-disk filesystem lost everything since the last commit), "take chunk_mutex to take a removed device off the alloc_list", "don't count a removed device twice in rw_devices" (new chunks became `single`), "find a removed device by its block device" (no test here).
- "don't warn if a resumed device replace fails": no bug, only a stack trace.
- 7.3: after a crash during a replace, a read-only mount and its unmount left both disks marked as frozen, so that nothing could mount them until a reboot ("don't suspend a device replace that isn't running").
- 7.3: "update the name of a scanned device if the old one is stale" (a multi-device filesystem on renamed dm devices didn't mount).
- RAID5/6: a replace left wrong parity wherever the replaced disk had free space inside a used full stripe, so that the loss of another disk lost files ("scrub: copy holes of RAID56 data stripes to the replace target", "raid56: write the whole data stripe to the target of a replace", which in its first version overwrote good data on the target with `-r`: "raid56: don't overwrite what a replace has rebuilt on its target", "raid56: don't write to the target from the source after a replace" (tested with a widened window, no test here), squash the three in a rebase; "forget the cached RAID56 stripes when a replace finishes" with "raid56: don't take cached sectors of a replaced device", squash these two, too). In a test, 142 of 1000 files.
- RAID5/6, more in the same place: the replace lacked what was written while its target was missing ("start a device replace over if its target was missing"; all profiles), wrote behind a bitmap when a target couldn't be opened ("raid56: don't write behind error_bitmap without a replace target"), computed parity from the parity of the disk that `replace start -r` is told not to trust ("scrub: only avoid the source of a replace when P/Q are copied") or from a hole that couldn't be read ("scrub: don't compute P/Q from a hole that couldn't be read"), and left out what couldn't be repaired although the source had it ("scrub: copy what can't be repaired to a RAID56 replace target").
- RAID5/6: use after free of a cached stripe under memory pressure or many writes ("raid56: keep a reference on the rbio that a new one takes over"; tested with a widened window, no test here).
- RAID5/6: one sector that couldn't be repaired ended the scrub of a device, and made it impossible to replace ("scrub: go on after an unrepairable sector in a RAID56 full stripe"). A scrub repaired bad data without reporting it ("scrub: leave data stripe repairs to their own device's scrub"), wrote parity although it was read-only ("scrub: don't write P/Q in a read-only scrub"), and named the wrong disk in its messages ("scrub: print the right device and address for RAID56").
- RAID5/6 metadata: writes hung for ever when checksum tree blocks had to be rebuilt, for example with a missing disk ("raid56: rebuild tree blocks in a workqueue of their own").
- RAID5/6: during a replace, a write that failed on two disks was reported as a success ("raid56: don't rebuild from too few sectors during a replace"). 7.3: a scrub that was cancelled and resumed could skip a P or Q stripe ("scrub: don't skip the last P/Q stripe when resuming a scrub").
- A block group stayed frozen, so that its space was never trimmed after its removal: "scrub: unfreeze the block group if finishing its writes fails" (argued, no test here).
- All profiles: scrub reported errors that didn't exist, in free space next to a bad sector ("scrub: don't count errors in sectors without an extent"), and in data that was overwritten while scrub waited for a commit ("scrub: finish the queued stripes before pausing for a commit").
- Zoned: "use the free space left after a failed zone finish" (a write sleeps for ever although there is space), "free the dummy checksums of a split off ordered extent" (with nodatasum, good data got garbage as checksums), "don't resume a device replace" (a replace that was resumed after a mount skipped all block groups that weren't copied yet, and finished; now it stays suspended and must be cancelled and started again).

File data:

- 7.3: "restore the private data of a data folio that is dirtied without it" (oops or lost data after `process_vm_writev()` or a direct read into a shared mapping), "don't inline a block that can be overwritten in place" (an overwrite of a small NOCOW or preallocated file could fail with ENOSPC), "invalidate the page cache after a failed clone, too".
- Reads of compressed files raced with a punched hole or a zeroed range: the kernel hit a BUG or read with a wrong extent map (the upstream fix "pass the extent map to btrfs_submit_compressed_read()", which was taken for that), and old data came back ("lock the range that readahead adds for a compressed extent").
- "hold the invalidate lock while cloning extents" (deadlock with a read), "hold the invalidate lock while punching a hole's page cache" (old data came back), "fiemap: don't go back or past the range when restarting" (endless loop, which also blocks eviction).
- iomap: "return the short count when a partial direct write fails" (an append that failed half way left its first part in the file, and io_uring then appended it again).

Send, qgroups, ioctls:

- "send: check for relocation after an encoded read" (broken stream during balance), "send: don't send a short inline extent as an encoded write" (with `--compressed-data`, the receiver silently keeps old bytes), 7.3: "send: don't ignore an error when creating a new inode".
- "qgroup: skip deleted qgroups in the quick inherit, too", "check each directory's own permissions in INO_LOOKUP_USER" (names of files in private directories were shown), "don't read past the end of an inline extent in an encoded read", 7.3: "return 0 from GET_CSUMS when the range ends with a hole".
- "allow send and read-only scrub on a rescue mount".
- An unmount could wait for up to 30 seconds (the commit interval) for nothing: "don't miss the wakeup of the cleaner at unmount". Tested with a widened window; no test here.

The other btrfs commits on the branches are upstream fixes that hadn't reached the release; each says in its `[ prime: ... ]` note why it was taken. (The note of "fix NULL end_io call when submitting a repair read fails" names the wrong commit: `simple_end_io_work()` ends the I/O since "don't let IO wait for a device replace that waits for it".) Three of them are for a use after free when scrub or RAID5/6 I/O completes (3414d910c42d, 65746d791166, 47e9ac2ba2aa), which was tested with a widened window.

The following came from btrfs's `for-next` before they were in Linus's tree, so they have no `commit ... upstream.` line; look for the merged versions by subject when the branch moves:

- "scrub: do not mix up missing devices during replace" (RAID6 with two missing disks: the first replace writes wrong data to files without checksums), "raid56: do not repair data reads in rmw_workers" (reads hang), "raid56: only rebuild the vertical stripes covered by the read" (one unreadable sector made 64K of a degraded RAID5 unreadable).
- For a `fallocate()` over a fragmented file that runs out of metadata space midway: "fix double free of reserved extent when prealloc replace fails midway" (the same disk space was given to two files), "force full fsync when prealloc replace fails midway" (a later fsync logged nothing for that part), "set BTRFS_INODE_PREALLOC flag with the inserted prealloc extent" (the file had preallocated extents without the flag that says so).
- 7.3: "don't use an optimal I/O size below 64K as the writeback bio size" (slow writeback with `sync_file_range()`).

## Patches on the list that overlap with this fork's

Posted to linux-btrfs in the week before 2026-12-25, not merged then. Once upstream has one, drop ours in favour of it, after comparing what each covers. The `[ prime: ... ]` notes have the message IDs, at least one for each series.

| Upstream's | This fork's |
|---|---|
| "keep raid56 P/Q correct on the dev-replace target" (5 patches, v3) | "raid56: write the whole data stripe to the target of a replace" (upstream's overwrites good data on the target with `-r`, a "known limit" in its cover letter: keep ours, or its follow-up), "raid56: don't take cached sectors of a replaced device" (upstream's empties the cache at the switch, which can hit a BUG_ON() and misses writes in flight), "scrub: copy holes of RAID56 data stripes to the replace target", "wait for writes in flight before finishing a device replace", "scrub: unfreeze the block group if finishing its writes fails" |
| "scrub: do not rebuild healthy data stripes for replace -r" | "scrub: only avoid the source of a replace when P/Q are copied" |
| "scrub: do not write P/Q in a read-only scrub" | "scrub: don't write P/Q in a read-only scrub" |
| "dev-replace: only advance the cursor after a complete chunk", "scrub: only update the replace cursor for a replace" | "scrub: copy a block group again if its replace was interrupted", "scrub: only let a device replace move its own cursor" |
| "dev-replace: commit the canceled state before wiping the target device", "mark the fs error if btrfs_dev_replace_finishing() failed" | "commit the state of a device replace that was cancelled or failed", "don't finish a device replace if the commit before failed" |
| Delayed iputs against a hang near ENOSPC (v5) | "run delayed iputs that are added while we wait for them" |

## Open

Not fixed here, because the harm is small, the fix isn't small, or it couldn't be proven. All are in upstream, too, unless marked.

Ordinary filesystems:

- 7.3: mmap writes to a `fallocate()`d file can get SIGBUS on a full filesystem, because the first write uses up the preallocation of the whole folio. Don't "fix" it by dirtying only the page that faulted: "Btrfs file data and the page cache.md" says why. Tested.
- 7.3: a direct read into a mapped file loses data when the file is truncated inside the same large folio. Generic mm code. Tested.
- Balance that fails with a transaction abort or a shutdown frees `rc->data_inode` while another task's COW can still use it. 7.3 has the fix for the control structure (ae2eb64bfd97), 6.18 neither. Tested on 7.3.
- BTRFS_IOC_WAIT_SYNC returns 0 for a transaction that was thrown away after an error. Tested.
- An fsync of a file after a direct read into its mapping returns 0 before that data is written. Old. Tested.
- 6.18: after a direct append to DUP, RAID1 or RAID5/6 data, the pages stay cached and their write errors aren't reported by the write (4d49275175fd). Tested.
- `btrfs_unlink_inode()` can fail halfway without an abort; `nocow_one_range()`, `submit_one_async_extent()` and `btrfs_swap_activate()` leak reservations or a count. Only after a failed allocation.
- Full quotas can show wrong numbers after snapshots, deletion and balance, without being marked inconsistent. Both; seen in stress, not examined.
- 7.3: GET_CSUMS looks checksums up after it dropped the locks, so they can belong to a reused address. Tested.
- 7.3 with CONFIG_BTRFS_DEBUG: an unmount can warn "unable to release extent buffer" with the writeback flag (0x10) set, seen a few times in hundreds of thousands of unmounts. Harmless: `end_bbio_meta_write()` clears the mark that the commit waits for just before the flag, and the last `iput()` of the btree inode releases the buffer.
- `btrfs_next_old_leaf()` leaks an extent buffer when a nowait lock fails (buffered nowait write over a quota limit). Tested with a widened window.
- `balance_level()` releases a block twice after a failed allocation in a transaction that aborts. Argued.
- Converting the metadata profile (`btrfs balance -mconvert=...`) when the devices have room for one metadata chunk and nothing else aborts the transaction, again at each mount, because no system chunk of the new profile fits any more. The way out: mount with `skip_balance`, then `btrfs balance cancel`. Tested.
- Deleting files on a full filesystem whose metadata is shared with a snapshot can abort the transaction (seen with 4K nodes, not with the default 16K). Tested.
- An empty block group stays allocated if the cleaner looks at it while a slow commit still has its space pinned: `btrfs_delete_unused_bgs()` takes it off the list, and nothing puts it back until it is used and emptied again, or the next mount. So a full disk can lack room for a new chunk, for example for a replace (ENOSPC). The trace event `btrfs_skip_unused_block_group` shows it. A likely fix: put it on `retry_list` if only `pinned` is in the way. Tested without async discard, on 6.18 and 7.3 (writes delayed by 700 ms, `commit=1`: up to 6 GiB in 5 of 8 rounds).
- `btrfs device remove` holds a transaction handle while it waits for a scrub of that device, which may wait for a commit: deadlock with a tiny window. Argued.
- `btrfs device remove` wipes the device before the commit that removes it, so after a crash in between, the filesystem needs `-o degraded` once. Argued.
- A filesystem with one device whose replace was interrupted by a reboot doesn't mount ("tgtdev (devid 0) is missing"): a scan skips a device that looks like the only one of its filesystem (bc27d6f0aa0e), so the target isn't known. The way out: mount with `-o degraded`, `btrfs replace cancel`, start again. Tested. Registering the target would let a stale one block a mount, so it isn't an easy fix.
- After a cancelled replace was committed, a crash before the target is wiped leaves a target that makes the mount fail with EUCLEAN until `btrfs device scan --forget`. Argued.
- `btrfs replace cancel`, or an error at the end of a replace, takes the target away before the commit that saves CANCELED. After a power failure in between, the replace goes on, and the target lacks what an fsync or a NOCOW write wrote meanwhile. The same happens if the target failed such a write just before the power failure, as the number of its errors is saved by the next commit only, and if a kernel without "start a device replace over if its target was missing" mounted the filesystem without the target. Argued.
- Suspended replaces, all by reading. A filesystem whose replace source was removed by a kernel without this fork's fix has `srcdev == NULL`: writes, `btrfs replace status` and `btrfs replace cancel` dereference it. `btrfs filesystem resize` can grow the source beyond the size of the target, and the filesystem doesn't mount after the replace. `btrfs_num_devices()` subtracts a target that isn't there, so `btrfs device remove` refuses one device too early. After a replace whose target couldn't be opened was cancelled, that disk still looks like a target: wipe it before it is plugged in again, or the filesystem doesn't mount.
- A write that starts just before a replace ends, and fails only on the target, isn't noticed by the replace. It is in `btrfs device stats`, but not for RAID5/6. Argued.
- A mount of a filesystem with one device by the path of a replaced source that wasn't wiped (a crash at the very end of a replace) shows the old state, if the new disk isn't known. Argued.
- A sprout whose system chunks couldn't be moved off the seed can't be mounted, as the super block doesn't list the new system chunks, and the "btrfs balance" that the message advises can't run on a filesystem that is read-only. Tested.
- An fsync of a directory leaves out new files in a new subdirectory if a file there was fsynced before in the same transaction (POSIX doesn't promise them). Tested.
- `dev_replace->replace_task` isn't cleared if a replace fails, so a later task with the same address could skip a lock. One line, but no way to hit it was found.
- 7.3: a freeze or suspend cancels a replace, which must be started again from 0 (c7b478504b2e, on purpose).
- RAID5/6 metadata: a write next to a silently corrupt tree block makes the damage permanent, because an RMW verifies only data. Seen by the fuzzer. The same holds for a hole of a data stripe that is rebuilt while another sector of its column without a checksum is corrupt.
- RAID5/6: a write fails with EIO because of a column that it doesn't change, or (RAID6) if a data sector and P of a column are corrupt, although Q could rebuild it. Argued.
- A truncate to a size inside a block doesn't zero the rest of the block on disk. When the file grows again, the new size can be committed before the zeroed block is written, and after a power failure in between the file shows its own old data there. XFS writes the block first, ext4 orders it before the commit. An fsync of the file is enough. Tested (`OLD_TAIL` in the crash fuzzer).
- Log replay, argued: `replay_one_dir_item()` returns 1 after it added a directory (since 339d035424849), which ends the walk of the log, but the logging code doesn't write a log that gets there. `wc->log_leaf` points to a freed leaf during `fixup_inode_link_counts()`, which matters only for the dump after another error. `__btrfs_unlink_inode()` sets the ctime of a file to the time of the mount when replay removes an old name of it.
- Fsync log, tested, no data is lost: an unlinked name comes back if its directory was fsynced earlier in the transaction, and the file, which has another name, after the unlink; `mv a b/c; fsync b` can leave both names; a deleted file can come back, as any version of it that was committed, even an empty one (`crashfuzz.py`: OLD_FILE_BACK, STALE_NAME_F); and after `echo old > d/a; fsync d/a d; echo new > d/t; mv d/t d/a; fsync other`, `d/a` is empty (the rename logs the name of a file whose data was never fsynced).
- Fsync log, tested: a name can be missing after a power failure. In (1) to (4), its file still exists under another name or was never fsynced; in (5), a file is lost. These were fixed here for a day, but the fixes turned the fsyncs of common programs into transaction commits ("What a commit costs" in "Btrfs fsync and the log tree.md"), so they were taken back. `git log --grep='^Revert "btrfs: ' -- fs/btrfs` has the measurements, and the fixes, for whoever finds a cheaper way; when the branch is rebased, drop each fix together with its revert. (1) An exchange of two paths, one of which was created or renamed just before and not fsynced, and then an fsync. A commit only in that case may be enough (not tried). (2) A rename with RENAME_WHITEOUT, then an fsync: the whiteout. (3) A rename over a file that has another name in the same directory, then an fsync of that file. (4) A rename over a file in another directory, in the microseconds in which another task logs that directory. (5) `ln t/a n/a; mv c t/a; rm t/a; fsync t` loses the old file, even if it was committed long ago; also with the old file already in the log, and removed later under all the names that the log has, while its new name is in a new directory (this needs no rename, so the random tester calls it `LOST_INODE`).
- Fsync log, tested, in upstream, too: a whole committed directory tree can be lost if a directory is moved out of its parent, and then the parent into that directory: `mkdir -p c/a/a; touch b; sync; touch z; fsync .; mv c/a a; mv c a/a/c; setfattr -n user.p b; fsync b`. The log has only the second move, as the first one was of a directory that isn't in the log, so after replay the two contain each other and nothing leads to them. `log_new_ancestors()` looks only at ancestors that are new, not at those that were moved in the transaction. Very rare (one in 270,000 rounds of the random tester, which calls it `LOST_INODE`).
- 7.3: the compression property of a few percent of the files isn't used after their inodes were evicted (c0e59d6a4a35 in `for-next`).
- RAID5/6 with `space_cache=v1` and a missing disk: writes can still hang as before "raid56: rebuild tree blocks in a workqueue of their own", because the free space cache is data. Argued.
- RAID5/6: after `btrfs replace start -r`, or a replace that a mount has resumed, P and Q can be wrong in the columns that were written during the replace, so that their data is lost if another disk fails before the next scrub. Run a scrub after each such replace. Tested; "Btrfs devices, RAID, scrub and bios.md" says why this is the lesser evil.
- RAID5/6 and `btrfs replace start -r`, as in upstream: a small write to a full stripe that isn't copied yet still reads the source, and computes P and Q from it. If the source has wrong data there without a checksum, the replace can't rebuild the right one anymore. Treating the source as failed in the RMW would avoid that and the wrong P and Q above, but needs care where P or Q are the wrong ones, or another disk has errors, too, and after a cancel (not tried). Argued.
- RAID5/6: in a block group that was allocated behind the cursor of a replace, a write that failed on the source, but not on the target, can be undone on the target by a later small write next to it, if the data has no checksum. Argued.
- A RAID5/6 replace copies all allocated block groups, not only used space, so if much of it is empty, run a balance first, but only while all disks are good: a failing or missing disk must be replaced first.

Corrupt filesystems: 6.18 searches for ever if a cached block has the wrong generation (f04c6475c2db and 908ab5634751 fix it); a damaged leaf of the free space tree refuses the mount in 7.3. `btrfs check --repair` repairs that. `btrfs rescue clear-space-cache v2` doesn't: on a filesystem with a block group tree (mkfs's default), it succeeds, but then neither kernel mounts the filesystem. Tested.

Zoned: a device without a reported limit and with 32 zones or fewer hangs at the first data write (21a3533b99b8); `btrfs_reset_unused_block_groups()` can corrupt the `unused_bgs` list, resets a zone of a missing device through a NULL bdev, and doesn't reset the zone on the target of a running replace, whose later writes there then fail (all by reading); fsync can deadlock with a commit in `check_bg_is_active()`; sub-groups stay full (`btrfs_clear_space_info_full()`); a replace leaves each DUP block group read-only until the next mount (`scrub_enumerate_chunks()` counts it twice and releases it once); a filesystem whose metadata zones are all used up aborts a commit with ENOSPC; at the limit of active zones, a commit after a mount aborts with "error while writing out transaction: -EAGAIN" when the first new system or metadata block group needs a zone (7.3: seen in about one of eight replaces on a device with 96 zones, 16 of them conventional, whose limit is then assumed to be 24; "Btrfs devices, RAID, scrub and bios.md" says why; 62217e5ea876, in Linus's tree since 7.5's merge window, is for the same abort, but another cause; without 4f07b5c0da3e, the same moment is a deadlock of the commit with itself). 6.18 lacks ecc05eda9a34, 3cbcc099b4d4, 7636e0b45c1d and 258e46a6385c.

Remap tree (experimental): don't use it. By argument, a crash after a balance can lose a block group (it is discarded before the commit), a bio across the end of a remap item reads the wrong place, writes during a copy can be lost, and `swapon` uses the old address. The tables in relocation.c's functions `btrfs_translate_remap()`, `do_remap_reloc_trans()` and `move_existing_remap()` are the places to look at.

## Upstream fixes that were looked at and left out

They apply, but wait for the stable release or the next move of the branch:

- Only after a transaction abort or a failed allocation: 940983a30003, cb5d7ae2566a, 5eba960ca42f, a70c1c261701, 58e844c3ba38, 1cf81f219691, 136148b3e4bf (zstd:15). Also if a tree block can't be read while a file is written back, but then only with a warning and a leak (a36ef88035bc, 826057317981) or a tiny window (7458d4a43d21).
- Races with a tiny window, in ioctls that need CAP_SYS_ADMIN (e6dc2b2e2255, 8b797abaaf0f, aa62a1c9bab9) or against a change of the devices (178b4827fb82), and RAID5/6 after a failed allocation or more write errors than it tolerates (9fb5f7cbf87c, a1d37b3f3725).
- Only slower: b291ad4458df (commits wait for a trim of unallocated space, 6.18), 540d40cd02e9 (fragmented direct writes, 7.3), e0c9d01770ef, b5af0db0ede2, 607212bb297c, 975e63c7a807.
- Device add and replace: 12aeb0dc6405, 20c14ad8a9a0 (leaks or a later abort if an early step fails); 6.18: 40fe154ba049 (zoned), 923546d3c3e3 and 15a12af71c3e (a new disk can show the error counts of a removed one after a remount; reset them with `btrfs device stats -z`).
- Too big for the harm: d70033b25409 (needs `flushoncommit`), ae2eb64bfd97.
- In `for-next` only, rare or cosmetic: 5b92acbf1994 (no case was found that needs it), 5933424074d0 (a balance with `limit=N` does nothing if fewer than N chunks match), fbedd949320b (use after free of `trim_state` in a tiny window), 6e5ccdbc194f (`noacl` is lost at a remount), 25ded2c60db9, ff77e967044e, e4339512b538.
- Zoned only, and not needed without such a device: 4b085509c59e (two extents can get the same address; take it first if you use one), 8c307ad57393 and 987cbb451af1 (a failed zone finish on one device of a RAID1 loses a write or makes the filesystem read-only), 8ef083375aff (7.3: freeze and reclaim wait for each other), eaff195fc919, 45677fbe80a6, a8d39a1c1a49, e9dadc769924; 6.18: ab602da96a91, 17da926ca875.
- Never take 108cc8733989 into 6.18: it brings the stale device names of 7.3 (see the list of fixes) and needs b797b52e88a6.
- Never take fc51cba3ebae into 6.18: a damaged filesystem that mounts today would stop mounting.

## Suspicions that were refuted

Before you report one of these again, find a new argument.

- A wakeup of the transaction kthread that is missed at unmount: `kthread_stop()` also sets TIF_NOTIFY_SIGNAL, so `schedule()` returns at once. Only `kthread_park()` (the cleaner) lacks that.
- A failed allocation in `btrfs_set_target_alloc_state()` at the end of a replace: `btrfs_set_extent_bit()` tries until it succeeds.
- `btrfs check` reports "bad tree block ..., have=0" after a clean unmount in a VM: it read from /dev/nullb0, see "Testing btrfs changes.md".
- raid56.c's conversion to physical addresses, compared function by function and fuzzed: no wrong index.
- Space tickets, `btrfs_try_granting_tickets()`, stealing and emergency flushing: sums and wake-ups agree.
- Writeback inhibition, preallocated extent buffers, on-stack backref iterators, `BTRFS_PATH_AUTO_FREE`, the bitfields in `btrfs_block_group`: references and locks balance.
- Direct write bouncing: no deadlock on page faults, no wrong checksum.
- 1fce8eec9f89 (snapshots without an extra COW of the root) and 8f3fc2d8973a (fsync decides from the transaction's state): right.
- Incremental send misses no holes (4692a1d5e312); io_uring encoded reads lose nothing on errors.
- No filesystem written by mkfs.btrfs 5.7 to 6.6 that 6.18 mounts is refused by 7.3.
- The 6.18.y and 7.3.y backports have the same changed lines as upstream. The wrong ones miss a companion patch: 0981c6b984a1, f957ddc4d8eb, 5ec1d82f00b1, 9a0e294219ea, b896e742df32.

## Not covered

Block size other than page size (but for reading), big-endian machines, fs-verity, extent tree v2, the raid stripe tree and the remap tree at run time, real disks, and memory pressure beyond single failed allocations.
