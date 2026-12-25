# "btrfs: take chunk_mutex to take a removed device off the alloc_list" (7.3). Unplugs disks of a raid1c4 while a chunk is allocated, which takes
# long here: the disks are slow, and the device tree isn't cached.
mount -t configfs configfs /sys/kernel/config; M=/mnt/test N=/sys/kernel/config/nullb
for i in {1..8}; do mkdir $N/n$i; echo $((64 << 20)) > $N/n$i/size; echo 1 > $N/n$i/memory_backed; echo 128 > $N/n$i/hw_queue_depth; echo 2 > $N/n$i/irqmode; echo 20000000 > $N/n$i/completion_nsec; echo 1 > $N/n$i/power; done
mkfs.btrfs -K -q -f -d raid1c4 -m raid1c4 /dev/n[1-8] && mount /dev/n1 $M || exit 2; A=$(echo /sys/fs/btrfs/*-*-*/allocation/data); echo $((256 << 20)) > "$A/chunk_size"
for i in {1..5000}; do echo 1 > "$A/force_chunk_alloc" || exit 2; done; sync; btrfs filesystem df $M | head -n 1
for i in 1 2 3; do
    echo 3 > /proc/sys/vm/drop_caches; s=$(date +%s%N); echo 1 > "$A/force_chunk_alloc"; e=$(( ($(date +%s%N) - s) / 1000000 )); sync; echo 3 > /proc/sys/vm/drop_caches
    echo 1 > "$A/force_chunk_alloc" & sleep "$(printf '%d.%03d' $((e * 7 / 10000)) $((e * 7 / 10 % 1000)))"; kill -0 $! && echo "allocating"; echo 0 > $N/n$i/power; sleep 1
    echo "unplugged n$i, an allocation takes $e ms: $(dmesg | grep -cE 'found more than|read-only device in alloc_list') warnings"
done
if dmesg | grep -E 'found more than|read-only device in alloc_list' | head -n 3 | grep .; then echo 1 > /out/exit-code; echo o > /proc/sysrq-trigger; sleep 9; fi
