# btrfs: scrub: go on after an unrepairable sector in a RAID56 full stripe
. /out/raid56.lib
# the first sector of both data stripes of a full stripe is bad, and behind it there are errors that can be repaired
raid5file 60M; row $L 1; corrupt $A $AP; corrupt $B $BP; echo "beyond repair: $A $AP, $B $BP; parity on $P"; dead="$A $B"; pdev=$P
row $L 90; corrupt $A $AP; a=$A ap=$AP; row $L 91; corrupt $B $BP; b=$B bp=$BP; row $L 93; corrupt $P $PP; p=$P pp=$PP; s=$(sect $p $pp)
devs /dev/vda /dev/vdb /dev/vdc; mount /dev/vda $M; sa=$(sect $a $ap) sb=$(sect $b $bp)
btrfs scrub start -B -R $pdev > /tmp/scrub 2>&1; expect "aborted scrubs of the device with the parity" "$(grep -c -E "aborted|ERROR: scrubbing" /tmp/scrub)" 0
for d in /dev/vda /dev/vdb /dev/vdc; do btrfs scrub start -B -R $d > /tmp/scrub 2>&1; echo "$d: $(grep -E 'Status|uncorrectable' /tmp/scrub | xargs)"; done
for x in "$a $ap $sa" "$b $bp $sb" "$p $pp $s"; do set -- $x; [ "$(sect $1 $2)" != $3 ] || { echo "BAD: $1 $2 behind it isn't repaired"; bad=1; }; done
# replacing any of the disks must work, too; first the one that has the parity
btrfs replace start -B -f $pdev /dev/vdd $M; expect "replace: exit code" $? 0
btrfs replace status -1 $M; expect "uncorrectable errors of the replace" "$(btrfs replace status -1 $M | grep -o '[0-9]* uncorr' | cut -d' ' -f1)" 1
read -r d _ <<< "$dead"; btrfs replace start -B -f $d /dev/vde $M; expect "replace of a disk with a bad sector: exit code" $? 0
btrfs replace status -1 $M; expect "uncorrectable errors of the replace" "$(btrfs replace status -1 $M | grep -o '[0-9]* uncorr' | cut -d' ' -f1)" 1
btrfs scrub start -B -R $M > /tmp/scrub 2>&1; grep -E "_errors: [1-9]" /tmp/scrub
umount $M 2>/dev/null; exit $bad
