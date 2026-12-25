# "btrfs: fix log replay failure after a rename from an evicted directory". The old name must be gone after a power failure, and the mount must not fail.
M=/mnt/test S=/mnt/scratch bad=0; f() { for i; do xfs_io -c fsync $M/$i; done; }
fresh() { echo "$1"; umount $S $M 2>/dev/null; btrfs device scan --forget; wipefs -qa /dev/vda /dev/vdb; mkfs.btrfs -q -f -b 512M $MK /dev/vda; mount -o commit=300 /dev/vda $M; }
crash() { dd if=/dev/vda of=/dev/vdb bs=1M count=512 iflag=direct oflag=direct status=none; umount $M; btrfs device scan --forget; mount /dev/vdb $S || { echo "  MOUNT FAILED"; bad=1; }; }
fsck() { umount $S; btrfs check /dev/vdb > /tmp/check 2>&1 || { echo "  BTRFS CHECK FAILED"; grep -E "errors|start:" /tmp/check | head -3; bad=1; }; }
expect() { for i; do [ -e $S/$i ] || { echo "  LOST: $i"; bad=1; }; done; fsck; }
commits() { cat /sys/fs/btrfs/*-*/commit_stats | sed -n 's/^commits //p'; }
evict() { echo 2 > /proc/sys/vm/drop_caches; }
gone() { [ ! -e $S/$1 ] || { echo "  STILL THERE: $1"; bad=1; }; }
fresh "a directory"; mkdir -p $M/a/b/c; f a/b; evict; mv $M/a/b/c $M/d; f .; crash; gone a/b/c; expect a/b d
fresh "a committed directory"; mkdir -p $M/a/b/c; sync; touch $M/a/b/x $M/a/b/c/y; f a/b/c a/b; evict; mv $M/a/b/c $M/d; f .; crash; gone a/b/c; expect a/b/x d
fresh "a file"; mkdir $M/a; echo 1 > $M/a/b; f a/b a; evict; mv $M/a/b $M/c; touch $M/z; f z; crash; gone a/b; expect a c z
fresh "a file, renamed in its directory"; mkdir $M/a; echo 1 > $M/a/b; f a/b a; evict; mv $M/a/b $M/a/c; touch $M/z; f z; crash; gone a/b; expect a/c z
dmesg | grep -E 'WARNING:|BUG:|BTRFS (error|critical) .device vd' && bad=1
exit $bad
