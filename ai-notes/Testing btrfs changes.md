How to show that a btrfs change is right, or that a suspicion is wrong: the VM rig in `ai-notes/btrfs-tests/`, tricks for making rare states happen, and what xfstests does in this rig. Read "Reviewing btrfs changes.md" first for what to look for.

## The rig

Everything needs only nix, `/dev/kvm` and a checkout. nixpkgs comes from `<nixpkgs>`; add `-I nixpkgs=PATH` through `NIX_PATH` for another one.

	cd ai-notes/btrfs-tests
	./build-kernel TREE /tmp/k-light light       # btrfs assertions only: for functional tests and xfstests
	./build-kernel TREE /tmp/k-debug             # KASAN, lockdep, kmemleak, fault injection: for races, UAF, lock order
	./run-vm /tmp/k-light guest/fsync-names.sh   # one script in a VM with 8 empty 10 GB disks; prints the log directory
	./run-tests /tmp/k-light /tmp/logs           # every test in guest/, 4 VMs at a time
	TIMEOUT=7200 ./run-xfstests /tmp/k-light /tmp/x 3 btrfs/001 btrfs/002 ...

- `guest/*.sh` has one test for each btrfs fix of this fork that isn't from upstream; the first line of each names the commit. Each fails without its fix. Run them all after moving a branch to a newer release. `nocow-small-file` and `private-data` test bugs that only 7.3 had.
- A guest script runs as root under bash with the tools of `default.nix` in PATH, including gcc and python3. Its exit status is the result. Put more files into the log directory to have them at `/out`.
- Use a tree of your own for a build (`git worktree` or `git clone --shared`): the work tree of this checkout belongs to everybody. An incremental build after a change to one `.c` file takes about a minute with the light configuration.
- `remove-slow-read` and `remove-slow-discard` see their bug only on the debug kernel, and `seed-add-fails` is made for it. `zoned-replace-remount` needs `MEM=6G`.
- To limit the time of a VM, set `TIMEOUT` (seconds). `timeout 60 ./run-vm ...` ends only the script and leaves QEMU running.
- A debug kernel is 5 to 10 times slower, and slower still on a busy machine, so that tests with timing in them can fail there for no reason. Prove function on the light kernel, and use the debug one for what only it can see.
- Compare with the unfixed kernel, always: a test that never failed proves nothing.

## Making the rare state happen

- **Power failure.** `dd` the device to a second one with O_DIRECT right after the fsync, unmount, `btrfs device scan --forget`, mount the copy (`guest/fsync-names.sh`). Mount with `commit=300`, so that no commit comes between. For each state in between, not only the last: dm-log-writes and `replay-log` (in xfstests' `src/log-writes`, with `--check fua --fsck`).
- **Slow disk.** dm-delay takes separate delays for reads and writes, and a table can use it for a part of the disk only. Delayed reads stretch a mount, a relocation or a replace to any length. Delay only writes to keep a direct write in flight. A flush is delayed as a write is, unless the table has a third device triple for it, so a delay on flushes can hide a missing wait.
- **Failing disk.** dm-error in a part of the table. It fails a bio inside `submit_bio()`; dm-delay on top of dm-error fails it later, as a disk does, and some code only handles one of these. The primary super block is at sectors 128 to 135.
- **Changing a table under a mounted filesystem:** `dmsetup suspend --nolockfs`, `dmsetup load`, `dmsetup resume`. Without `--nolockfs`, suspend freezes the filesystem first, so a commit runs, and in 7.3 it fails with EBUSY for the target of a replace.
- **ENOMEM.** `failslab` for one cache with `cache-filter` and `times=1`; `fail_function` for functions marked ALLOW_ERROR_INJECTION, or bpftrace's `override`. **ENOSPC:** `mkfs.btrfs -b 400M`, then fill the disk with writes of 1M, 64K and 4K. A tiny filesystem uses mixed block groups only if told to (`-M`).
- **Eviction** of one inode: close it, then `echo 2 > /proc/sys/vm/drop_caches`; it stays if anything still holds a reference, such as a delayed iput.
- **A race of a few instructions:** a temporary patch with `msleep()` or a boot parameter in a throwaway build. Never put it into the tree that has the fix. For a failure in a later transaction, which no fault injection hits reliably, the same way: a boot parameter that lets `btrfs_replace_file_extents()` return -ENOSPC for its second transaction showed the double free of a preallocated extent.
- After a test, look at more than the test's own result: `btrfs check`, `btrfs device stats`, `btrfs scrub`, `dmesg`, and a second mount. A fsck that ends with status 0 can still have printed errors about the log tree or the free space tree.

`btrfs check` of a crashed copy sees the state before log replay. Check once more after a mount.

## Traps

- btrfs-progs scans all block devices, and reads from null_blk succeed without filling the buffer, so an old super block that is left in the buffer makes /dev/nullb0 a member of the filesystem. `btrfs check` then reports "bad tree block ..., have=0" for a good filesystem, about once in 30 times. `run-vm` boots with `null_blk.nr_devices=0` for that.
- There is no udev in the VM. `DM_DISABLE_UDEV=1` (which `run-vm` sets) makes dmsetup create its nodes itself; else it hangs.
- btrfs remembers scanned devices. After copying or renaming a device, use `btrfs device scan --forget`, else the copy with the same fsid mounts as the original, or a stale member device is used.
- mkfs from current btrfs-progs turns on no-holes, free-space-tree and block-group-tree. Bugs of the older formats need `-O ^no-holes`, `-O ^block-group-tree` and so on, and `-n 4k` gives deeper trees.
- O_DIRECT writes in 6.18 are buffered writes unless the file is NODATASUM and the data profile is single or raid0.
- Leave `oops=panic` on, so that a crash ends the VM at once and not at the timeout; the oops is in `console.log`.
- null_blk has a native zone append. Zoned hard disks have none, and there the block layer emulates it and reports zones from its cache. To get the same reports from null_blk, don't write data to it before (`guest/zoned-replace-full-zone.sh`).
- `btrfs replace status` says "Never started" until the replace has written its item.

## xfstests

- nixpkgs's `xfstests` works in the VM without changes. On a busy machine, 280 btrfs tests on a light kernel take a few hours of one VM, so deal them out to 2 or 3.
- `btrfs/142` and `btrfs/143` loop forever here: `_btrfs_direct_read_on_mirror` waits for a reader with a pid of the wrong parity. Leave them out.
- These fail with and without this fork's fixes: btrfs/177 and 253 (the test parses sizes as whole GiB, or expects other chunk sizes than on these disks), and on 6.18 btrfs/354 (needs newer lzo checks of the kernel). btrfs/011 fails now and then, when its replace ends before the cancel.
- For a change to fsync or the log tree, also run the generic tests of the `log` group (`xfstests-check -g log -n` lists them).
