# "btrfs: don't finish a device replace whose target failed a write". Writes to the target's bytes 64M to 72M (or 500M to 508M) fail, so the replace
# must fail too, and the old device must stay. A target that can't take its super block must not make a filesystem on one device read-only.
M=/mnt/test sz=$(blockdev --getsz /dev/vdd) bad=0
run() { # LABEL TARGET_TYPE FIRST_BAD_SECTOR,COUNT EXPECTED_EXIT MKFS_OPTIONS...
    local start=${3%,*} count=${3#*,} want=$4 rc magic; echo "== $1"; wipefs -qa /dev/vd[a-d]
    printf '0 %s linear /dev/vdd 0\n%s %s %s\n%s %s linear /dev/vdd %s\n' $start $start $count "$2" $((start + count)) $((sz - start - count)) $((start + count)) | dmsetup create target
    shift 4; mkfs.btrfs -q -f "$@" 2> /dev/null; mount /dev/vda $M; head -c 700M /dev/urandom > $M/data; sync; sum=$(sha256sum < $M/data)
    btrfs replace start -B -f 1 /dev/mapper/target $M 2> /dev/null; rc=$?; btrfs replace status -1 $M; echo x > $M/x && sync -f $M || { echo "READ-ONLY"; bad=1; }
    umount $M; btrfs device scan --forget; magic=$(btrfs inspect-internal dump-super /dev/vda 2>&1 | grep -c '^magic.*match'); echo "replace: exit $rc, the old device $([ $magic = 1 ] && echo stays || echo 'is gone')"
    if [ $want = 0 ]; then [ $rc = 0 ] && [ $magic = 0 ] || bad=1; else [ $rc != 0 ] && [ $magic = 1 ] || { echo FAILED; bad=1; }; btrfs device scan > /dev/null; mount -o ro /dev/vda $M && [ "$(sha256sum < $M/data)" = "$sum" ] || { echo DAMAGED; bad=1; }; umount $M; btrfs device scan --forget; fi
    dmsetup remove target
}
run "healthy target" "linear /dev/vdd 131072" 131072,16384 0 -d single -m single /dev/vda
run "single" error 131072,16384 1 -d single -m single /dev/vda
run "raid1" error 1024000,16384 1 -d raid1 -m raid1 /dev/vda /dev/vdb
run "raid5" error 131072,16384 1 -d raid5 -m raid1 /dev/vda /dev/vdb /dev/vdc
run "single, super block" error 128,8 1 -d single -m single /dev/vda
exit $bad
