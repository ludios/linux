# btrfs: scrub: leave data stripe repairs to their own device's scrub
. /out/raid56.lib
raid5file 2M; silent=0
for i in $(seq 24); do
    row $L $((1 + i % 6)); [ $((i % 2)) = 0 ] && d=$A x=$AP || d=$B x=$BP; x=$((x + 4096 * (i % 16))); corrupt $d $x
    devs /dev/vda /dev/vdb /dev/vdc; mount /dev/vda $M; s=$(sect $d $x); btrfs device stats -z $M > /dev/null
    btrfs scrub start -B -R $M > /tmp/scrub 2>&1; [ "$(sect $d $x)" != $s ] || { echo "BAD: not repaired"; bad=1; }
    r="$(field csum_errors) $(field corrected_errors) $(field uncorrectable_errors) $(btrfs device stats $d | awk '/corruption/{print $2}')"
    [ "$r" = "1 1 0 1" ] || { ((silent++)); echo "round $i: csum, corrected and uncorrectable errors, and device statistics: $r"; }; umount $M
done
expect "repairs that weren't reported once" $silent 0
# all sectors of a missing device have to be rebuilt to check the parity: that's no error
wipefs -qa /dev/vdb; devs /dev/vda /dev/vdc; mount -o degraded /dev/vda $M; btrfs scrub start -B -R $M > /tmp/scrub 2>&1; expect "errors reported with a missing device" "$(grep -c '_errors: [1-9]' /tmp/scrub)" 0
umount $M 2>/dev/null; exit $bad
