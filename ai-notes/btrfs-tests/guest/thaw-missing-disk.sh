# "btrfs: don't check the super blocks of missing devices at thaw time" (6.18: "... of lost disks ..."). A raid1 that lost a disk must stay writeable after a freeze.
M=/mnt/test; mkfs.btrfs -q -f -d raid1 -m raid1 /dev/vda /dev/vdb && mount /dev/vda $M || exit 2
basename "$(readlink -f /sys/block/vdb/device)" > /sys/bus/virtio/drivers/virtio_blk/unbind; echo a > $M/a && sync -f $M || exit 2
fsfreeze -f $M; fsfreeze -u $M; echo b > $M/b && sync -f $M; rc=$?; dmesg | grep BTRFS | tail -n 3; exit $rc
