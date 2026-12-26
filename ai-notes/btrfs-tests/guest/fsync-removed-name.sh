# "btrfs: don't log a directory entry that has a delayed deletion". A name that was created and removed in the same transaction, before an fsync of its
# directory, must not come back after a power failure, although the file has another name. The disk right after the fsync is what a power failure would leave.
M=/mnt/test S=/mnt/scratch bad=0
try() { # [1: create so many files that the delayed insertion of the name runs before it is removed]
    wipefs -qa /dev/vda /dev/vdb; mkfs.btrfs -q -f -b 512M /dev/vda; mount -o commit=300 /dev/vda $M; cd $M; mkdir d e g; sync
    touch d/x; [ "$1" ] && { for i in $(seq 3000); do : > g/$i; done; sleep 1; }; ln d/x e/y; rm d/x; xfs_io -c fsync d
    dd if=/dev/vda of=/dev/vdb bs=1M count=512 iflag=direct oflag=direct status=none; cd /; umount $M; btrfs device scan --forget; mount /dev/vdb $S || { echo "MOUNT FAILED"; exit 1; }
    echo "flush=$1: d: $(ls $S/d | tr '\n' ' ') e: $(ls $S/e | tr '\n' ' ')"; [ -e $S/d/x ] && { echo "  BACK"; bad=1; }
    umount $S; btrfs check /dev/vdb > /tmp/check 2>&1 || { echo "  BTRFS CHECK FAILED"; bad=1; }; btrfs device scan --forget
}
try ""; try 1; exit $bad
