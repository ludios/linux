# "btrfs: check all names of a ref item for conflicting inodes when logging". An fsync of a file that took over the names of several
# renamed files must log all of those, else log replay deletes them. The disk right after the fsync is what a power failure would leave.
M=/mnt/test S=/mnt/scratch bad=0
fresh() { echo "$1"; umount $S $M 2>/dev/null; btrfs device scan --forget; wipefs -qa /dev/vda /dev/vdb; mkfs.btrfs -q -f -b 512M /dev/vda; mount -o commit=300 /dev/vda $M; mkdir $M/d; }
crash() { dd if=/dev/vda of=/dev/vdb bs=1M count=512 iflag=direct oflag=direct status=none; umount $M; btrfs device scan --forget; mount /dev/vdb $S || { echo "  MOUNT FAILED"; bad=1; }; }
expect() { for f in "$@"; do [ -e $S/d/$f ] || { echo "  LOST: $f"; bad=1; }; done; umount $S; btrfs check /dev/vdb > /tmp/check 2>&1 || { echo "  BTRFS CHECK FAILED"; bad=1; }; }
fresh "two renamed files, both old names reused as links of one new file"; echo B > $M/d/b; echo E > $M/d/e; sync
mv $M/d/b $M/d/b2; mv $M/d/e $M/d/e2; echo new > $M/d/b; ln $M/d/b $M/d/e; xfs_io -c fsync $M/d/b; crash; expect b b2 e e2
fresh "the same with directories that hold files"; mkdir $M/d/b $M/d/e; echo 1 > $M/d/b/one; echo 2 > $M/d/e/two; sync
mv $M/d/b $M/d/b2; mv $M/d/e $M/d/e2; echo new > $M/d/b; ln $M/d/b $M/d/e; xfs_io -c fsync $M/d/b; crash; expect b2/one e2/two
fresh "first name unchanged, second name taken from another file"; echo A > $M/d/a; ln $M/d/a $M/d/z; echo B > $M/d/b; sync
mv $M/d/b $M/d/c; mv $M/d/z $M/d/b; touch $M/d/a; xfs_io -c fsync $M/d/a; crash; expect a b c
fresh "14 conflicting files, more than the limit of 10"; for i in $(seq 14); do echo $i > $M/d/f$i; done; sync
for i in $(seq 14); do mv $M/d/f$i $M/d/g$i; done; echo new > $M/d/f1; for i in $(seq 2 14); do ln $M/d/f1 $M/d/f$i; done
xfs_io -c fsync $M/d/f1; crash; expect $(for i in $(seq 14); do echo f$i g$i; done)
fresh "names in extended refs"; n() { printf 'n%0240d' $1; }; echo B > $M/d/b; echo E > $M/d/e; sync
mv $M/d/b $M/d/b2; mv $M/d/e $M/d/e2; echo new > $M/d/$(n 0); for i in $(seq 80); do ln $M/d/$(n 0) $M/d/$(n $i); done; ln $M/d/$(n 0) $M/d/b; ln $M/d/$(n 0) $M/d/e
xfs_io -c fsync $M/d/b; crash; expect b b2 e e2
exit $bad
