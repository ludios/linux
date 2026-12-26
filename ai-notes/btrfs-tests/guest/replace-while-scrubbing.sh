# "btrfs: scrub: only let a device replace move its own cursor". A scrub of device 2 runs when a replace of device 1 starts, and ends while the
# replace copies its first data block group. If a read-only remount and an unmount suspend the
# replace, the next mount must resume it where it was, not where the scrub was.
M=/mnt/test; n=$(blockdev --getsz /dev/vdb); bad=0; running() { btrfs replace status -1 $M | grep -q done; }
dmsetup create tgt --table "0 $n delay /dev/vdb 0 0 /dev/vdb 0 300" || exit 2
wipefs -qa /dev/vda /dev/vdc /dev/mapper/tgt; mkfs.btrfs -q -f -K -b 8G -d raid1 -m raid1 /dev/vda /dev/vdc && mount -o commit=300 /dev/vda $M || exit 2
for i in $(seq 150); do head -c 10M /dev/urandom > $M/f$i; done; (cd $M; sha256sum f* > /tmp/sums); sync
limit=$(echo /sys/fs/btrfs/*/devinfo/2/scrub_speed_max); echo 1M > $limit; btrfs scrub start -r -B /dev/vdc > /dev/null 2>&1 & sleep 1
btrfs replace start 1 /dev/mapper/tgt $M; for i in $(seq 50); do btrfs replace status -1 $M | grep -q '^[3-9][.].*done' && break; sleep .1; done; sleep .5; echo 0 > $limit; wait
touch $M/x; sync; running || { echo "the replace has ended too early"; exit 2; }
btrfs replace status -1 $M; mount -o remount,ro $M; for i in $(seq 60); do umount $M && break; sleep 1; done 2> /dev/null
btrfs inspect dump-tree -t dev /dev/vda | grep -A1 'DEV_REPLACE 0' | tail -n 1
for d in /dev/vda /dev/vdc /dev/mapper/tgt; do btrfs device scan $d > /dev/null; done; mount -o commit=300 /dev/vda $M || exit 2
dmsetup suspend tgt --nolockfs; dmsetup load tgt --table "0 $n linear /dev/vdb 0"; dmsetup resume tgt
for i in $(seq 600); do btrfs replace status -1 $M | grep -q -E 'finished|canceled|failed' && break; sleep .2; done; btrfs replace status -1 $M
umount $M; btrfs device scan --forget; mount -o ro,degraded /dev/mapper/tgt $M || exit 1 # only the new disk is left
(cd $M; sha256sum --quiet -c /tmp/sums) > /tmp/diff 2>&1 || { echo "  $(grep -c FAILED /tmp/diff) of 150 files are damaged"; bad=1; }
exit $bad
