# btrfs: raid56: don't rebuild from too few sectors during a replace
. /out/raid56.lib
# a write to a RAID5 that fails on two of the disks must return an error, also while the third one is being replaced
for d in a b c; do dmsetup create $d --table "$(plain $d /dev/vd$d)"; done
mkfs.btrfs -q -f -b 3G -d raid5 -m raid1 /dev/mapper/a /dev/mapper/b /dev/mapper/c 2>/dev/null; mount /dev/mapper/a $M; head -c 1200M /dev/urandom > $M/big; sync
fallocate -l 1M $M/f; sync; L=$(logical $M/f); DEV=/dev/mapper/a stripe $L 1; o=$((S - L))
src=${D[1]: -1}; devid=$(($(printf %d "'$src") - 96)) # the disk of data stripe 1, which isn't written
try() { # BLOCK TEXT
    for i in 0 2; do table ${D[i]: -1} ${D[i]} $((O[i] + $1 * 4096)) error_writes | swap ${D[i]: -1}; done
    put $M/f $((o + $1 * 4096)); expect "$2: exit code of the write" $? 1
    for i in 0 2; do plain ${D[i]: -1} ${D[i]} | swap ${D[i]: -1}; done
}
try 0 "without a replace" 2>&1
speed $devid 30M; btrfs replace start -K -f $devid /dev/vdd $M; for i in $(seq 100); do sleep 0.1; btrfs replace status -1 $M | grep -v "^0.0%" | grep "% done" && break; done # not at 0.0%: a commit before the copy of a chunk would fail, too
try 1 "with a replace" 2>&1; running
speed $devid 0; finished; umount $M; exit $bad
