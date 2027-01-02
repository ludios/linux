# "btrfs: don't return from an fsync before another one has synced the log". When two tasks fsync a file, the second one must not return before the data is safe.
# The disk takes 1 s for each write, and then 4 s to read the checksum leaf that the completion of the write needs. So the second fsync finds that the data was
# written and logged, but not last_trans updated, while the first one still writes the log.
M=/mnt/test S=/mnt/scratch sz=$(blockdev --getsz /dev/vda); O=noatime,commit=300; t() { date +%s.%N; }
table() { echo "0 $sz delay /dev/vda 0 $1 /dev/vda 0 $2"; }; slow() { dmsetup suspend --nolockfs d && dmsetup load d --table "$(table $1 $2)" && dmsetup resume d; }
mkfs.btrfs -q -f -b 3G /dev/vda && dmsetup create d --table "$(table 0 0)" && mount -o $O /dev/mapper/d $M || exit 2
mkdir $M/nocsum; chattr +C $M/nocsum; head -c 100K /dev/zero > $M/f; head -c 1500M /dev/urandom > $M/big; sync; umount $M; mount -o $O /dev/mapper/d $M || exit 2
head -c 100K /dev/zero > $M/nocsum/g; xfs_io -c fsync $M/nocsum/g; cat $M/f > /dev/null       # reads all that an fsync needs, but not that checksum leaf
slow 4000 1000; s=$(t)
(xfs_io -c 'pwrite -q -S 120 0 100K' -c fsync $M/f || exit 2; echo "first fsync: until $(echo "$(t) - $s" | bc) s") & sleep 1.7
xfs_io -c fsync $M/f || exit 2; e=$(t); dd if=/dev/vda of=/dev/vdb bs=1M count=3072 iflag=direct oflag=direct status=none; echo "second fsync: until $(echo "$e - $s" | bc) s"
wait $! || exit 2; slow 0 0; umount $M; dmsetup remove d; btrfs device scan --forget; mount /dev/vdb $S || exit 1
head -c 100K /dev/zero | tr '\0' x | cmp - $S/f || { echo "  LOST: what the second fsync should have saved"; exit 1; }
umount $S; btrfs check /dev/vdb > /tmp/check 2>&1 || { cat /tmp/check; exit 1; }
