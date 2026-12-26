# "btrfs: don't use the log tree after RENAME_EXCHANGE". Log replay must not remove one of the two exchanged names.
M=/mnt/test S=/mnt/scratch bad=0; f() { for i; do xfs_io -c fsync $M/$i; done; }
fresh() { echo "$1"; umount $S $M 2>/dev/null; btrfs device scan --forget; wipefs -qa /dev/vda /dev/vdb; mkfs.btrfs -q -f -b 512M $MK /dev/vda; mount -o commit=300 /dev/vda $M; }
crash() { dd if=/dev/vda of=/dev/vdb bs=1M count=512 iflag=direct oflag=direct status=none; umount $M; btrfs device scan --forget; mount /dev/vdb $S || { echo "  MOUNT FAILED"; bad=1; }; }
fsck() { umount $S; btrfs check /dev/vdb > /tmp/check 2>&1 || { echo "  BTRFS CHECK FAILED"; grep -E "errors|start:" /tmp/check | head -3; bad=1; }; }
expect() { for i; do [ -e $S/$i ] || { echo "  LOST: $i"; bad=1; }; done; fsck; }
commits() { cat /sys/fs/btrfs/*-*/commit_stats | sed -n 's/^commits //p'; }
xchg() { mv --exchange -T $M/$1 $M/$2 || exit 2; }
fresh "a committed directory and a new file"; mkdir $M/a; sync; touch $M/b; xchg a b; f b; crash; expect a b
fresh "two committed directories, one was renamed before"; mkdir $M/a $M/b; sync; mv $M/a $M/c; xchg c b; f c; crash; expect b c
fresh "a committed file and a new one, in two directories"; mkdir $M/d $M/e; echo 1 > $M/d/a; sync; echo 2 > $M/e/b; xchg d/a e/b; f d/a; crash; expect d/a e/b
fresh "two committed files, fsync of a directory"; mkdir $M/d $M/e; echo 1 > $M/d/a; echo 2 > $M/e/b; sync; xchg d/a e/b; f d; crash; expect d/a e/b
fresh "after an fsync of both"; echo 1 > $M/a; echo 2 > $M/b; f a b; xchg a b; touch $M/z; f z; crash; expect a b z
fresh "a file and a subvolume"; btrfs subvolume create $M/v > /dev/null; echo 1 > $M/a; sync; xchg a v; f v; crash; expect a v
exit $bad
