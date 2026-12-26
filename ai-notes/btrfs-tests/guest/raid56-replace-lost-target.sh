# btrfs: raid56: don't write behind error_bitmap without a replace target (needs KASAN)
. /out/raid56.lib; zgrep -q '^CONFIG_KASAN=y' /proc/config.gz || { echo "needs KASAN"; exit 77; }
# a RAID5 of 4 disks is mounted while a replace is suspended and its target, which was scanned before, is gone; then the target comes back
dmsetup create t --table "$(plain t /dev/vde)"
mkfs.btrfs -q -f -b 3G -d raid5 -m raid1 /dev/vda /dev/vdb /dev/vdc /dev/vdd 2>/dev/null; mount -o nodatacow /dev/vda $M
dd if=/dev/urandom of=$M/f bs=1M count=200 status=none; sync; head -c 1500M /dev/urandom > $M/big; sync; L=$(logical $M/f); stripe $L 1; o=$((S - L)); for i in 0 1 2 3; do [ ${D[i]} = /dev/vdb ] && x=${O[i]}; done
# wait until the replace of the second disk is behind the chunk of f: 3 GiB are 100 %, and it only counts whole chunks
speed 2 100M; btrfs replace start -K -f 2 /dev/mapper/t $M
for i in $(seq 300); do sleep 0.1; btrfs replace status -1 $M | awk '{exit !($1 * 32212254 > '$x')}' && break; done; speed 2 5M; running
mount -o remount,ro $M; for i in $(seq 50); do umount $M 2>/dev/null && break; sleep 0.1; done; dmsetup remove t; mount /dev/vda $M || { echo "BAD: can't mount"; exit 1; }; btrfs replace status -1 $M
for i in $(seq 0 600); do put $M/f $((o + i * 65536)); done; sync; sum=$(sha256sum < $M/f); umount $M
expect "reports of KASAN" "$(dmesg | grep -c -E "KASAN|BUG:|WARNING:")" 0; dmesg | grep -A3 KASAN | head -4
dmsetup create t --table "$(plain t /dev/vde)"; devs /dev/vda /dev/vdb /dev/vdc /dev/vdd /dev/mapper/t; mount /dev/vda $M; speed 2 0; finished
umount $M; mount /dev/vda $M; [ "$(sha256sum < $M/f)" = "$sum" ] && echo "ok: f has the right data" || { echo "BAD: f has wrong data"; bad=1; }
umount $M; exit $bad
