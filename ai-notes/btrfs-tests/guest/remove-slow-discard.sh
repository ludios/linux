# "btrfs: wait for IO in flight before freeing a removed device". fstrim waits 10 s for a discard on the device that is removed, and the removal must wait for it, too.
# May warn: the removal relocates a chunk that has reserved space
M=/mnt/test sz=$(blockdev --getsz /dev/vdc)
for d in a b; do dmsetup create $d --table "0 4194304 linear /dev/vd$d 0"; done; dmsetup create c --table "0 $sz linear /dev/vdc 0"
mkfs.btrfs -q -f -d single -m raid1 /dev/mapper/a /dev/mapper/b /dev/mapper/c; mount -o device=/dev/mapper/a,device=/dev/mapper/b,nodiscard /dev/mapper/c $M
for i in $(seq 40); do dd if=/dev/urandom of=$M/f$i bs=1M count=1 oflag=direct status=none; done; sync
logical=$(filefrag -v $M/f40 | awk '$1=="0:"{sub(/\.\./,"",$4); print $4*4096}'); phys=$(btrfs-map-logical -l "$logical" /dev/mapper/a | awk '/device .dev.(mapper.c|dm-2|vdc)/{print $6; exit}')
[ -n "$phys" ] || { echo "the file isn't on c"; exit 2; }
s=$((phys / 512 + 262144)) n=16384
dmsetup reload c --table "0 $s linear /dev/vdc 0
$s $n delay /dev/vdc $s 0 /dev/vdc $s 10000 /dev/vdc $s 0
$((s + n)) $((sz - s - n)) linear /dev/vdc $((s + n))"; dmsetup suspend --nolockfs c; dmsetup resume c
t=$SECONDS; fstrim $M & p=$!; sleep 2
btrfs device remove /dev/mapper/c $M; rc=$? took=$((SECONDS - t)); echo "remove: exit $rc after $took s"; wait $p; echo "fstrim: exit $? after $((SECONDS - t)) s"; [ $((SECONDS - t)) -ge 9 ] || exit 2; sleep 1
[ $rc = 0 ] && [ $took -ge 9 ] || { echo "the removal didn't wait"; exit 1; }; ! dmesg | grep -m1 -E "KASAN|BUG:"
