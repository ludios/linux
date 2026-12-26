# "btrfs: scrub: let another task commit during a device replace". All disks but the target fail writes in the middle of a replace, so the commit
# fails that the replace makes for the next block group (zoned, and in this fork RAID5/6). The replace must end with an error, and not wait for itself.
. /out/raid56.lib
mount -t configfs configfs /sys/kernel/config
for n in y z; do n=/sys/kernel/config/nullb/$n; mkdir $n; for s in size=1536 blocksize=4096 zoned=1 zone_size=16 zone_nr_conv=16 memory_backed=1 power=1; do echo ${s#*=} > $n/${s%=*}; done; done
errors() { echo "0 $(blockdev --getsz $2) flakey $2 0 0 3600 1 error_writes"; } # NAME DEV: all writes fail
run() { # MKFS-OPTIONS TARGET DISK...
    local o=$1 t=$2 d m=(); shift 2; for d; do dmsetup create ${d##*/} --table "$(plain ${d##*/} $d)"; m+=(/dev/mapper/${d##*/}); done
    mkfs.btrfs -q -f $o "${m[@]}" 2> /dev/null; mount -o commit=300 "${m[0]}" $M || exit 2; head -c 600M /dev/urandom > $M/f; sync; speed 1 50M
    btrfs replace start -B -K -f 1 $t $M 2> /tmp/err & local p=$!; sleep 1; running; touch $M/x; for d; do errors ${d##*/} $d | swap ${d##*/}; done; speed 1 0
    for _ in $(seq 60); do kill -0 $p 2> /dev/null || break; sleep 1; done; kill -0 $p 2> /dev/null && { echo "BAD: the replace hangs"; exit 1; }
    wait $p; expect "exit code of the replace" $? 1; dmesg | grep -q -E 'aborted|error while writing' || { echo "BAD: no commit failed"; bad=1; }; dmesg -C
    umount $M || exit 1; for d; do dmsetup remove ${d##*/}; done; btrfs device scan --forget
}
run "-b 2G -d raid5 -m raid1" /dev/vdd /dev/vda /dev/vdb /dev/vdc; run "-O zoned -d single -m single" /dev/z /dev/y; exit $bad
