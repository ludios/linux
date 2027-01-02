# "btrfs: fix missing last_unlink_trans update when a rename replaces a dir" and "btrfs: never log a directory that was removed". What was moved or removed from a directory before a rename replaced it must not come back after a power failure, and the mount must not fail.
M=/mnt/test S=/mnt/scratch bad=0; f() { for i; do xfs_io -c fsync $M/$i || bad=1; done; }
fresh() { echo "$1"; umount $S $M 2>/dev/null; btrfs device scan --forget; wipefs -qa /dev/vda /dev/vdb; mkfs.btrfs -q -f -b 512M /dev/vda; mount -o commit=300 /dev/vda $M; cd $M; }
crash() { dd if=/dev/vda of=/dev/vdb bs=1M count=512 iflag=direct oflag=direct status=none; exec 3<&-; cd /; umount $M; btrfs device scan --forget; mount /dev/vdb $S || { echo "  MOUNT FAILED"; bad=1; }; }
fsck() { umount $S; btrfs check /dev/vdb > /tmp/check 2>&1 || { echo "  BTRFS CHECK FAILED"; grep -E "errors|start:" /tmp/check | head -3; bad=1; }; }
expect() { for i; do [ -e $S/$i ] || { echo "  LOST: $i"; bad=1; }; done; fsck; }
gone() { for i; do [ ! -e $S/$i ] || { echo "  STILL THERE: $i"; bad=1; }; done; }
fresh "it has a new xattr, and its last entry was moved away"; mkdir -p V/X E A; sync; touch V/X/n; f V/X; touch A/k; f A; mv V/X E/X; setfattr -n user.p -v v V; mv -T A V; mv V B; touch z; f z; crash; gone A V/X; expect B/k E/X/n z
fresh "a name was removed from it"; mkdir V E A; echo 1 > V/x; ln V/x E/x; sync; exec 3<V; rm V/x; mv -T A V; f E/x; crash; gone V/x; expect E/x
fresh "it is fsynced itself"; mkdir V A; touch A/k; sync; exec 3<V; mv -T A V; python3 -c 'import os; os.fsync(3)'; crash; gone A; expect V/k
dmesg | grep -E 'WARNING:|BUG:|BTRFS (error|critical) .device vd' && bad=1
exit $bad
