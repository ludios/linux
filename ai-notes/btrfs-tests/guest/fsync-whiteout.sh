# "btrfs: don't lose the whiteout of a rename". After a rename with RENAME_WHITEOUT there must be a whiteout (character device 0:0) or the old file at the old name.
M=/mnt/test S=/mnt/scratch bad=0; f() { for i; do xfs_io -c fsync $M/$i; done; }
fresh() { echo "$1"; umount $S $M 2>/dev/null; btrfs device scan --forget; wipefs -qa /dev/vda /dev/vdb; mkfs.btrfs -q -f -b 512M $MK /dev/vda; mount -o commit=300 /dev/vda $M; }
crash() { dd if=/dev/vda of=/dev/vdb bs=1M count=512 iflag=direct oflag=direct status=none; umount $M; btrfs device scan --forget; mount /dev/vdb $S || { echo "  MOUNT FAILED"; bad=1; }; }
fsck() { umount $S; btrfs check /dev/vdb > /tmp/check 2>&1 || { echo "  BTRFS CHECK FAILED"; grep -E "errors|start:" /tmp/check | head -3; bad=1; }; }
expect() { for i; do [ -e $S/$i ] || { echo "  LOST: $i"; bad=1; }; done; fsck; }
commits() { cat /sys/fs/btrfs/*-*/commit_stats | sed -n 's/^commits //p'; }
white() { python3 -c 'import ctypes, os, sys; a, b = map(os.fsencode, sys.argv[1:]); sys.exit(ctypes.CDLL(None).renameat2(-100, a, -100, b, 4) != 0)' $M/$1 $M/$2 || { echo "  RENAME FAILED"; bad=1; }; }
isold() { [ -c $S/$1 ] || [ "$(cat $S/$1 2>/dev/null)" = 1 ] || { echo "  NO WHITEOUT: $1"; bad=1; }; }
fresh "the directory is in the log"; mkdir $M/d; echo 1 > $M/d/a; sync; touch $M/d/y; f d; white d/a d/b; touch $M/z; f z; crash; isold d/a; expect z
fresh "the file is in the log"; mkdir $M/d $M/e; echo 1 > $M/d/a; sync; echo 1 > $M/d/a; f d/a; white d/a e/a; touch $M/z; f z; crash; isold d/a; expect z
fresh "the file is fsynced afterwards"; mkdir $M/d; echo 1 > $M/d/a; sync; white d/a d/b; f d/b; crash; isold d/a; expect d/b
fresh "the directory is fsynced afterwards"; mkdir $M/d; echo 1 > $M/d/a; sync; white d/a d/b; f d; crash; isold d/a; expect d/b
exit $bad
