# btrfs: scrub: don't write P/Q in a read-only scrub
. /out/raid56.lib
raid5file 2M; row $L 1; right=$(sect $P $PP); corrupt $P $PP; wrong=$(sect $P $PP); devs /dev/vda /dev/vdb /dev/vdc; mount -o ro /dev/vda $M
for d in a b c; do blockdev --setro /dev/vd$d; done
btrfs scrub start -B -r -R $M > /tmp/scrub; expect "exit code of scrub -r" $? 0; for d in a b c; do blockdev --setrw /dev/vd$d; done
expect "wrong parity after scrub -r" "$(sect $P $PP)" "$wrong"; umount $M; mount /dev/vda $M
btrfs scrub start -B -R $M > /tmp/scrub; expect "parity after a scrub" "$(sect $P $PP)" "$right"
umount $M 2>/dev/null; exit $bad
