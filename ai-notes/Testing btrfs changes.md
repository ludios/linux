How to show that a btrfs change is right, or that a suspicion is wrong: the VM rig in `ai-notes/btrfs-tests/`, tricks for making rare states happen, and what xfstests does in this rig. Read "Reviewing btrfs changes.md" first for what to look for.

## The rig

Everything needs only nix, `/dev/kvm` and a checkout. nixpkgs comes from `<nixpkgs>`; set `NIX_PATH=nixpkgs=PATH` for another one.

	cd ai-notes/btrfs-tests
	./build-kernel TREE /tmp/k-light light       # btrfs assertions only: for functional tests and xfstests
	./build-kernel TREE /tmp/k-debug             # KASAN, lockdep, kmemleak: for races, UAF, lock order
	./run-vm /tmp/k-light guest/fsync-names.sh   # one script in a VM with 8 empty 10 GB disks; prints the log directory
	./run-tests /tmp/k-light /tmp/logs           # every test in guest/, 4 VMs at a time
	TIMEOUT=7200 ./run-xfstests /tmp/k-light /tmp/x 3 btrfs/001 btrfs/002 ...
	./run-crashfuzz /tmp/k-light /tmp/f 600 3 SEED   # random ops, fsync, power failure: 3 workers for 600 s
	./run-powerfail /tmp/k-light /tmp/p 900 SEED     # the same with many threads at a time, for 900 s

- `guest/*.sh` has a test for almost every btrfs fix of this fork that isn't from upstream ("Btrfs changes from 6.18 to 7.3.md" marks the exceptions), and for some that are. The first lines of each name the commit. Without its fix, each fails, except where they say otherwise. Run them all after moving a branch to a newer release. "(7.3)" in the first line: only 7.3 had the bug, so that the test passes on 6.18 without a fix.
- A guest script runs as root under bash with the tools of `default.nix` in PATH, including gcc and python3. Its exit status is the result. Put more files into the log directory to have them at `/out`.
- Use a tree of your own for a build (`git worktree` or `git clone --shared`): the work tree of this checkout belongs to everybody. An incremental build after a change to one `.c` file takes about a minute with the light configuration.
- Run `guest/fsync-commits.sh` after any change to the log tree or to link, unlink, rename or eviction, too. It counts how often 54 patterns of common programs commit the transaction instead of syncing the log, which slows down everything that fsyncs, and fails if there are more commits than in upstream, but for the few cases that it explains. "What a commit costs" in "Btrfs fsync and the log tree.md" says why that matters.
- Run `run-crashfuzz` after any change to the log tree or to link, unlink, rename, truncate or eviction. It does random operations, copies the disk after an fsync, mounts the copy as after a power failure, compares it with a model of what must have survived, and runs `btrfs check`: about 1,500 power failures a minute with 3 workers on a light kernel. It shortens what fails to a few operations and saves that as `case-*.json` for `run-crashfuzz ... replay`. It exits with 1 for anything but the known open bugs (`KNOWN` in `crashfuzz.py`). Losses after an exchange, a whiteout, or a rename over a file with other names count as open bugs (`AFTER_*`), so when you work on one of these, look at them. A run of 10 minutes doesn't find what is rare: one bug here took 14,000 rounds. It runs one operation at a time, so it doesn't look for races: for those see `run-powerfail` and `guest/fsync-rename-race.sh`.
- `run-powerfail` is for races: about 40 threads create, rename, unlink and fsync in the same few directories, and 60 moments of the log of dm-log-writes are checked per round, about 100 a minute, most of them right after an fsync that met a deleted inode, or overlapped another one. Run it after a change to what an fsync waits for, or to the locks or the order of steps in fsync, link, unlink, rename or eviction. To see what it can find, it ran on kernels that were broken on purpose. It noticed a live inode that is treated as deleted (only with a sleep in `btrfs_evict_inode()`), missing conflicting inodes, parents, extents or checksums, and a log that isn't synced now and then, but not a missing commit when a parent directory of the fsynced file is being evicted. No test here sees that.
- `run-tests` prints "skip" for a test that can't see its bug on this kernel (`seed-add-fails` and `raid56-replace-lost-target` need KASAN) or that a known bug stopped (`zoned-active-limit`), and fails a test during which the kernel complained, unless the script says "# May warn: ...". A line "# MEM=6G" in a script sets the VM's memory.
- To limit the time of a VM, set `TIMEOUT` (seconds). `timeout 60 ./run-vm ...` ends only the script and leaves QEMU running.
- A debug kernel is 5 to 10 times slower, and slower still on a busy machine, so that tests with timing in them can fail there for no reason. Prove function on the light kernel, and use the debug one for what only it can see.
- Compare with the unfixed kernel, always: a test that never failed proves nothing.

## Making the rare state happen

