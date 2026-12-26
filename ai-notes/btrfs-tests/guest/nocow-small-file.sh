# "btrfs: don't inline a block that can be overwritten in place" (7.3). On a full disk, a small NODATACOW file can still be
# overwritten, and extended into its preallocated blocks.
M=/mnt/test bad=0; mkfs.btrfs -q -f -b 400M /dev/vda; mount /dev/vda $M || exit 2
for f in plain prealloc; do touch $M/$f; chattr +C $M/$f; [ $f = plain ] || fallocate -n -l 8K $M/$f; head -c 100 /dev/zero >> $M/$f; done; sync
for b in 1M 64K 4K; do dd if=/dev/zero of=$M/fill bs=$b oflag=append conv=notrunc 2> /dev/null; done; sync
w() { python3 -I -c "
import os, sys; fd = os.open(sys.argv[1], os.O_WRONLY); os.pwrite(fd, b'n' * int(sys.argv[3]), int(sys.argv[2])); os.fsync(fd)" $M/$1 $2 $3 2> /tmp/e || { echo "$1, $3 bytes at $2: $(tail -n 1 /tmp/e) FAILED"; bad=1; }; }
w plain 0 100; w prealloc 0 100; w prealloc 100 2900; w prealloc 4096 4096; exit $bad
