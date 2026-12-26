# "btrfs: notice a failed primary super block write without REQ_FUA" and "btrfs: fail a commit if no device has the new super block".
# The only device's (or, degraded, the only present device's) primary super block, sectors 128 to 135, can't be written: a sync must fail.
M=/mnt/test bad=0 n=$(blockdev --getsz /dev/vda); echo "0 8 error" | dmsetup create err; echo "0 $n linear /dev/vda 0" | dmsetup create A
table() { dmsetup suspend --nolockfs A; dmsetup load A; dmsetup resume A; }
run() { # LABEL WRITE_CACHE MOUNT_OPTIONS EXPECTED MKFS_ARGS...
    echo "== $1"; local want=$4 cache=/sys/block/$(basename "$(readlink -f /dev/mapper/A)")/queue/write_cache opts=$3; wipefs -qa /dev/vda /dev/vdb
    echo "0 $n linear /dev/vda 0" | table; echo "$2" > $cache; shift 4; mkfs.btrfs -q -f "$@"; btrfs device scan --forget
    [[ $opts == *degraded* ]] || btrfs device scan > /dev/null; mount -o $opts /dev/mapper/A $M || { bad=1; return; }
    echo a > $M/before; sync -f $M; printf '0 128 linear /dev/vda 0\n128 8 delay /dev/mapper/err 0 20\n136 %s linear /dev/vda 136\n' $((n - 136)) | table; echo "$2" > $cache
    echo b > $M/after; if sync -f $M 2> /dev/null; then got=success; else got=error; fi; echo "sync: $got"; [ $got = $want ] || { echo "FAILED, wanted $want"; bad=1; }; umount $M
}
run "FUA" "write back" defaults error -m dup /dev/mapper/A
run "no write cache, so no FUA" "write through" defaults error -m dup /dev/mapper/A
run "nobarrier" "write back" nobarrier error -m dup /dev/mapper/A
run "raid1, the other device has the super block" "write back" defaults success -m raid1 -d raid1 /dev/mapper/A /dev/vdb
run "degraded raid1" "write back" defaults,degraded error -m raid1 -d raid1 /dev/mapper/A /dev/vdb
exit $bad
