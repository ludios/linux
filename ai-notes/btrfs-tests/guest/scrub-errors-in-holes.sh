# btrfs: scrub: don't count errors in sectors without an extent
. /out/raid56.lib
dust d1 /dev/vda; mkfs.btrfs -q -f -b 1G -d raid1 -m raid1 /dev/mapper/d1 /dev/vdb; mount /dev/mapper/d1 $M
head -c 4096 /dev/urandom > $M/f; sync; L=$(logical $M/f); umount $M
x=$(btrfs-map-logical -l "$L" -b 4096 /dev/mapper/d1 | awk '/device .dev.(mapper.d1|dm-0|vda)/{print $6; exit}'); echo "logical $L physical $x"; [ -n "$x" ] || exit 2
dmsetup message d1 0 addbadblock $((x / 4096)); dmsetup message d1 0 enable; blockdev --flushbufs /dev/mapper/d1; devs /dev/mapper/d1 /dev/vdb; mount /dev/mapper/d1 $M
btrfs scrub start -B -R $M > /tmp/scrub; expect "exit code of the scrub" $? 0; grep -E "_errors: [1-9]" /tmp/scrub
expect "read errors" "$(field read_errors)" 1; expect corrected "$(field corrected_errors)" 1; expect uncorrectable "$(field uncorrectable_errors)" 0
umount $M 2>/dev/null; exit $bad
