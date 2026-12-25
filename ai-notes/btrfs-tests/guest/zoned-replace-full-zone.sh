# "btrfs: zoned: don't use the write pointer of a full zone". A replace must be able to copy a full zone whose last extents are free, also on a
# disk whose zones have less capacity than their size.
mount -t configfs configfs /sys/kernel/config; bad=0
for cap in 16 12; do
    for n in a b; do
        d=/sys/kernel/config/nullb/$n; mkdir $d; cd $d || exit 2
        echo 1536 > size; echo 4096 > blocksize; echo 1 > zoned; echo 16 > zone_size; echo $cap > zone_capacity; echo 16 > zone_nr_conv; echo 1 > memory_backed; echo 1 > power
    done; cd /
    mkfs.btrfs -q -f -O zoned -m single -d single /dev/a; mount /dev/a /mnt/test || exit 2
    for i in $(seq 36); do head -c $((cap * 3 / 4))M /dev/urandom > /mnt/test/f$i; sync; head -c $((cap / 4))M /dev/urandom > /mnt/test/g$i; sync; done; rm /mnt/test/g*; sync
    sum=$(cat /mnt/test/f* | md5sum); echo "capacity $cap of 16 MiB; $(blkzone report /dev/a | grep -c 'zcond:14') full zones"
    # The second replace has another case on 7.3: nothing has used a zone append on /dev/b yet, so the block layer reports its zones from its cache, without
    # a write pointer if they are full. Zoned hard disks have no native zone append, so it is always like this on them.
    for t in b a; do
        blkzone reset /dev/$t; btrfs replace start -B -K -f 1 /dev/$t /mnt/test || { echo "BAD: the replace to $t failed"; dmesg | tail -n3; bad=1; break; }
        umount /mnt/test; mount /dev/$t /mnt/test || exit 1
        [ "$(cat /mnt/test/f* | md5sum)" = "$sum" ] || { echo "BAD: data lost"; bad=1; }; btrfs scrub start -B /mnt/test | grep -E "Error summary: +no errors" || bad=1
    done
    head -c 40M /dev/urandom > /mnt/test/h; sync -f /mnt/test || bad=1; umount /mnt/test; btrfs device scan --forget; for n in a b; do echo 0 > /sys/kernel/config/nullb/$n/power; rmdir /sys/kernel/config/nullb/$n; done
done; dmesg | grep -E "KASAN|BUG:|WARNING:" && bad=1; exit $bad
