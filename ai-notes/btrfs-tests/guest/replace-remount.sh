# "btrfs: scrub: copy a block group again if its replace was interrupted". A replace that is suspended in the middle of a block group must
# copy the rest of it after the next mount. A read-only remount suspends it (a shutdown does that, as umount fails while the ioctl runs).
M=/mnt/test; n=$(blockdev --getsz /dev/vdb); bad=0
dmsetup create tgt --table "0 $n delay /dev/vdb 0 0 /dev/vdb 0 300" || exit 2
for run in "single 1" "single 4" "raid1 1" "raid1 4"; do
    set -- $run; echo "data $1, metadata raid1, suspended after $2 s"
    wipefs -qa /dev/vda /dev/vdc /dev/mapper/tgt; mkfs.btrfs -q -f -K -d $1 -m raid1 /dev/vda /dev/vdc && mount -o commit=300 /dev/vdc $M || exit 2
    for i in $(seq 120); do head -c 10M /dev/urandom > $M/f$i; done; (cd $M; sha256sum f* > /tmp/sums); sync
    btrfs replace start 1 /dev/mapper/tgt $M || exit 2
    until btrfs replace status -1 $M | grep -q done; do sleep .2; done; sleep $2; btrfs replace status -1 $M; mount -o remount,ro $M; for i in $(seq 60); do umount $M && break; sleep 1; done 2> /dev/null; dmesg | grep suspending | tail -n 1
    btrfs inspect dump-tree -t dev /dev/vdc | grep -A1 'DEV_REPLACE 0' | tail -n 1
    for d in /dev/vda /dev/vdc /dev/mapper/tgt; do btrfs device scan $d > /dev/null; done; mount -o commit=300 /dev/vdc $M || exit 2
    dmsetup suspend tgt --nolockfs; dmsetup load tgt --table "0 $n linear /dev/vdb 0"; dmsetup resume tgt
    for i in $(seq 600); do btrfs replace status -1 $M | grep -q -E 'finished|canceled|failed' && break; sleep .2; done; btrfs replace status -1 $M
    umount $M; btrfs device scan --forget; [ $1 = single ] && btrfs device scan /dev/vdc > /dev/null # RAID1: only the new disk is left
    mount -o ro,degraded /dev/mapper/tgt $M || { echo "  MOUNT FAILED"; exit 1; }
    (cd $M; sha256sum --quiet -c /tmp/sums) > /tmp/diff 2>&1 || { echo "  $(grep -c FAILED /tmp/diff) of 120 files are damaged"; bad=1; }
    umount $M; btrfs device scan --forget; dmsetup suspend tgt; dmsetup load tgt --table "0 $n delay /dev/vdb 0 0 /dev/vdb 0 300"; dmsetup resume tgt
done
exit $bad
