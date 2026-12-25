# "btrfs: don't lose a conflicting inode that moved to a new directory". A committed file moves into a new directory, another one takes its name
# and is fsynced: log replay must not delete the first. The disk right after the fsync is what a power failure would leave.
M=/mnt/test S=/mnt/scratch bad=0; f() { for i; do xfs_io -c fsync $M/$i; done; }
fresh() { echo "$1"; umount $S $M 2>/dev/null; btrfs device scan --forget; wipefs -qa /dev/vda /dev/vdb; mkfs.btrfs -q -f -b 512M $MK /dev/vda; mount -o commit=300 /dev/vda $M; }
crash() { dd if=/dev/vda of=/dev/vdb bs=1M count=512 iflag=direct oflag=direct status=none; umount $M; btrfs device scan --forget; mount /dev/vdb $S || { echo "  MOUNT FAILED"; bad=1; }; }
fsck() { umount $S; btrfs check /dev/vdb > /tmp/check 2>&1 || { echo "  BTRFS CHECK FAILED"; grep -E "errors|start:" /tmp/check | head -3; bad=1; }; }
expect() { for i; do [ -e $S/$i ] || { echo "  LOST: $i"; bad=1; }; done; fsck; }
fresh "into a new directory"; echo old > $M/a; sync; mkdir $M/b; mv $M/a $M/b/a; echo new > $M/a; f a; crash; expect a b/a
fresh "two levels"; echo old > $M/a; sync; mkdir -p $M/b/c; mv $M/a $M/b/c/a; echo new > $M/a; f a; crash; expect a b/c/a
fresh "from a directory into one below it"; mkdir $M/d; echo old > $M/d/a; sync; mkdir $M/d/b; mv $M/d/a $M/d/b/a; echo new > $M/d/a; f d/a; crash; expect d/a d/b/a
fresh "into another directory's new one"; mkdir $M/d $M/e; echo old > $M/d/a; sync; mkdir $M/e/b; mv $M/d/a $M/e/b/a; echo new > $M/d/a; f d/a; crash; expect d/a e/b/a
fresh "the new directory's other files are still logged by a later fsync of its parent"; mkdir $M/m $M/o; echo old > $M/m/a; sync
mkdir $M/o/x; touch $M/o/x/q; mv $M/m/a $M/o/x/a; echo new > $M/m/a; f m/a o; crash; expect m/a o/x/a o/x/q
exit $bad
