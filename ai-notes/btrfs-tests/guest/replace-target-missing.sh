# btrfs: start a device replace over if its target was missing
. /out/raid56.lib
# a filesystem is mounted and written to while the target of a suspended replace is gone, and mounted with the target later: nothing may be lost
for mode in "scanned:the target was scanned before it went" "unknown:the target isn't known, -o degraded"; do
    dmsetup create t --table "$(plain t /dev/vde)"
    mkfs.btrfs -q -f -b 3G -d raid0 -m raid1 /dev/vda /dev/vdb 2>/dev/null; mount -o nodatacow /dev/vda $M
    dd if=/dev/urandom of=$M/f bs=1M count=200 status=none; sync; head -c 1500M /dev/urandom > $M/big; sync
    # until the chunk of f, which starts at 9 %, has been copied
    speed 2 100M; btrfs replace start -K -f 2 /dev/mapper/t $M; for i in $(seq 300); do sleep 0.1; btrfs replace status -1 $M | awk '{exit !($1 + 0 >= 15)}' && break; done; speed 2 5M; running
    mount -o remount,ro $M; for i in $(seq 50); do umount $M 2>/dev/null && break; sleep 0.1; done; dmsetup remove t; opt=
    [ ${mode%%:*} = unknown ] && { devs /dev/vda /dev/vdb; opt="-o degraded"; }
    mount $opt /dev/vda $M || { echo "BAD: can't mount"; exit 1; }; dd if=/dev/urandom of=$M/f bs=1M count=200 conv=notrunc status=none; sync; sum=$(sha256sum < $M/f); umount $M
    dmsetup create t --table "$(plain t /dev/vde)"; devs /dev/vda /dev/vdb /dev/mapper/t; mount /dev/vda $M; speed 2 0; finished; umount $M; mount /dev/vda $M
    [ "$(sha256sum < $M/f)" = "$sum" ] && r=ok || { r=BAD bad=1; }; echo "$r: content of f, ${mode#*:}"
    umount $M; btrfs device scan --forget; dmsetup remove t; wipefs -qa /dev/vda /dev/vdb /dev/vde
done; exit $bad
