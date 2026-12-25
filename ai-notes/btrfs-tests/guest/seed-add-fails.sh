# "btrfs: drop the chunk maps of a device that couldn't be added". Needs the debug kernel (KASAN). The disk that is added to a seed filesystem is too
# small for a system chunk after the metadata chunk; the unmount must not use the freed device.
M=/mnt/test; zgrep -q '^CONFIG_KASAN=y' /proc/config.gz || { echo "no KASAN: not tested"; exit 0; }
for mb in 8 24; do
    truncate -s 512M /tmp/seed; truncate -s ${mb}M /tmp/small; mkfs.btrfs -q -f /tmp/seed && btrfstune -f -S 1 /tmp/seed || exit 2; s=$(losetup -f --show /tmp/seed) t=$(losetup -f --show /tmp/small)
    mount -o ro "$s" $M || exit 2; btrfs device add -f "$t" $M && { echo "the disk was big enough"; exit 2; }; umount $M; losetup -D; rm /tmp/seed /tmp/small; btrfs device scan --forget
done; ! dmesg | grep KASAN
