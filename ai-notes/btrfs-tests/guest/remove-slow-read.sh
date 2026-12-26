# "btrfs: wait for IO in flight before freeing a removed device". A read from the device that is removed takes 15 s and then fails. The removal must wait for it, but no commit may.
M=/mnt/test sz=$(blockdev --getsz /dev/vdc)
for d in a b; do dmsetup create $d --table "0 8388608 linear /dev/vd$d 0"; done; dmsetup create cerr --table "0 $sz linear /dev/vdc 0"; dmsetup create c --table "0 $sz linear /dev/mapper/cerr 0"
mkfs.btrfs -q -f -d raid1 -m raid1 /dev/mapper/a /dev/mapper/b /dev/mapper/c; mount -o device=/dev/mapper/a,device=/dev/mapper/b /dev/mapper/c $M
dd if=/dev/urandom of=$M/f bs=1M count=1 oflag=direct status=none; sync
logical=$(filefrag -v $M/f | awk '$1=="0:"{sub(/\.\./,"",$4); print $4*4096}'); read -r mirror phys < <(btrfs-map-logical -l "$logical" /dev/mapper/a | awk '/device .dev.(mapper.c|dm-3|vdc)/{print $2, $6; exit}')
[ -n "$phys" ] || { echo "the file isn't on c"; exit 2; }; s=$((phys / 512)) n=2048; echo "mirror $mirror at $phys"; echo 3 > /proc/sys/vm/drop_caches
dmsetup reload cerr --table "0 $s linear /dev/vdc 0
$s $n flakey /dev/vdc $s 0 3600 1 error_reads
$((s + n)) $((sz - s - n)) linear /dev/vdc $((s + n))"
dmsetup reload c --table "0 $s linear /dev/mapper/cerr 0
$s $n delay /dev/mapper/cerr $s 15000 /dev/mapper/cerr $s 0
$((s + n)) $((sz - s - n)) linear /dev/mapper/cerr $((s + n))"
for d in c cerr; do dmsetup suspend --nolockfs $d; done; for d in cerr c; do dmsetup resume $d; done
# a task reads from mirror (pid % 2) + 1
on_mirror() { local m=$1; shift; while :; do bash -c '[ $(($$ % 2 + 1)) = '"$m"' ] || exit 99; exec "$@"' _ "$@"; local rc=$?; [ $rc = 99 ] || return $rc; done; }
t=$SECONDS; on_mirror "$mirror" dd if=$M/f of=/dev/null bs=1M iflag=direct status=none & p=$!; sleep 1
(sleep 6; s=$SECONDS; btrfs filesystem sync $M; echo $((SECONDS - s)) > /tmp/sync) & q=$!
on_mirror $((3 - mirror)) btrfs device remove /dev/mapper/c $M; rc=$? took=$((SECONDS - t)); echo "remove: exit $rc after $took s"; wait $p; echo "read: exit $? after $((SECONDS - t)) s"; sleep 1
wait $q; read -r t < /tmp/sync; echo "a commit meanwhile: $t s"; [ "$t" -le 3 ] || exit 1
[ $rc = 0 ] && [ $took -ge 14 ] || { echo "the removal didn't wait"; exit 1; }; ! dmesg | grep -m1 -E "KASAN|BUG:"
