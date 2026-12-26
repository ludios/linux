# "btrfs: don't suspend a device replace that isn't running" (7.3). After a crash during a replace, a read-only mount must not leave the disks
# marked as frozen: they couldn't be mounted any more.
M=/mnt/test; for d in b c d; do echo "0 $(($(blockdev --getsz /dev/vd$d) - 2048)) linear /dev/vd$d 2048" | dmsetup create $d; done; x=/dev/mapper
all() { for d in b c d; do dmsetup table $d | sed "$1" | dmsetup load $d; dmsetup suspend --nolockfs $d; dmsetup resume $d; done; }; scan() { btrfs device scan --forget; for d in b c d; do btrfs device scan $x/$d > /dev/null; done; }
mkfs.btrfs -q -f -d raid1 -m raid1 $x/b $x/c; mount $x/b $M; head -c 1G /dev/urandom > $M/f; sync; sum=$(sha256sum < $M/f); echo 20M > /sys/fs/btrfs/*-*/devinfo/1/scrub_speed_max
btrfs replace start -K -f 1 $x/d $M; sleep 2; sync; btrfs replace status -1 $M | grep done || exit 2
all 's/^\(.*\) linear \(.*\)$/\1 flakey \2 0 3600 1 drop_writes/'; mount -o remount,ro $M; for i in $(seq 100); do umount $M 2> /dev/null && break; sleep .1; done; all 's/^\(.*\) flakey \([^ ]* [^ ]*\) .*$/\1 linear \2/' # a power failure
scan; mount -o ro $x/b $M || { echo "the read-only mount fails"; exit 1; }; btrfs replace status -1 $M; umount $M
mount $x/b $M || { echo "no mount after a read-only one"; exit 1; }; for i in $(seq 300); do btrfs replace status -1 $M | grep finished && break; sleep .2; done
[ "$(sha256sum < $M/f)" = "$sum" ] || { echo "wrong data"; exit 1; }; umount $M; dmesg | grep WARNING && exit 1; echo ok
