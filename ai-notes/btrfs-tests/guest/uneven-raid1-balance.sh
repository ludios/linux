# "btrfs: use per-profile available space in calc_available_free_space()". raid1 on a small and a big device, with the small one fully
# allocated, so that no chunk can be added. Scrubs and balances while files are written must not abort a transaction.
M=/mnt/test; for d in a:700 b:3000; do dmsetup create ${d%:*} --table "0 $((${d#*:} * 2048)) linear /dev/vd${d%:*} 2048" || exit 2; done
for how in 'scrub start -B' 'balance start -f -musage=50'; do
    mkfs.btrfs -q -f -d raid1 -m raid1 /dev/mapper/a /dev/mapper/b && mount /dev/mapper/a $M || exit 2
    for i in {1..60}; do fallocate -l 16M $M/fill$i 2> /dev/null || break; done; sync -f $M
    btrfs device usage -b $M | awk '/Unallocated/ { u[n++] = $2 } END { print "unallocated:", u[0], u[1]; exit !(u[0] < 16777216 && u[1] > 1e9) }' || exit 2
    (for ((k = 1; k < 4000; k++)); do
        [ -e /tmp/stop ] && break; d=$M/d$((k % 8)); mkdir -p $d; for j in {1..9}; do echo $k > $d/f$k.$j; done; ((k % 20)) || { sync -f $M; rm -f $d/*; }
    done 2> /dev/null) &
    end=$((SECONDS + 12)) n=0; while ((SECONDS < end)) && ! grep -q " $M btrfs ro" /proc/mounts; do btrfs $how $M > /dev/null 2>&1; n=$((n + 1)); done
    touch /tmp/stop; wait; rm /tmp/stop; echo "btrfs $how: $n times"
    grep -q " $M btrfs ro" /proc/mounts && { echo 'FAILED: the filesystem is read-only now'; dmesg | grep -E 'aborted|space_info METADATA'; bad=1; }
    umount $M; btrfs check /dev/mapper/a > /tmp/check 2>&1 || { cat /tmp/check; bad=1; }; dmesg -C
done; exit ${bad:-0}
