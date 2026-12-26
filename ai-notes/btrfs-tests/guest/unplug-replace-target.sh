# "btrfs: don't finish a device replace whose target was removed". The target is unplugged after the last write to it (the final commit is
# slow, and writes only to the other disk). The replace must fail, and the filesystem must mount from its two old disks.
M=/mnt/test; dmsetup create slow --table "0 $(blockdev --getsz /dev/vda) delay /dev/vda 0 0 /dev/vda 0 300"
mkfs.btrfs -q -f -d single -m single /dev/mapper/slow && mount -o noatime /dev/mapper/slow $M && btrfs device add -f /dev/vdb $M && head -c 200M /dev/urandom > $M/f && sync && md5sum $M/f > /tmp/sum || exit 2
btrfs device usage $M; btrfs replace start -B -f 2 /dev/vdc $M & n=-1
while m=$(awk '{print $7}' /sys/block/vdc/stat); (( m < 350000 || m != n )); do n=$m; sleep 0.1; done; btrfs replace status -1 $M
basename "$(readlink -f /sys/block/vdc/device)" > /sys/bus/virtio/drivers/virtio_blk/unbind
wait; btrfs replace status -1 $M | tee /tmp/status; umount $M; btrfs device scan --forget; btrfs device scan /dev/vdb
mount /dev/mapper/slow $M && md5sum -c /tmp/sum && ! grep finished /tmp/status || exit 1
