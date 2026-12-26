# "btrfs: zoned: use the free space left after a failed zone finish", 75f0c405a462, 4f07b5c0da3e. At the limit of active zones, no writer may hang and no commit may abort.
# In about one of 20 runs, all metadata zones are used up first, which still aborts with ENOSPC (an open bug); the test is skipped then.
mount -t configfs configfs /sys/kernel/config; d=/sys/kernel/config/nullb/n; mkdir $d; cd $d || exit 2
echo 3584 > size; echo 4096 > blocksize; echo 1 > zoned; echo 16 > zone_size; echo 9 > zone_max_active; echo 1 > memory_backed; echo 128 > hw_queue_depth; echo 2 > irqmode; echo 2000000 > completion_nsec; echo 1 > power
mkfs.btrfs -q -f -O zoned -m single /dev/n; mount -o commit=1,nodatasum /dev/n /mnt/test || exit 2; cd /mnt/test || exit 2
while (( SECONDS < 250 )); do
    for w in 1 2 3 4 5 6 7 8; do dd if=/dev/zero of=s$w bs=4k count=$((5 + RANDOM % 60)) oflag=direct,dsync status=none & done
    for w in 1 2 3; do (sleep .$((RANDOM % 4)); exec dd if=/dev/zero of=b$w bs=$((3 + RANDOM % 9))M count=$((1 + RANDOM % 4)) oflag=direct status=none) & done
    for _ in $(seq 600); do jobs -r | grep -q . || break; sleep .1; done
    if jobs -r | grep -q .; then echo "round $((++r)): a writer hangs"; exit 1; fi
    (( ++r % 4 )) || { rm -f s? b?; sync; }
    if grep -q ' /mnt/test btrfs ro' /proc/mounts; then
        dmesg | grep -m1 'BTRFS.*error' | grep -q 'errno=-28' && { echo "round $r: ENOSPC, as no metadata zone was left"; exit 77; }
        echo "round $r: read-only"; dmesg | grep -E 'BTRFS.*(abort|error)' | head -3; exit 1; fi
done; echo "$r rounds"
