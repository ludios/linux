# "btrfs: don't lose a file that was moved with link and unlink". A committed file must survive the fsync of its old directory or of another file.
M=/mnt/test S=/mnt/scratch bad=0; f() { for i; do xfs_io -c fsync $M/$i; done; }
fresh() { echo "$1"; umount $S $M 2>/dev/null; btrfs device scan --forget; wipefs -qa /dev/vda /dev/vdb; mkfs.btrfs -q -f -b 512M $MK /dev/vda; mount -o commit=300 /dev/vda $M; }
crash() { dd if=/dev/vda of=/dev/vdb bs=1M count=512 iflag=direct oflag=direct status=none; umount $M; btrfs device scan --forget; mount /dev/vdb $S || { echo "  MOUNT FAILED"; bad=1; }; }
fsck() { umount $S; btrfs check /dev/vdb > /tmp/check 2>&1 || { echo "  BTRFS CHECK FAILED"; grep -E "errors|start:" /tmp/check | head -3; bad=1; }; }
expect() { for i; do [ -e $S/$i ] || { echo "  LOST: $i"; bad=1; }; done; fsck; }
commits() { cat /sys/fs/btrfs/*-*/commit_stats | sed -n 's/^commits //p'; }
fresh "maildir delivery of two files, fsync of the second"; mkdir $M/t $M/n; echo 1 > $M/t/a; echo 2 > $M/t/b; sync
for i in a b; do ln $M/t/$i $M/n/$i; rm $M/t/$i; done; f n/b; crash; expect n/a n/b
fresh "the old directory is fsynced"; mkdir $M/c; echo 1 > $M/c/b; sync; ln $M/c/b $M/a; rm $M/c/b; f c; crash; expect a
fresh "the old directory is in the log already"; mkdir $M/d; echo 1 > $M/d/a; sync; touch $M/d/y; f d; mkdir $M/n; ln $M/d/a $M/n/a; rm $M/d/a; f d; crash; expect n/a
fresh "the inode is in the log, but not the new directory of its other name"; mkdir $M/d; echo 1 > $M/d/a; sync
mkdir $M/n; ln $M/d/a $M/n/a; ln $M/d/a $M/d/b; f d; rm $M/d/a $M/d/b; f d; crash; expect n/a
fresh "an fsync of a directory still logs all new files below it"; mkdir $M/m; echo 1 > $M/f; sync
ln $M/f $M/m/f2; mkdir -p $M/m/x/y; ln $M/f $M/m/x/y/l; touch $M/m/x/y/q; f m; crash; expect f m/f2 m/x/y/l m/x/y/q
fresh "lock files made with link() don't cause commits"; mkdir $M/d; touch $M/h; sync; touch $M/d/x; f d; c=$(commits)
for i in $(seq 20); do echo $i > $M/d/t; ln $M/d/t $M/d/lock; rm $M/d/t $M/d/lock; echo $i >> $M/h; f h; echo $i >> $M/d/x; f d; done
c=$(($(commits) - c)); [ $c = 0 ] || { echo "  $c COMMITS for 20 locks"; bad=1; }
fresh "an fsync of a new directory with a hard link in it, in a new directory, doesn't cause a commit"; c=$(commits)
for i in $(seq 20); do mkdir -p $M/p$i/d; touch $M/p$i/d/x; ln $M/p$i/d/x $M/p$i/d/y; f p$i/d; done; c=$(($(commits) - c)); [ $c = 0 ] || { echo "  $c COMMITS for 20 directories"; bad=1; }
crash; expect p1/d/x p1/d/y p20/d/x p20/d/y
exit $bad
