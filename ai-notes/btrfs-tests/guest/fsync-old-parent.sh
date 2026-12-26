# "btrfs: log an old parent directory again if the log only says it exists". A directory with two names after log replay makes the filesystem unmountable.
M=/mnt/test S=/mnt/scratch bad=0; f() { for i; do xfs_io -c fsync $M/$i; done; }
fresh() { echo "$1"; umount $S $M 2>/dev/null; btrfs device scan --forget; wipefs -qa /dev/vda /dev/vdb; mkfs.btrfs -q -f -b 512M /dev/vda; mount -o commit=300 /dev/vda $M; }
crash() { dd if=/dev/vda of=/dev/vdb bs=1M count=512 iflag=direct oflag=direct status=none; umount $M; btrfs device scan --forget; mount /dev/vdb $S || { echo "  MOUNT FAILED"; bad=1; }
    got=$(cd $S && find . -mindepth 1 | sort | tr '\n' ' '); [ "$got" = "$1 " ] || { echo "  EXPECTED $1, GOT $got"; bad=1; }
    umount $S; btrfs check /dev/vdb > /tmp/check 2>&1 || { echo "  BTRFS CHECK FAILED"; grep -E "errors|start:" /tmp/check | head -3; bad=1; }; }
fresh "a logged directory takes the old name of its parent"; mkdir -p $M/a/b/c; sync
rmdir $M/a/b/c; f a/b; mv $M/a $M/b; mv $M/b/b $M/a; f .; crash "./a ./b"
fresh "a directory leaves its parent, which is then renamed in a logged directory"; mkdir -p $M/a/b; sync
touch $M/z; f .; mv $M/a/b $M/c; mv $M/a $M/d; mv $M/c $M/e; f .; crash "./d ./e ./z"
fresh "a file takes the old name of a directory that it had another name in"; mkdir $M/a; echo 1 > $M/a/x; ln $M/a/x $M/y; sync
echo 2 >> $M/y; f y; mv $M/a $M/b; rm $M/b/x; mv $M/y $M/a; f a; crash "./a ./b"
exit $bad
