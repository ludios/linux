# "btrfs: scrub: do not mix up missing devices during replace". Two disks of a RAID6 are missing and replaced one after the other: the
# target of one must not get the data of the other.
M=/mnt/test; mkfs.btrfs -q -f -b 2G -d raid6 -m raid1c3 /dev/vda /dev/vdb /dev/vdc /dev/vdd 2> /dev/null; mount -o nodatasum /dev/vda $M || exit 2
head -c 64M /dev/urandom > $M/f; sync; sum=$(sha256sum < $M/f); umount $M; wipefs -qa /dev/vdb /dev/vdc; btrfs device scan --forget; btrfs device scan /dev/vda > /dev/null; btrfs device scan /dev/vdd > /dev/null
mount -o degraded,nodatasum /dev/vda $M || exit 2; [ "$(sha256sum < $M/f)" = "$sum" ] || { echo "wrong data before the replace"; exit 2; }
btrfs replace start -B -K -f 2 /dev/vde $M || exit 1; btrfs replace start -B -K -f 3 /dev/vdf $M || exit 1
echo 3 > /proc/sys/vm/drop_caches; [ "$(sha256sum < $M/f)" = "$sum" ] && echo ok || { echo "wrong data"; exit 1; }; umount $M
