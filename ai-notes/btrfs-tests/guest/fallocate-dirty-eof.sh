# "btrfs: don't persist an i_size past an unwritten block in fallocate" and c562ba61fc5e, which it corrects (the last two parts), and "btrfs: don't persist an i_size past an unwritten block over old prealloc" (the third part). Without no-holes, the
# i_size on disk must not cover a dirty block that has no file extent item yet, nor stay behind a preallocated range.
M=/mnt/test S=/mnt/scratch bad=0; f() { for i; do xfs_io -c fsync $M/$i; done; }
fresh() { echo "$1"; umount $S $M 2>/dev/null; btrfs device scan --forget; wipefs -qa /dev/vda /dev/vdb; mkfs.btrfs -q -f -b 512M $MK /dev/vda; mount -o commit=300 /dev/vda $M; }
crash() { dd if=/dev/vda of=/dev/vdb bs=1M count=512 iflag=direct oflag=direct status=none; umount $M; btrfs device scan --forget; mount /dev/vdb $S || { echo "  MOUNT FAILED"; bad=1; }; }
fsck() { umount $S; btrfs check /dev/vdb > /tmp/check 2>&1 || { echo "  BTRFS CHECK FAILED"; grep -E "errors|start:" /tmp/check | head -3; bad=1; }; }
expect() { for i; do [ -e $S/$i ] || { echo "  LOST: $i"; bad=1; }; done; fsck; }
MK="-O ^no-holes"; commit() { python3 -I -c "
import array, fcntl, os, sys; fd = os.open(sys.argv[1], os.O_RDONLY); b = array.array('Q', [0]); fcntl.ioctl(fd, 0x80089418, b); fcntl.ioctl(fd, 0x40089416, b)" $M; }  # start and wait for a commit, without writeback
size() { got=$(stat -c %s $S/a); [ "$got" = $1 ] || { echo "  a has $got bytes, not $1"; bad=1; }; }
fresh "fallocate behind a dirty block"; head -c 100 /dev/zero > $M/a; xfs_io -c "falloc 8192 3000" $M/a; commit; crash; expect a
fresh "zero range behind a dirty block"; head -c 100 /dev/zero > $M/a; xfs_io -c "fzero 8192 3000" $M/a; commit; crash; expect a
fresh "fallocate over a preallocation, behind a dirty block"; head -c 100 /dev/zero > $M/a; xfs_io -c "falloc -k 8192 3000" -c "falloc 8192 3000" $M/a; commit; crash; expect a
remount() { sync; umount $M; mount -o commit=300 /dev/vda $M; }
fresh "fallocate over the end of an older preallocation"; touch $M/a; fallocate -n -o 4M -l 4M $M/a; remount; fallocate -o 7M -l 2M $M/a; sync; crash; size 9437184; expect a
fresh "the same with 100 bytes in the file"; head -c 100 /dev/zero > $M/a; fallocate -n -l 100000 $M/a; remount; fallocate -o 8192 -l 100000 $M/a; sync; crash; size 108192; expect a
exit $bad
