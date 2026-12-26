# btrfs: raid56: don't rebuild from too few sectors during a replace
. /out/raid56.lib
# during a replace, an RMW that finds two bad sectors in a column of a RAID5 must fail
mkfs.btrfs -q -f -b 3G -d raid5 -m raid1 /dev/vda /dev/vdb /dev/vdc 2>/dev/null; mount /dev/vda $M; head -c 1200M /dev/urandom > $M/big; sync
fallocate -l 1M $M/f; sync; L=$(logical $M/f); row $L 1; o=$((131072 - (L - C) % 131072)); echo "chunk $C, first full stripe in f at offset $o"
for x in $o $((o + 65536)); do dd if=/dev/urandom of=$M/f bs=4096 seek=$((x / 4096)) count=1 oflag=direct conv=notrunc status=none; done; sync; umount $M
corrupt $A $AP; corrupt $B $BP; devs /dev/vda /dev/vdb /dev/vdc; mount /dev/vda $M
dd if=$M/f bs=4096 skip=$((o / 4096)) count=1 iflag=direct of=/dev/null 2>/dev/null && { echo "BAD: the wrong sectors were corrupted"; bad=1; }
U=$(ls /sys/fs/btrfs | grep -- -); echo 30M > /sys/fs/btrfs/$U/devinfo/3/scrub_speed_max; btrfs replace start -K -f 3 /dev/vdd $M
for i in $(seq 100); do sleep 0.1; btrfs replace status -1 $M | grep "% done" && break; done
dd if=/dev/urandom of=$M/f bs=4096 seek=$((o / 4096 + 5)) count=1 oflag=direct conv=notrunc status=none; expect "exit code of the write" $? 1
btrfs replace status -1 $M | grep "% done" || { echo "BAD: the replace wasn't running"; bad=1; }
echo 0 > /sys/fs/btrfs/$U/devinfo/3/scrub_speed_max; for i in $(seq 100); do sleep 0.2; btrfs replace status -1 $M | grep -E "finished|cancel" && break; done
umount $M 2>/dev/null; exit $bad
