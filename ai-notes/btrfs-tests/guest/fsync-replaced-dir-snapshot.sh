# "btrfs: fix log replay after removing a directory that had a snapshot". The mount after a power failure must not fail.
M=/mnt/test S=/mnt/scratch bad=0; f() { for i; do xfs_io -c fsync $M/$i; done; }
fresh() { echo "$1"; umount $S $M 2>/dev/null; btrfs device scan --forget; wipefs -qa /dev/vda /dev/vdb; mkfs.btrfs -q -f -b 512M $MK /dev/vda; mount -o commit=300 /dev/vda $M; }
crash() { dd if=/dev/vda of=/dev/vdb bs=1M count=512 iflag=direct oflag=direct status=none; umount $M; btrfs device scan --forget; mount /dev/vdb $S || { echo "  MOUNT FAILED"; bad=1; }; }
fsck() { umount $S; btrfs check /dev/vdb > /tmp/check 2>&1 || { echo "  BTRFS CHECK FAILED"; grep -E "errors|start:" /tmp/check | head -3; bad=1; }; }
expect() { for i; do [ -e $S/$i ] || { echo "  LOST: $i"; bad=1; }; done; fsck; }
commits() { cat /sys/fs/btrfs/*-*/commit_stats | sed -n 's/^commits //p'; }
for how in "rmdir + mkdir" "mv -T"; do for sync in "" ", sync"; do
	fresh "a snapshot is deleted$sync, and its directory is replaced with $how, fsync of the directory"; mkdir $M/a; btrfs subvolume snapshot $M $M/a/s > /dev/null; sync
	btrfs subvolume delete $M/a/s > /dev/null; [ -z "$sync" ] || sync
	if [ "$how" = "mv -T" ]; then mkdir $M/b; mv -T $M/b $M/a; else rmdir $M/a; mkdir $M/a; fi; f a; crash; expect a
done; done
fresh "the same, fsync of a file in it"; mkdir $M/a; btrfs subvolume snapshot $M $M/a/s > /dev/null; sync
btrfs subvolume delete $M/a/s > /dev/null; mkdir $M/b; touch $M/b/x; mv -T $M/b $M/a; f a/x; crash; expect a/x
fresh "the same, fsync of the parent"; mkdir -p $M/p/a; btrfs subvolume snapshot $M $M/p/a/s > /dev/null; sync
btrfs subvolume delete $M/p/a/s > /dev/null; mkdir $M/p/b; mv -T $M/p/b $M/p/a; f p; crash; expect p/a
fresh "the replaced directory and the new one are in the log, fsync of something else"; mkdir $M/a; btrfs subvolume snapshot $M $M/a/s > /dev/null; sync
touch $M/a/x; f a; rm $M/a/x; btrfs subvolume delete $M/a/s > /dev/null; mkdir $M/b; f b; mv -T $M/b $M/a; touch $M/other; f other; crash; expect a other
fresh "the directory is moved out of a logged one and removed, fsync of something else"; mkdir $M/a $M/z; btrfs subvolume snapshot $M $M/a/s > /dev/null; sync
touch $M/1; f .; btrfs subvolume delete $M/a/s > /dev/null; mv $M/a $M/z/a; rmdir $M/z/a; touch $M/2; f 2; crash; expect z 1 2
fresh "the same, without a move"; mkdir $M/a; btrfs subvolume snapshot $M $M/a/s > /dev/null; sync
touch $M/1; f .; btrfs subvolume delete $M/a/s > /dev/null; rmdir $M/a; touch $M/2; f 2; crash; expect 1 2
for how in "mv -T" rmdir; do
	fresh "the directory was renamed before its parent was logged, and is removed with $how, fsync of something else"; mkdir -p $M/d/foo $M/e; btrfs subvolume snapshot $M $M/d/foo/s > /dev/null; sync
	mv $M/d/foo $M/d/foo2; f d; btrfs subvolume delete $M/d/foo2/s > /dev/null
	if [ "$how" = rmdir ]; then rmdir $M/d/foo2; else mkdir $M/e/bar; f e/bar; mv -T $M/e/bar $M/d/foo2; fi; touch $M/other; f other; crash; expect d other
	fresh "the same, but the snapshot is deleted first"; mkdir -p $M/d/foo $M/e; btrfs subvolume snapshot $M $M/d/foo/s > /dev/null; sync
	btrfs subvolume delete $M/d/foo/s > /dev/null; mv $M/d/foo $M/d/foo2; f d
	if [ "$how" = rmdir ]; then rmdir $M/d/foo2; else mkdir $M/e/bar; f e/bar; mv -T $M/e/bar $M/d/foo2; fi; touch $M/other; f other; crash; expect d other
done
dmesg | grep -E 'WARNING:|BUG:|BTRFS (error|critical) .device vd' && bad=1
exit $bad
