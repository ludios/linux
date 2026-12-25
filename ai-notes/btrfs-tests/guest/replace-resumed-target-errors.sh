# "btrfs: don't finish a device replace whose target failed a write" and "btrfs: don't warn if a resumed device replace fails": the replace is resumed after a
# remount, and the target fails writes only then. It must be cancelled, without a stack trace in the log, and the source must keep the filesystem.
# (With only one device, the filesystem couldn't be mounted while its replace is suspended.)
M=/mnt/test n=$(blockdev --getsz /dev/vda); t=$((n - 400 * 2048))
dmsetup create src --table "0 $n delay /dev/vda 0 40" && dmsetup create tgt --table "0 $n linear /dev/vdb 0" || exit 2
mkfs.btrfs -q -f -d single -m raid1 /dev/mapper/src /dev/vdc && mount -o nodiscard /dev/mapper/src $M && head -c 3000M /dev/urandom > $M/f && sync && s=$(md5sum < $M/f) || exit 2
btrfs replace start -r -f 1 /dev/mapper/tgt $M; sleep 3; btrfs replace status -1 $M
mount -o remount,ro $M; for i in $(seq 60); do umount $M && break; sleep 1; done 2> /dev/null; dmesg | grep -q suspending || exit 2
# From now on, everything on the target behind 1 GiB fails.
g=$((1 << 21)); echo "0 $g linear /dev/vdb 0
$g $((n - g)) error" > /tmp/t; dmsetup suspend --nolockfs tgt; dmsetup load tgt /tmp/t; dmsetup resume tgt
for d in src tgt ../vdc; do btrfs device scan /dev/mapper/$d; done > /dev/null; dmesg -C; mount -o nodiscard /dev/mapper/src $M || { dmesg | tail; exit 2; }
for i in $(seq 60); do btrfs replace status -1 $M | tee /tmp/s; grep -qE 'finished|canceled' /tmp/s && break; sleep 2; done
umount $M; dmesg | grep -E 'dev_replace|btrfs_scrub_dev|WARNING' | tail -n 8; r=0
grep -q finished /tmp/s && { echo "FAIL: the replace finished"; r=1; }; dmesg | grep -q WARNING: && { echo "FAIL: warning"; r=1; }
mount /dev/mapper/src $M && [ "$(md5sum < $M/f)" = "$s" ] || { echo "FAIL: the source has lost the file"; r=1; }; exit $r
