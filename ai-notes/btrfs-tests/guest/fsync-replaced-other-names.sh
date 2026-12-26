# "btrfs: don't lose a replaced name of a file with other names". After a power failure, a name that was replaced must refer to the old or the new
# file, also if the old file has another name in the same directory, or gets one, and was logged because of a third one. The disk right after the fsync
# is what a power failure would leave.
M=/mnt/test S=/mnt/scratch bad=0
try() { # LABEL SECOND-NAME-OF-THE-OLD-FILE COMMANDS [WHAT-TO-FSYNC]
    wipefs -qa /dev/vda /dev/vdb; mkfs.btrfs -q -f -b 512M /dev/vda; mount -o commit=300 /dev/vda $M; cd $M; mkdir d e f s; echo old > d/a; ln d/a "$2"; sync
    eval "$3" && xfs_io -c fsync ${4:-f} || bad=1
    dd if=/dev/vda of=/dev/vdb bs=1M count=512 iflag=direct oflag=direct status=none; cd /; umount $M; btrfs device scan --forget; mount /dev/vdb $S || { echo "MOUNT FAILED"; exit 1; }
    echo "$1: d/a: $(cat $S/d/a 2>&1), f/c: $(cat $S/f/c 2>&1)"; [ -e $S/d/a ] && [ -e "$S/$2" ] && [ -e $S/f/c -o "$4" ] || { echo "  LOST"; bad=1; }
    umount $S; btrfs check /dev/vdb > /tmp/check 2>&1 || { echo "  BTRFS CHECK FAILED"; bad=1; }; btrfs device scan --forget
}
try "new file from another directory"    d/b 'echo new > s/t; ln d/b f/c; mv s/t d/a'
try "new file from the same directory"   d/b 'echo new > d/t; ln d/b f/c; mv d/t d/a'
try "third name after the rename"        d/b 'echo new > s/t; mv s/t d/a; ln d/b f/c'
try "second name after the rename"       e/z 'echo new > s/t; mv s/t d/a; ln e/z d/b; ln e/z f/c'
try "same directory, second name after"  e/z 'echo new > d/t; mv d/t d/a; ln e/z d/b; ln e/z f/c'
try "old file whose other name is taken" e/z 'echo new > s/t; mv s/t d/a; ln e/z d/b; mv e/z e/y; echo x > e/z' e/z
try "evicted after the rename"           d/b 'echo new > s/t; mv s/t d/a; ln d/b f/c; exec 5< f; echo 3 > /proc/sys/vm/drop_caches; exec 5<&-' # f stays: the fsync of a changed directory that is read again always commits
exit $bad
