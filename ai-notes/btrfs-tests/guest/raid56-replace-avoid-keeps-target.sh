# btrfs: raid56: don't overwrite what a replace has rebuilt on its target; btrfs: forget the cached RAID56 stripes when a replace finishes
. /out/raid56.lib
# The source of a "replace start -r" has wrong data without a checksum in sectors 0, 5 and 9 of a data stripe. The replace rebuilds them from the parity.
# Then a small write to sector 0 of another data stripe must leave them alone on the target, also if the filesystem was mounted again meanwhile.
# At last, a write to sector 9 there after the replace must compute the parity from what the target has, not from what the source had.
for again in "" "after another mount: "; do
    wipefs -qa /dev/vd[a-d]; btrfs device scan --forget
    mkfs.btrfs -q -f -b 3G -d raid5 -m raid1 /dev/vda /dev/vdb /dev/vdc 2>/dev/null; mount -o nodatacow /dev/vda $M
    head -c 200M /dev/urandom > $M/f; sync; head -c 1200M /dev/urandom > $M/big; sync
    L=$(logical $M/f); stripe $L 1; o=$((S - L)); src=${D[0]}; devid=$(($(printf %d "'${src: -1}") - 96)); echo "the source is $src, sector ${O[0]}"
    for i in 0 5 9; do good[i]=$(get $M/f $((o + i * 4096))); corrupt $src $((O[0] + i * 4096)); done
    # wait until the replace is behind the chunk of f: 3 GiB are 100 %, and it only counts whole chunks
    speed $devid 50M; btrfs replace start -r -K -f $devid /dev/vdd $M
    for i in $(seq 300); do sleep 0.1; btrfs replace status -1 $M | awk '{exit !($1 * 32212254 > '${O[0]}')}' && break; done; speed $devid 5M; running
    for i in 0 5 9; do expect "${again}sector $i on the target after the copy" "$(sect /dev/vdd $((O[0] + i * 4096)))" ${good[i]}; done
    if [ -n "$again" ]; then mount -o remount,ro $M; for i in $(seq 60); do umount $M && break; sleep 0.5; done 2>/dev/null; devs /dev/vd[a-d]; mount -o nodatacow /dev/vda $M; speed $devid 5M; fi
    put $M/f $((o + 65536)); running; speed $devid 0; finished
    put $M/f $((o + 65536 + 9 * 4096)); new=$(get $M/f $((o + 65536 + 9 * 4096)))
    for i in 0 5 9; do expect "${again}sector $i on the target after the write" "$(sect /dev/vdd $((O[0] + i * 4096)))" ${good[i]}; done
    echo 3 > /proc/sys/vm/drop_caches; for i in 0 5 9; do expect "${again}data in the file, sector $i" "$(get $M/f $((o + i * 4096)))" ${good[i]}; done
    umount $M; wipefs -qa ${D[1]} $src; left=(/dev/vd[a-d]); devs $(for d in "${left[@]}"; do [ $d = ${D[1]} ] || [ $d = $src ] || echo $d; done)
    mount -o ro,degraded /dev/vdd $M; expect "${again}what was written after the replace, without its disk" "$(get $M/f $((o + 65536 + 9 * 4096)))" $new; umount $M
done; exit $bad
