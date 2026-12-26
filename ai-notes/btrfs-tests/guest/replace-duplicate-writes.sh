# "btrfs: don't finish a device replace whose target failed a write", for ordinary writes, which go to both devices. The target fails while the
# part of the disk that is already copied is overwritten, and works again before the replace ends.
M=/mnt/test S=4194304 # sectors in 2 GiB
table() { dmsetup suspend --nolockfs target; dmsetup reload target --table "$1"; dmsetup resume target; }
good="0 $S linear /dev/vdc 0"
dmsetup create source --table "0 $S delay /dev/vda 0 80 /dev/vda 0 0"; dmsetup create target --table "$good"
mkfs.btrfs -q -f -d single -m single /dev/mapper/source; mount /dev/mapper/source $M
touch $M/nocow; chattr +C $M/nocow; head -c 20M /dev/zero > $M/nocow; sync; head -c 700M /dev/urandom > $M/old; sync
btrfs replace start -B -f 1 /dev/mapper/target $M > /tmp/r 2>&1 & r=$!
pct() { btrfs replace status -1 $M | grep -oE '^[0-9.]+%' | tr -d %; }
while p=$(pct); kill -0 $r 2> /dev/null && awk "BEGIN {exit !(${p:-0} < 25)}"; do sleep 0.1; done
table "0 256 linear /dev/vdc 0
256 1048320 error
1048576 $((S - 1048576)) linear /dev/vdc 1048576"
python3 -I -c "
f = open('$M/nocow', 'r+b')
for i in range(20): f.write(b'N' * 1048576)
"; sync; table "$good"; echo "the target failed from $p% to $(pct)% of the copy"
wait $r; echo "replace: exit $?"; btrfs replace status -1 $M | tee /tmp/s; dev=$(btrfs filesystem show $M | grep -o '/dev/mapper/.*')
umount $M; btrfs device scan --forget; echo 3 > /proc/sys/vm/drop_caches; mount -o ro $dev $M || { echo "NOT MOUNTABLE from $dev"; exit 1; }
python3 -I -c "
d = open('$M/nocow', 'rb').read(); old = sum(d[i:i+4096] != b'N' * 4096 for i in range(0, len(d), 4096)); print(old, 'blocks have old content'); exit(old > 0)" || exit 1
! grep -q ' 0 write errs' /tmp/s || { echo 'no write failed'; exit 2; }
