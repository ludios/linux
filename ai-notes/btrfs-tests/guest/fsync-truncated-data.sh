# "btrfs: don't bring truncated data back when a logged file gets a new name". After a file was fsynced, truncated and linked or renamed, and
# another one fsynced, a write behind its end must leave zeros and not the old data. The disk after the fsync is what a power failure would leave.
M=/mnt/test S=/mnt/scratch bad=0; f() { for i; do xfs_io -c fsync $M/$i; done; }
fresh() { echo "$1"; umount $S $M 2>/dev/null; btrfs device scan --forget; wipefs -qa /dev/vda /dev/vdb; mkfs.btrfs -q -f -b 512M $MK /dev/vda; mount -o commit=300 /dev/vda $M; }
crash() { dd if=/dev/vda of=/dev/vdb bs=1M count=512 iflag=direct oflag=direct status=none; umount $M; btrfs device scan --forget; mount /dev/vdb $S || { echo "  MOUNT FAILED"; bad=1; }; }
data() { xfs_io -f -c "pwrite -q -S 0xab 0 8K" $M/b; }
expect() { # NAME SIZE
    [ "$(stat -c %s $S/$1)" = $2 ] || { echo "  $1 has $(stat -c %s $S/$1) bytes, not $2"; bad=1; }
    xfs_io -c "pwrite -q 16K 4K" $S/$1; umount $S; mount /dev/vdb $S # until then, a hole in memory hides the old extent
    cmp -i $2 -n $((16384 - $2)) $S/$1 /dev/zero || { echo "  OLD DATA is back in $1"; bad=1; }
    umount $S; btrfs check /dev/vdb > /tmp/check 2>&1 || { echo "  BTRFS CHECK FAILED"; bad=1; }
}
fresh "truncated to 0 and linked"; data; f b; truncate -s 0 $M/b; ln $M/b $M/c; touch $M/a; f a; crash; expect b 0
fresh "truncated to 0 and renamed"; data; f b; truncate -s 0 $M/b; mv $M/b $M/c; touch $M/a; f a; crash; expect c 0
fresh "truncated to 4K and linked"; data; f b; truncate -s 4K $M/b; ln $M/b $M/c; touch $M/a; f a; crash; expect b 4096
fresh "a file that was committed before"; data; sync; data; f b; truncate -s 0 $M/b; ln $M/b $M/c; touch $M/a; f a; crash; expect b 0
fresh "truncated to 4K, a file that was committed before"; data; sync; data; f b; truncate -s 4K $M/b; ln $M/b $M/c; touch $M/a; f a; crash; expect b 4096
fresh "truncated within a compressed extent"; btrfs property set $M compression zstd; xfs_io -f -c "pwrite -q -S 0xab 0 128K" $M/b; f b; truncate -s 4K $M/b; mv $M/b $M/c; touch $M/a; f a; crash; expect c 4096
MK="-O ^no-holes"; fresh "truncated to 4K and linked, without no-holes"; data; f b; truncate -s 4K $M/b; ln $M/b $M/c; touch $M/a; f a; crash; expect b 4096; MK=
fresh "with an fsync of the file itself"; data; f b; truncate -s 0 $M/b; ln $M/b $M/c; f b; crash; expect b 0
exit $bad