- **Power failure.** `dd` the device to a second one with O_DIRECT right after the fsync, unmount, `btrfs device scan --forget`, mount the copy (`guest/fsync-names.sh`). Mount with `commit=300`, so that no periodic commit comes between (a sync, or an fsync that falls back to a commit, still does one). For each state in between, not only the last: dm-log-writes and `replay-log` (in xfstests' `src/log-writes`, with `--check fua --fsck`).
- **Slow disk.** dm-delay takes separate delays for reads and writes, and a table can use it for a part of the disk only. Delayed reads stretch a mount, a relocation or a replace to any length. Delay only writes to keep a direct write in flight. A flush is delayed as a write is, unless the table has a third device triple for it, so a delay on flushes can hide a missing wait.
- **Failing disk.** dm-error in a part of the table. It fails a bio inside `submit_bio()`; dm-delay on top of dm-error fails it later, as a disk does, and some code only handles one of these. The primary super block is at sectors 128 to 135.
- **Changing a table under a mounted filesystem:** `dmsetup suspend --nolockfs`, `dmsetup load`, `dmsetup resume`. Without `--nolockfs`, suspend freezes the filesystem first, so a commit runs, and in 7.3 it fails with EBUSY for the devices of a running replace.
- **ENOMEM.** `failslab` for one cache with `cache-filter`, `probability=100` and `times=1`; `fail_function` for functions marked ALLOW_ERROR_INJECTION. **ENOSPC:** `mkfs.btrfs -b 400M`, then fill the disk with writes of 1M, 64K and 4K. A tiny filesystem uses mixed block groups only if told to (`-M`).
- **Eviction** of one inode: close it, then `echo 2 > /proc/sys/vm/drop_caches`; it stays if anything still holds a reference, such as a delayed iput.
- **A race of a few instructions:** a temporary patch with `msleep()` or a boot parameter in a throwaway build. Never put it into the tree that has the fix. For a failure in a later transaction, which no fault injection hits reliably, the same way: a boot parameter that lets `btrfs_replace_file_extents()` return -ENOSPC for its second transaction showed the double free of a preallocated extent.
- After a test, look at more than the test's own result: `btrfs check`, `btrfs device stats`, `btrfs scrub`, `dmesg`, and a second mount. A fsck that ends with status 0 can still have printed errors about the log tree or the free space tree.

`btrfs check` of a crashed copy sees the state before log replay. Check once more after a mount. In the middle of a balance, only the second check counts: the first one can report wrong references (in about 1 of 15 power failures, without this fork's fixes, too), and the mount finishes the relocation.

## Traps

- btrfs-progs scans all block devices, and reads from null_blk succeed without filling the buffer, so an old super block that is left in the buffer makes /dev/nullb0 a member of the filesystem. `btrfs check` then reports "bad tree block ..., have=0" for a good filesystem, about once in 30 times. `run-vm` boots with `null_blk.nr_devices=0` for that.
- There is no udev in the VM. `DM_DISABLE_UDEV=1` (which `run-vm` sets) makes dmsetup create its nodes itself; else it hangs.
- `btrfs check` 7.3 prints "Missing file extent item for inode ..." or "Missing extent item in extent tree for ..." and exits with 0 if a part of a prealloc extent that isn't at its start was written and cloned. If a hole item comes before the clone, it fails with "odd csum item" instead. These are mistakes in `check_prealloc_data_ref()` and `check_prealloc_extent_written()` (it looks for an extent that starts in the middle of the real one), not in the filesystem.
- btrfs remembers scanned devices. After copying or renaming a device, unmount it and use `btrfs device scan --forget`, else the copy with the same fsid mounts as the original, or a stale member device is used.
- mkfs from current btrfs-progs turns on no-holes, free-space-tree and block-group-tree. Bugs of the older formats need `-O ^no-holes`, `-O ^block-group-tree` and so on, and `-n 4k` gives deeper trees.
- O_DIRECT writes in 6.18 are buffered writes unless the file is NODATASUM and the data profile is single or raid0.
- Leave `oops=panic` on, so that a crash ends the VM at once and not at the timeout; the oops is in `console.log`.
- null_blk has a native zone append. Zoned hard disks have none, and there the block layer emulates it and reports zones from its cache. To get the same reports from null_blk, don't write data to it before (`guest/zoned-replace-full-zone.sh`).
- `btrfs replace status` shows a replace that has started in memory. The item is on disk only after the commit that follows, so for a crash test wait until the progress is above 0%.

## xfstests

- nixpkgs's `xfstests` works in the VM without changes. On a busy machine, 280 btrfs tests on a light kernel take a few hours of one VM, so deal them out to 2 or 3.
- `btrfs/142` and `btrfs/143` loop forever here: `_btrfs_direct_read_on_mirror` waits for a reader with a pid of the wrong parity. Leave them out.
- These fail with and without this fork's fixes: btrfs/177 and 253 (the test parses sizes as whole GiB, or expects other chunk sizes than on these disks), generic/746 (`rm: missing operand` in the test itself), and on 6.18 btrfs/354 (needs newer lzo checks of the kernel). btrfs/011 fails now and then, when its replace ends before the cancel.
- generic/044 and 046 (7.3) fail if a commit falls into the test, so on a busy machine, and always with `MOUNT_OPTIONS='-o commit=5'`.
- For a change to fsync or the log tree, also run the generic tests of the `log` group (the files in xfstests' `tests/generic/` whose `_begin_fstest` line names it).
