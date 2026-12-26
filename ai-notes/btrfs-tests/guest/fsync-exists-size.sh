# "btrfs: don't log a new i_size when only logging that an inode exists". A file with an unflushed append gets a new link, and the link's directory is
# fsynced. That doesn't have to save the append, but the file must not get the new size without the data. It happens if the inode item and the
# inode ref are in different leaves, so try many files with 4K nodes.
M=/mnt/test S=/mnt/scratch bad=0; f() { for i; do xfs_io -c fsync $M/$i; done; }
fresh() { echo "$1"; umount $S $M 2>/dev/null; btrfs device scan --forget; wipefs -qa /dev/vda /dev/vdb; mkfs.btrfs -q -f -b 512M $MK /dev/vda; mount -o commit=300 /dev/vda $M; }
crash() { dd if=/dev/vda of=/dev/vdb bs=1M count=512 iflag=direct oflag=direct status=none; umount $M; btrfs device scan --forget; mount /dev/vdb $S || { echo "  MOUNT FAILED"; bad=1; }; }
fsck() { umount $S; btrfs check /dev/vdb > /tmp/check 2>&1 || { echo "  BTRFS CHECK FAILED"; grep -E "errors|start:" /tmp/check | head -3; bad=1; }; }
expect() { for i; do [ -e $S/$i ] || { echo "  LOST: $i"; bad=1; }; done; fsck; }
x() { python3 -I -c "import os, sys; os.setxattr(sys.argv[1], 'user.p', b'v' * int(sys.argv[2]))" $M/$1 $2; }
for MK in "-n 4k" "-n 4k -O ^no-holes"; do for seed in 1 2; do
	fresh "mkfs $MK, layout $seed"; mkdir $M/d; n=0
	for i in $(seq 100 219); do head -c 8192 /dev/urandom > $M/f$i; x f$i $((100 + (i * 397 * seed) % 1300)); done; sync
	for i in $(seq 100 4 219); do head -c 20000 /dev/urandom >> $M/f$i; ln $M/f$i $M/d/f$i; done; f d; crash
	for i in $(seq 100 4 219); do [ $(stat -c %s $S/f$i) = 8192 ] || [ -n "$(tail -c 1000 $S/f$i | tr -d '\0')" ] || n=$((n + 1)); done
	[ $n = 0 ] || { echo "  $n of 30 files have a new size without the data"; bad=1; }; expect d
done; done
exit $bad
