# "btrfs: don't lose a hard-linked file when a rename replaces a name of it". The replaced file has another name, and must keep it, but not the replaced one.
M=/mnt/test S=/mnt/scratch bad=0; f() { for i; do xfs_io -c fsync $M/$i; done; }
fresh() { echo "$1"; umount $S $M 2>/dev/null; btrfs device scan --forget; wipefs -qa /dev/vda /dev/vdb; mkfs.btrfs -q -f -b 512M $MK /dev/vda; mount -o commit=300 /dev/vda $M; }
crash() { dd if=/dev/vda of=/dev/vdb bs=1M count=512 iflag=direct oflag=direct status=none; umount $M; btrfs device scan --forget; mount /dev/vdb $S || { echo "  MOUNT FAILED"; bad=1; }; }
fsck() { umount $S; btrfs check /dev/vdb > /tmp/check 2>&1 || { echo "  BTRFS CHECK FAILED"; grep -E "errors|start:" /tmp/check | head -3; bad=1; }; }
expect() { for i; do [ -e $S/$i ] || { echo "  LOST: $i"; bad=1; }; done; fsck; }
commits() { cat /sys/fs/btrfs/*-*/commit_stats | sed -n 's/^commits //p'; }
old() { for i; do [ "$(cat $S/$i 2>/dev/null)" != old ] || { echo "  STILL THE OLD FILE: $i"; bad=1; }; done; }
fresh "the other name is in a new place, the old directory is fsynced"; mkdir $M/t $M/n; echo old > $M/t/a; sync
ln $M/t/a $M/n/a; echo new > $M/c; mv $M/c $M/t/a; rm $M/t/a; f t; crash; expect n/a
fresh "the same, and the old directory is in the log already"; mkdir $M/t $M/n; echo old > $M/t/a; sync; touch $M/t/y; f t
ln $M/t/a $M/n/a; echo new > $M/c; mv $M/c $M/t/a; rm $M/t/a; f t; crash; expect n/a t/y
fresh "the other name is in a new directory"; mkdir $M/t; echo old > $M/t/a; sync
mkdir $M/n; ln $M/t/a $M/n/a; echo new > $M/c; mv $M/c $M/t/a; rm $M/t/a; f t; crash; expect n/a
fresh "the replaced file is fsynced"; mkdir $M/d; echo old > $M/d/b; ln $M/d/b $M/b; echo new > $M/d/a; sync
mv $M/d/a $M/d/b; f b; crash; old d/b; expect b d/b
fresh "the replaced file is fsynced, and the other one comes from another directory"; mkdir $M/d; echo old > $M/d/b; ln $M/d/b $M/b; echo new > $M/a; sync
mv $M/a $M/d/b; f b; crash; old d/b; expect b d/b
exit $bad
