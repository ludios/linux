# "btrfs: don't reuse the index of a dir entry deleted since the commit". The mount after a power failure must not fail.
M=/mnt/test S=/mnt/scratch bad=0; f() { for i; do xfs_io -c fsync $M/$i; done; }
fresh() { echo "$1"; umount $S $M 2>/dev/null; btrfs device scan --forget; wipefs -qa /dev/vda /dev/vdb; mkfs.btrfs -q -f -b 512M $MK /dev/vda; mount -o commit=300 /dev/vda $M; }
crash() { dd if=/dev/vda of=/dev/vdb bs=1M count=512 iflag=direct oflag=direct status=none; umount $M; btrfs device scan --forget; mount /dev/vdb $S || { echo "  MOUNT FAILED"; bad=1; }; }
fsck() { umount $S; btrfs check /dev/vdb > /tmp/check 2>&1 || { echo "  BTRFS CHECK FAILED"; grep -E "errors|start:" /tmp/check | head -3; bad=1; }; }
expect() { for i; do [ -e $S/$i ] || { echo "  LOST: $i"; bad=1; }; done; fsck; }
commits() { cat /sys/fs/btrfs/*-*/commit_stats | sed -n 's/^commits //p'; }
remount() { umount $M; mount -o commit=300 /dev/vda $M; }
many() { for i in $(seq 1500); do : > $M/o/$i; done; } # so that the delayed deletion of the entry gets into the tree
fresh "the last entry of a directory is deleted, and a new file is fsynced"; mkdir $M/d $M/o; touch $M/d/a $M/d/b; sync; remount; rm $M/d/b; many; echo new > $M/d/c; f d/c; crash; expect d/a d/c
fresh "the same with a rename from another directory"; mkdir $M/d $M/o; touch $M/d/a $M/d/b $M/x; sync; remount; rm $M/d/b; many; mv $M/x $M/d/c; f d/c; crash; expect d/a d/c
fresh "the same with a new directory"; mkdir $M/d $M/o; touch $M/d/a $M/d/b; sync; remount; rm $M/d/b; many; mkdir $M/d/c; f d/c; crash; expect d/a d/c
fresh "the last entry is renamed away instead"; mkdir $M/d $M/o; touch $M/d/a $M/d/b; sync; remount; mv $M/d/b $M/b; many; echo new > $M/d/c; f d/c; crash; expect d/a d/c
dmesg | grep -E 'WARNING:|BUG:|BTRFS (error|critical) .device vd' && bad=1
exit $bad
