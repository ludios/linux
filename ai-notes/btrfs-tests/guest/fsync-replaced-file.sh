# "btrfs: don't lose the name of a fsynced file that is replaced". A file that was never fsynced replaces one that was: afterwards there must be one of the two.
M=/mnt/test S=/mnt/scratch bad=0; f() { for i; do xfs_io -c fsync $M/$i; done; }
fresh() { echo "$1"; umount $S $M 2>/dev/null; btrfs device scan --forget; wipefs -qa /dev/vda /dev/vdb; mkfs.btrfs -q -f -b 512M $MK /dev/vda; mount -o commit=300 /dev/vda $M; }
crash() { dd if=/dev/vda of=/dev/vdb bs=1M count=512 iflag=direct oflag=direct status=none; umount $M; btrfs device scan --forget; mount /dev/vdb $S || { echo "  MOUNT FAILED"; bad=1; }; }
fsck() { umount $S; btrfs check /dev/vdb > /tmp/check 2>&1 || { echo "  BTRFS CHECK FAILED"; grep -E "errors|start:" /tmp/check | head -3; bad=1; }; }
expect() { for i; do [ -e $S/$i ] || { echo "  LOST: $i"; bad=1; }; done; fsck; }
replace() { echo new > $M/b; mv $M/b $M/a; touch $M/z; f z; crash; expect a z; }
commits() { cat /sys/fs/btrfs/*-*/commit_stats | sed -n 's/^commits //p'; }
fresh "new file, fsynced"; echo old > $M/a; f a; replace
for how in mv "ln + rm"; do
	move() { if [ "$how" = mv ]; then mv $M/d/x $M/a; else ln $M/d/x $M/a; rm $M/d/x; fi; }
	fresh "committed, then $how, fsynced"; mkdir $M/d; echo old > $M/d/x; sync; move; f a; replace
	fresh "committed, then $how from a directory in the log, fsynced"; mkdir $M/d; echo old > $M/d/x; sync; touch $M/d/y; f d; move; f a; replace
	fresh "committed, changed, fsynced, then $how, fsynced"; mkdir $M/d; echo old > $M/d/x; sync; echo more >> $M/d/x; f d/x; move; f a; replace
done
fresh "temporary files that are fsynced first don't cause commits"; echo old > $M/a; sync; c=$(commits)
for i in $(seq 20); do echo $i > $M/t; f t; mv $M/t $M/a; done; c=$(($(commits) - c)); [ $c = 0 ] || { echo "  $c COMMITS for 20 saves"; bad=1; }
fresh "a committed file with a second name, changed and fsynced"; echo old > $M/a; ln $M/a $M/a2; sync; setfattr -n user.x -v 1 $M/a; f a; echo new > $M/b; mv $M/b $M/a; touch $M/z; f z; crash; expect a a2 z
fresh "a directory that was renamed and fsynced, replaced by another"; mkdir $M/x; sync; mv $M/x $M/a; f a; mkdir $M/b; mv -T $M/b $M/a; touch $M/z; f z; crash; expect a z
fresh "a committed file in a directory that was fsynced, replaced from another one"; mkdir $M/d $M/e; echo old > $M/d/a; sync; for i in $(seq 300); do : > $M/d/$i; done; f d; echo new > $M/e/b; mv $M/e/b $M/d/a; touch $M/z; f z; crash; expect d/a z
fresh "saving through a temporary file and an fsync of the directory doesn't cause commits"; mkdir $M/d; sync; c=$(commits)
for i in $(seq 20); do echo $i > $M/d/t; mv $M/d/t $M/d/a; f d; done; c=$(($(commits) - c)); [ $c = 0 ] || { echo "  $c COMMITS for 20 saves"; bad=1; }; crash; expect d/a
exit $bad
