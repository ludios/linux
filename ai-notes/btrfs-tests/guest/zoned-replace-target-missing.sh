# "btrfs: zoned: don't reset zones of a missing replace target". The target of a suspended replace has gone, and the filesystem is mounted with
# -o degraded. Removing block groups (by the cleaner or a balance) resets zones, and must do so on the source only.
mount -t configfs configfs /sys/kernel/config
for n in a b; do
    d=/sys/kernel/config/nullb/$n; mkdir $d; cd $d || exit 2
    echo 1536 > size; echo 4096 > blocksize; echo 1 > zoned; echo 16 > zone_size; echo 16 > zone_nr_conv; echo 64 > zone_max_active; echo 1 > memory_backed; echo 2 > irqmode; echo 1000 > completion_nsec
    [ $n = b ] && echo 30 > mbps
    echo 1 > power
done; cd /
mkfs.btrfs -q -f -O zoned -m single -d single /dev/a; mount /dev/a /mnt/test || exit 2
for i in $(seq 10); do head -c 48M /dev/urandom > /mnt/test/f$i; sync; done
btrfs replace start -f 1 /dev/b /mnt/test || exit 2; sleep 4
btrfs replace status -1 /mnt/test; mount -o remount,ro /mnt/test; for _ in $(seq 60); do umount /mnt/test && break; sleep 1; done 2> /dev/null
btrfs device scan --forget; echo 0 > /sys/kernel/config/nullb/b/power
mount -o degraded,commit=1 /dev/a /mnt/test || exit 2; btrfs replace status -1 /mnt/test | grep -q suspended || { echo "the replace isn't suspended"; exit 2; }
used() { btrfs filesystem usage -b /mnt/test | awk '/Device allocated:/ { print $3 }'; }; before=$(used)
rm /mnt/test/f{1..8}; for _ in $(seq 5); do touch /mnt/test/f10; sync -f /mnt/test; sleep 1; done; btrfs balance start -dusage=5 /mnt/test; sync -f /mnt/test; after=$(used); echo "allocated: $before, then $after"
[ "$after" -lt "$before" ] || { echo "no block group was removed"; exit 2; }
btrfs replace cancel /mnt/test || exit 1; echo x > /mnt/test/x; sync -f /mnt/test || exit 1; sum=$(cat /mnt/test/* | md5sum); umount /mnt/test; mount /dev/a /mnt/test || exit 1
[ "$(cat /mnt/test/* | md5sum)" = "$sum" ] || { echo "data lost"; exit 1; }
dmesg | grep -E "KASAN|BUG:|WARNING:|aborted" && exit 1; exit 0
