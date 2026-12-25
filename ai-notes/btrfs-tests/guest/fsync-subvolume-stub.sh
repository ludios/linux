# "btrfs: fix log replay failure after removing the stub of a subvolume". A snapshot has an empty directory in the place of a nested subvolume. The mount after its rmdir, an fsync and a power failure must not fail.
M=/mnt/test S=/mnt/scratch bad=0; f() { for i; do xfs_io -c fsync $M/$i; done; }
fresh() { echo "$1"; umount $S $M 2>/dev/null; btrfs device scan --forget; wipefs -qa /dev/vda /dev/vdb; mkfs.btrfs -q -f -b 512M $MK /dev/vda; mount -o commit=300 /dev/vda $M; }
crash() { dd if=/dev/vda of=/dev/vdb bs=1M count=512 iflag=direct oflag=direct status=none; umount $M; btrfs device scan --forget; mount /dev/vdb $S || { echo "  MOUNT FAILED"; bad=1; }; }
fsck() { umount $S; btrfs check /dev/vdb > /tmp/check 2>&1 || { echo "  BTRFS CHECK FAILED"; grep -E "errors|start:" /tmp/check | head -3; bad=1; }; }
expect() { for i; do [ -e $S/$i ] || { echo "  LOST: $i"; bad=1; }; done; fsck; }
commits() { cat /sys/fs/btrfs/*-*/commit_stats | sed -n 's/^commits //p'; }
mk() { btrfs subvolume create $M/v > /dev/null; mkdir $M/v/d; btrfs subvolume create $M/v/d/n > /dev/null; for i in 1 2 3; do echo $i > $M/v/f$i; done; sync; btrfs subvolume snapshot $M/v $M/s > /dev/null; sync; }
gone() { [ ! -e $S/$1 ] || { echo "  STILL THERE: $1"; bad=1; }; }
fresh "rmdir, fsync of its parent"; mk; rmdir $M/s/d/n; f s/d; crash; gone s/d/n; expect s/d s/f1 s/f2 s/f3
fresh "rmdir, fsync of a new file in its parent"; mk; rmdir $M/s/d/n; touch $M/s/d/x; f s/d/x; crash; expect s/d/x s/f1 s/f2 s/f3
fresh "rmdir of it and its parent, fsync of a new parent"; mk; rmdir $M/s/d/n $M/s/d; mkdir $M/s/d; f s/d; crash; gone s/d/n; expect s/d s/f1 s/f2 s/f3
fresh "a committed directory in the same parent replaces it, fsync of that"; mk; mkdir $M/s/d/x; sync; mv -T $M/s/d/x $M/s/d/n; f s/d/n; crash; expect s/d/n s/f1 s/f2 s/f3
fresh "a committed directory in the same parent replaces it, fsync of the parent"; mk; mkdir $M/s/d/x; sync; mv -T $M/s/d/x $M/s/d/n; f s/d; crash; expect s/d/n s/f1 s/f2 s/f3
fresh "a committed file in the same parent takes the name after an rmdir, fsync of the file"; mk; touch $M/s/d/x; sync; rmdir $M/s/d/n; mv -T $M/s/d/x $M/s/d/n; f s/d/n; crash; expect s/d/n s/f1 s/f2 s/f3
for how in "mv -T" rmdir; do
	fresh "its parent was renamed and the directory above logged, and is removed with $how after it, fsync of something else"; mk; mv $M/s/d $M/s/d2; f s; rmdir $M/s/d2/n
	if [ "$how" = rmdir ]; then rmdir $M/s/d2; else mkdir $M/s/e; f s/e; mv -T $M/s/e $M/s/d2; fi; touch $M/s/other; f s/other; crash; gone s/d; expect s/other s/f1 s/f2 s/f3
done
dmesg | grep -E 'WARNING:|BUG:|BTRFS (error|critical) .device vd' && bad=1
exit $bad
