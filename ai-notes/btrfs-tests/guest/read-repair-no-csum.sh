# btrfs: fix NULL end_io call when submitting a repair read fails
# The checksum tree can't be read anymore when a read finds a bad data block and looks for another copy: the read must fail, and nothing else.
M=/mnt/test; bad=0; n=$(blockdev --getsz /dev/vda)
for d in a b c; do dmsetup create dust$d --table "0 $n dust /dev/vd$d 0 4096"; dmsetup create $d --table "0 $n linear /dev/mapper/dust$d 0"; done
mkfs.btrfs -q -f -d raid1c3 -m raid1c3 /dev/mapper/a /dev/mapper/b /dev/mapper/c; mount /dev/mapper/a $M; head -c 400M /dev/urandom > $M/f; sync
L=$(filefrag -v $M/f | awk '$1=="0:"{print $4*4096}'); btrfs-map-logical -l $L /dev/mapper/a | tee /tmp/map; umount $M
# the first block of the file is bad on all disks, and reads of it take 3 seconds; the leaves of the checksum tree can be read until "dmsetup message ... enable"
leaves=$(btrfs inspect-internal dump-tree -t csum /dev/mapper/a | awk '/^leaf/{print $2}' | sort -u); echo "$(wc -w <<< "$leaves") leaves"; [ $(wc -w <<< "$leaves") -gt 9 ] || bad=1
for l in $leaves; do btrfs-map-logical -l $l /dev/mapper/a; done | sed -n 's/.*physical \([0-9]*\) device \(.*\)/\1 \2/p' > /tmp/leaves; echo "$(wc -l < /tmp/leaves) copies"
while read -r p dev; do for i in 0 1 2 3; do dmsetup message dust${dev: -1} 0 addbadblock $((p / 4096 + i)); done; done < /tmp/leaves > /dev/null
while read -r p dev; do
    d=${dev: -1}; s=$((p / 512)); dd if=/dev/urandom of=/dev/mapper/$d bs=4096 seek=$((p / 4096)) count=1 oflag=direct conv=notrunc status=none
    dmsetup suspend $d; dmsetup reload $d --table "0 $s linear /dev/mapper/dust$d 0
$s 8 delay /dev/mapper/dust$d $s 3000
$((s + 8)) $((n - s - 8)) linear /dev/mapper/dust$d $((s + 8))"; dmsetup resume $d
done < <(sed -n 's/.*physical \([0-9]*\) device \(.*\)/\1 \2/p' /tmp/map)
mount /dev/mapper/a $M || exit 1; dd if=$M/f of=/dev/null bs=4096 count=1 iflag=direct 2>/tmp/err & rd=$!
sleep 1.5; kill -0 $rd || { echo "BAD: the read is over already"; bad=1; }
echo 3 > /proc/sys/vm/drop_caches; for d in a b c; do dmsetup message dust$d 0 enable; done
wait $rd && { echo "BAD: the read succeeded"; bad=1; }; cat /tmp/err; for d in a b c; do dmsetup message dust$d 0 disable; done
# if the failed reads had given back a reference too many, or too few, then a replace would wait for ever or WARN
timeout 100 btrfs replace start -B -f 1 /dev/vdd $M || { echo "BAD: replace: $?"; bad=1; }
echo 3 > /proc/sys/vm/drop_caches; n=$(dd if=$M/f bs=4096 skip=1 iflag=direct status=none | wc -c); [ $n = 419426304 ] || { echo "BAD: only $n bytes of the rest can be read"; bad=1; }; umount $M || bad=1; exit $bad
