# "btrfs: don't count a removed device twice in rw_devices" (7.3). A disk of a raid1 drops out while it is being removed. Two good disks are left,
# so every chunk must still be raid1.
M=/mnt/test; mkfs.btrfs -q -f -d raid1 -m raid1 /dev/vd[abc] && mount /dev/vda $M && head -c 1500M /dev/urandom > $M/f && sync || exit 2
v=$(basename "$(readlink -f /sys/block/vdc/device)"); dmesg -C; btrfs device remove 3 $M & until dmesg | grep -q 'relocating block group'; do sleep 0.02; done
echo "$v" > /sys/bus/virtio/drivers/virtio_blk/unbind; kill -0 $! || { echo "the removal was too fast"; exit 2; }
wait; head -c 1200M /dev/urandom > $M/g; sync; btrfs filesystem df $M | grep -v Global | tee /tmp/df; ! grep single /tmp/df
