# "btrfs: allow send and read-only scrub on a rescue mount".
M=/mnt/test bad=0; mkfs.btrfs -q -f /dev/vda; mount /dev/vda $M; head -c 8M /dev/urandom > $M/f; btrfs subvolume snapshot -r $M $M/snap > /dev/null; umount $M
for o in ro ro,rescue=nologreplay ro,rescue=ibadroots ro,rescue=usebackuproot; do
    mount -o $o /dev/vda $M || bad=1
    btrfs send -q -f /dev/null $M/snap || { echo "$o: SEND FAILED"; bad=1; }; btrfs scrub start -B -r $M > /tmp/scrub 2>&1 || { echo "$o: SCRUB FAILED"; bad=1; }
    umount $M
done; exit $bad
