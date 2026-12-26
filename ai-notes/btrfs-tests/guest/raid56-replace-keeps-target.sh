# btrfs: raid56: write the whole data stripe to the target of a replace (passes without it; it fails if that is also done where the replace has copied already)
. /out/raid56.lib
# a write that only fails on the source of a replace, and one next to it later: after the replace, the file must have the data of the first one
for d in a b c; do dmsetup create $d --table "$(plain $d /dev/vd$d)"; done
mkfs.btrfs -q -f -b 3G -d raid5 -m raid1 /dev/mapper/a /dev/mapper/b /dev/mapper/c 2>/dev/null; mount -o nodatacow /dev/mapper/a $M
dd if=/dev/urandom of=$M/f bs=1M count=200 status=none; sync; head -c 1200M /dev/urandom > $M/big; sync
L=$(logical $M/f); DEV=/dev/mapper/a stripe $L 1; o=$((S - L)); src=${D[0]: -1}; devid=$(($(printf %d "'$src") - 96)); echo "the source is $src, sector ${O[0]}"
# wait until the replace is behind the chunk of f: 3 GiB are 100 %, and it only counts whole chunks
speed $devid 50M; btrfs replace start -K -f $devid /dev/vdd $M
for i in $(seq 300); do sleep 0.1; btrfs replace status -1 $M | awk '{exit !($1 * 32212254 > '${O[0]}')}' && break; done; speed $devid 5M; running
old=$(get $M/f $o); table $src ${D[0]} ${O[0]} error_writes | swap $src; put $M/f $o; expect "a write that fails on one disk: exit code" $? 0; plain $src ${D[0]} | swap $src
new=$(sect /dev/vdd ${O[0]}); [ $new != $old ] || { echo "BAD: the first write didn't reach the target"; bad=1; }
expect "sector on the source" "$(sect ${D[0]} ${O[0]})" $old
for i in $(seq 1200); do put $M/f $((o + 131072 * (i + 10))); done # throw the full stripe out of the stripe cache
put $M/f $((o + 65536 + 8192)); running; speed $devid 0; finished
expect "sector on the target" "$(sect /dev/vdd ${O[0]})" $new; echo 3 > /proc/sys/vm/drop_caches; expect "data in the file" "$(get $M/f $o)" $new
umount $M; exit $bad
