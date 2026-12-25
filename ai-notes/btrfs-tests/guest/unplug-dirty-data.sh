# "btrfs: write dirty data back before a device that is needed goes away" (7.3). What was written before an orderly removal of a disk that the
# filesystem can't do without must be there when the disk is back.
M=/mnt/test V=/sys/bus/virtio/drivers/virtio_blk bad=0
t() { # DATA_PROFILE DISK...: removes the last disk
    local last=${!#} p=$1 v; shift; v=$(basename "$(readlink -f "/sys/block/$last/device")")
    mkfs.btrfs -q -f -d "$p" "${@/#//dev/}" && mount "/dev/$1" $M && head -c 50M /dev/urandom > $M/f && md5sum $M/f > /tmp/sum || exit 2
    echo "$v" > $V/unbind; umount $M; btrfs device scan --forget; echo "$v" > $V/bind; sleep 1; btrfs device scan > /dev/null
    mount "/dev/$(ls "/sys/bus/virtio/devices/$v/block")" $M && md5sum -c /tmp/sum || { echo "$p: DATA LOST"; bad=1; }; umount $M
}; t single vda; t raid0 vdb vdc; exit $bad
