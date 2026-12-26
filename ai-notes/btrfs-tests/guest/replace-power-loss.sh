# "btrfs: wipe the source of a device replace after the commit". Copies both disks as soon as the super block of the source is wiped, which is
# what a power failure would leave. The filesystem must mount from the copies. An old super block on the source must not matter, either.
M=/mnt/test sz=$(blockdev --getsz /dev/vdb) bad=0; dmsetup create tgt --table "0 $sz linear /dev/vdb 0"
magic() { [ "$(dd if=/dev/vda bs=4096 skip=16 count=1 iflag=direct status=none | tail -c +65 | head -c 8)" = _BHRfS_M ]; }
copy() { dd if="$1" of="$2" bs=1M count=1024 iflag=direct oflag=direct status=none; }
try() { btrfs device scan --forget; for d; do btrfs device scan "$d" > /dev/null; done; mount -o ro /dev/vdd $M 2> /tmp/err || mount -o ro /dev/vdc $M 2>> /tmp/err || { cat /tmp/err; return 1; }
    [ "$(sha256sum < $M/f)" = "$sum" ]; rc=$?; umount $M; return $rc; }
mkfs.btrfs -q -f -b 1G -d single -m single /dev/vda; mount /dev/vda $M; head -c 100M /dev/urandom > $M/f; sync; sum=$(sha256sum < $M/f); copy /dev/vda /dev/vde
dmsetup reload tgt --table "0 $sz delay /dev/vdb 0 0 /dev/vdb 0 200"; dmsetup suspend --nolockfs tgt; dmsetup resume tgt
btrfs replace start -B -f 1 /dev/mapper/tgt $M & p=$!
while magic; do kill -0 $p 2> /dev/null || { echo "never wiped"; exit 2; }; done
dmsetup suspend --nolockfs --noflush tgt; copy /dev/vda /dev/vdc; copy /dev/vdb /dev/vdd; dmsetup resume tgt; wait $p; echo "replace: exit $?"; umount $M
try /dev/vdc /dev/vdd || { echo "after a power failure, the filesystem doesn't mount"; bad=1; }
copy /dev/vde /dev/vdc; copy /dev/vdb /dev/vdd; for o in "/dev/vdc /dev/vdd" "/dev/vdd /dev/vdc"; do try $o || { echo "scanned $o: doesn't mount"; bad=1; }; done; exit $bad
