# btrfs: scrub: go on after an unrepairable sector in a RAID56 full stripe
. /out/raid56.lib
# both data sectors of a column of a RAID5 are bad: a scrub of only the disk that has the parity must say so
mkfs.btrfs -q -f -b 1G -d raid5 -m raid1 /dev/vda /dev/vdb /dev/vdc 2>/dev/null; mount /dev/vda $M; head -c 60M /dev/urandom > $M/f; sync; stripe $(logical $M/f) 5; umount $M
for i in 0 1; do corrupt ${D[i]} ${O[i]}; done; devs /dev/vda /dev/vdb /dev/vdc; mount /dev/vda $M
btrfs scrub start -B -R ${D[2]} > /tmp/scrub 2>&1; r=$?; grep -E "Status|ERROR|_errors: [1-9]" /tmp/scrub; expect "exit code of the scrub" $r 3
expect "uncorrectable errors" "$(awk '$1=="uncorrectable_errors:"{print $2}' /tmp/scrub)" 1; umount $M; exit $bad
