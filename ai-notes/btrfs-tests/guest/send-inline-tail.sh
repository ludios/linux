# "btrfs: send: don't send a short inline extent as an encoded write". The zeroes between ram_bytes and the end of the block must arrive, too.
mkfs.btrfs -q -f /dev/vda && mkfs.btrfs -q -f /dev/vdb && mount -o compress=zstd /dev/vda /mnt/test && mount /dev/vdb /mnt/scratch || exit 2
btrfs -q subvolume create /mnt/test/v; yes P | head -c 16K > /mnt/test/v/f; btrfs -q subvolume snapshot -r /mnt/test/v /mnt/test/s0
python3 -Ic "import os; fd = os.open('/mnt/test/v/f', os.O_RDWR | os.O_TRUNC); os.write(fd, b'S' * 2048); os.posix_fallocate(fd, 0, 16384)"; btrfs -q subvolume snapshot -r /mnt/test/v /mnt/test/s1
btrfs send -q /mnt/test/s0 | btrfs receive -q /mnt/scratch && btrfs send -q --compressed-data -p /mnt/test/s0 /mnt/test/s1 | btrfs receive -q /mnt/scratch && cmp /mnt/test/s1/f /mnt/scratch/s1/f
