# "btrfs: don't extend an item in a full leaf during log replay". On an unfixed kernel, the mount hits a BUG (here a panic, so the VM ends without an
# exit code). A grown xattr or inode ref item must be replayed into a leaf that is full of other items.
M=/mnt/test S=/mnt/scratch bad=0; f() { for i; do xfs_io -c fsync $M/$i; done; }
fresh() { echo "$1"; umount $S $M 2>/dev/null; btrfs device scan --forget; wipefs -qa /dev/vda /dev/vdb; mkfs.btrfs -q -f -b 512M $MK /dev/vda; mount -o commit=300 /dev/vda $M; }
crash() { dd if=/dev/vda of=/dev/vdb bs=1M count=512 iflag=direct oflag=direct status=none; umount $M; btrfs device scan --forget; mount /dev/vdb $S || { echo "  MOUNT FAILED"; bad=1; }; }
fsck() { umount $S; btrfs check /dev/vdb > /tmp/check 2>&1 || { echo "  BTRFS CHECK FAILED"; grep -E "errors|start:" /tmp/check | head -3; bad=1; }; }
expect() { for i; do [ -e $S/$i ] || { echo "  LOST: $i"; bad=1; }; done; fsck; }
x() { python3 -I -c "import os, sys; os.setxattr(sys.argv[1], 'user.p', bytes([65 + int(sys.argv[2]) % 26]) * int(sys.argv[2]))" $M/$1 $2; }
size() { got=$(python3 -I -c "import os, sys; print(len(os.getxattr(sys.argv[1], 'user.p')))" $S/$1); [ "$got" = $2 ] || { echo "  xattr of $1 has $got bytes, not $2"; bad=1; }; }
grow() { fresh "$1"; touch $M/a; x a $2; touch $M/b; x b $3; sync; setfattr -x user.p $M/a; x a $4; f a; crash; size a $4; size b $3; expect a b; }
MK="" grow "xattr, 16K nodes" 9000 5500 12000; MK="-n 4k" grow "xattr, 4K nodes" 2000 1300 3400; MK="-n 4k" grow "xattr that shrinks" 3400 300 2000
n() { printf "L%02d%0200d" $1 0; }
MK="-n 4k" fresh "inode ref item, 4K nodes"; touch $M/a; for i in $(seq 0 8); do ln $M/a $M/$(n $i); done; touch $M/b; x b 1200; sync
for i in $(seq 9 15); do ln $M/a $M/$(n $i); done; f a; crash; size b 1200; expect a b $(for i in $(seq 0 15); do n $i; echo; done)
exit $bad
