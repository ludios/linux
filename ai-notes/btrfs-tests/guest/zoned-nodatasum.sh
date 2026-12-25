# "btrfs: zoned: free the dummy checksums of a split off ordered extent". Files written in parallel with nodatasum must have no checksums, and scrub must like them.
mount -t configfs configfs /sys/kernel/config; d=/sys/kernel/config/nullb/n; mkdir $d; cd $d || exit 2
echo 3584 > size; echo 4096 > blocksize; echo 1 > zoned; echo 64 > zone_size; echo 1 > memory_backed; echo 128 > hw_queue_depth; echo 2 > irqmode; echo 200000 > completion_nsec; echo 1 > power
mkfs.btrfs -q -f -O zoned -m single /dev/n; mount -o nodatasum /dev/n /mnt/test; cd /mnt/test || exit 2
for w in 1 2 3 4 5 6; do dd if=/dev/zero of=$w bs=4M count=8 oflag=direct status=none || touch /tmp/failed & done; wait; sync; [ ! -e /tmp/failed ] || exit 1
n=$(btrfs inspect-internal dump-tree -t csum /dev/n | grep -c 'EXTENT_CSUM EXTENT_CSUM'); echo "$n checksum items"
btrfs scrub start -B /mnt/test | grep -E 'Error'; (( n == 0 ))
