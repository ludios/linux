# "btrfs: zoned: don't resume a device replace". A replace that was interrupted by an unmount may not finish with most block groups uncopied.
# zone_max_active: 7.3 assumes a limit of 24 otherwise, and at the limit, a commit after a mount can abort with -EAGAIN (a known bug).
mount -t configfs configfs /sys/kernel/config
for n in a b; do
    d=/sys/kernel/config/nullb/$n; mkdir $d; cd $d || exit 2
    echo 1536 > size; echo 4096 > blocksize; echo 1 > zoned; echo 16 > zone_size; echo 16 > zone_nr_conv; echo 64 > zone_max_active; echo 1 > memory_backed; echo 2 > irqmode; echo 1000 > completion_nsec
    [ $n = b ] && echo 30 > mbps
    echo 1 > power
done
mkfs.btrfs -q -f -O zoned -m single -d single /dev/a; mount /dev/a /mnt/test || exit 2
for i in $(seq 12); do head -c 40M /dev/urandom > /mnt/test/f$i; done; sync; sum=$(cat /mnt/test/f* | md5sum)
btrfs replace start -f 1 /dev/b /mnt/test || exit 2; sleep 4
cd /; btrfs replace status -1 /mnt/test; mount -o remount,ro /mnt/test; for _ in $(seq 60); do umount /mnt/test && break; sleep 1; done 2> /dev/null; mount /dev/a /mnt/test || exit 2
for _ in $(seq 60); do btrfs replace status -1 /mnt/test | grep -q -E 'Started.*(finished|suspended|canceled)|Suspended|Finished|Cancel' && break; sleep 1; done
btrfs replace status -1 /mnt/test; btrfs filesystem show /mnt/test
echo 3 > /proc/sys/vm/drop_caches; [ "$(cat /mnt/test/f* | md5sum)" = "$sum" ] || { echo "data lost"; exit 1; }
for i in $(seq 13 16); do head -c 20M /dev/urandom > /mnt/test/f$i; sync -f /mnt/test || exit 1; done; sum=$(cat /mnt/test/f* | md5sum)
btrfs replace cancel /mnt/test || exit 1
blkzone reset /dev/b; echo 0 > /sys/kernel/config/nullb/b/mbps 2>/dev/null
btrfs replace start -B -f 1 /dev/b /mnt/test || exit 1
echo 3 > /proc/sys/vm/drop_caches; [ "$(cat /mnt/test/f* | md5sum)" = "$sum" ] || { echo "data lost after the second replace"; exit 1; }
btrfs filesystem show /mnt/test | grep -q /dev/b || exit 1
btrfs scrub start -B /mnt/test | tail -n4
