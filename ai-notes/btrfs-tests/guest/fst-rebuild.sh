# "btrfs: rebuild the free space tree in a single transaction". A rebuild that spans several commits (here: slow reads and commit=1) must
# not damage the free space tree. The disk is slow only for the rebuild.
D=/dev/vda M=/mnt/test; mkfs.btrfs -q -f -n 4k -d single -m single $D; mount $D $M
python3 -I - <<'P'
import os
for i in range(6000):
    with open(f"/mnt/test/s{i}", "wb") as f: f.write(b"x" * 5000)
os.sync()
for i in range(0, 6000, 2): os.unlink(f"/mnt/test/s{i}")  # leaves a long extent tree
P
umount $M; btrfs check $D > /dev/null 2>&1 || exit 2
dmsetup create slow --table "0 $(blockdev --getsz $D) delay $D 0 40 $D 0 0"; echo 3 > /proc/sys/vm/drop_caches
gen() { btrfs inspect-internal dump-super $D | awk '/^generation/ {print $2}'; }; a=$(gen); s=$(date +%s)
mount -o clear_cache,commit=1 /dev/mapper/slow $M || exit 1; echo "mounted in $(($(date +%s) - s)) s, $(($(gen) - a)) commits"
umount $M; dmsetup remove slow; btrfs check $D > /tmp/check 2>&1; rc=$?; tail -n 3 /tmp/check; exit $rc
