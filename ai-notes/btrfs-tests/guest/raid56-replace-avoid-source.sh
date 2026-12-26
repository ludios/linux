# btrfs: scrub: only avoid the source of a replace when P/Q are copied
. /out/raid56.lib
# replace -r of a disk with a wrong parity: the target must get the right one (4 disks, as the errors of 2 data stripes cancel each other out)
mkfs.btrfs -q -f -b 1G -d raid5 -m raid1 /dev/vda /dev/vdb /dev/vdc /dev/vdd 2>/dev/null; mount -o nodatasum /dev/vda $M; head -c 60M /dev/urandom > $M/f; sync; stripe $(logical $M/f) 5; umount $M
p=${D[3]: -1}; devid=$(($(printf %d "'$p") - 96)); good=$(sect ${D[3]} ${O[3]}); corrupt ${D[3]} ${O[3]}
devs /dev/vda /dev/vdb /dev/vdc /dev/vdd; mount /dev/vda $M; btrfs replace start -B -r -f $devid /dev/vde $M; expect "replace: exit code" $? 0
expect "parity on the target" "$(sect /dev/vde ${O[3]})" $good; umount $M; exit $bad
