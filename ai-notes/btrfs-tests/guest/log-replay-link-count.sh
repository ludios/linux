# "btrfs: don't let a link count drop below 0 during log replay". A file loses several of its names, is fsynced, and the power fails. The log's link count
# doesn't have these names, but replay decremented it for each. Then the VFS counted a file as being removed for ever, and refused to remount read-only.
A=/mnt/test B=/mnt/scratch bad=0
names() { touch a; for i in b c d; do ln a $i; done; sync; }
fs() { xfs_io -c fsync "$1"; }
removed_after_fsync() { names; rm b; fs d; rm a c; fs d; }
replaced_after_fsync() { names; rm b; fs d; rm a c; touch a; fs a; fs d; }
last_name_replaced() { names; rm b; fs d; rm a c; fs d; mv d e; fs e; }
for t in removed_after_fsync replaced_after_fsync last_name_replaced; do
    wipefs -qa /dev/vda /dev/vdb; mkfs.btrfs -q -f -b 512M /dev/vda; mount -o commit=300 /dev/vda $A; cd $A; $t; cd /; want=$(ls $A)
    dd if=/dev/vda of=/dev/vdb bs=1M count=512 iflag=direct oflag=direct status=none; umount $A; btrfs device scan --forget
    btrfs inspect-internal dump-super /dev/vdb | grep -q '^log_root[^_].*[1-9]' || { echo "$t: no log, so nothing was tested"; bad=1; }
    dmesg -C; mount /dev/vdb $B || { echo "$t: MOUNT FAILED"; exit 1; }
    [ "$(ls $B)" = "$want" ] || { echo "$t: names" $(ls $B) "instead of" $want; bad=1; }
    for f in $B/*; do [ -d $f ] || [ "$(stat -c %h $f)" = "$(find $B -samefile $f | wc -l)" ] || { echo "$t: wrong link count of $f"; bad=1; }; done
    mount -o remount,ro $B || { echo "$t: READ-ONLY REMOUNT FAILED"; bad=1; }
    dmesg | grep WARNING && { echo "$t: KERNEL WARNING"; bad=1; }
    umount $B; btrfs check /dev/vdb > /tmp/check 2>&1 || { echo "$t: BTRFS CHECK FAILED"; bad=1; }; btrfs device scan --forget; echo "$t: done"
done
exit $bad
