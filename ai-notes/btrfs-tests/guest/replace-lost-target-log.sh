# "btrfs: start a device replace over if its target was missing". While the target of a suspended replace is missing, a log replay by a
# read-only mount, and an fsync before a power failure, write behind the cursor of the replace. The target must get that, too.
M=/mnt/test s=/dev/mapper/src c=/dev/mapper/c t=/dev/mapper/tgt bad=0; declare -A dev=([src]=vda [c]=vdc [tgt]=vdb) len=([src]=6291456 [c]=819200 [tgt]=6291456) # c is small, so nearly everything is on src
linear() { echo "0 ${len[$1]} linear /dev/${dev[$1]} 2048"; }; lossy() { echo "0 ${len[$1]} flakey /dev/${dev[$1]} 2048 0 3600 1 drop_writes"; }
each() { for d in src c tgt; do [ -e /dev/mapper/$d ] && $1 $d | dmsetup load $d && dmsetup suspend --nolockfs $d && dmsetup resume $d; done; }
stop() { mount -o remount,ro $M; for i in $(seq 100); do umount $M 2> /dev/null && break; sleep .1; done; btrfs device scan --forget; }
lose() { each lossy; stop; each linear; } # a power failure
scan() { for d; do btrfs device scan $d > /dev/null; done; }
speed() { echo $1 > /sys/fs/btrfs/*-*/devinfo/1/scrub_speed_max; }
replace() { # leaves a replace running whose cursor is behind the metadata and the first data chunks
    for d in src c tgt; do linear $d | dmsetup create $d; done; mkfs.btrfs -q -f -d single -m single $s $c; mount -o commit=300 $s $M || exit 2
    head -c 1200M /dev/urandom > $M/big; sync; rm $M/big; head -c 100M /dev/urandom > $M/old; sync; head -c 1G /dev/urandom > $M/big; sync; speed 100M; btrfs replace start -K -f 1 $t $M || exit 2
    for i in $(seq 300); do sleep .1; btrfs replace status -1 $M | awk '{exit !($1 + 0 >= 40)}' && break; done; speed 1M; sync; btrfs replace status -1 $M | grep done || { echo "the replace isn't running"; exit 2; }; }
new() { for i in $(seq $1); do head -c 20K /dev/urandom > $M/new$i; sync $M/new$i; done; (cd $M; sha256sum old new* > /tmp/sums); }
check() { # with the target again
    linear tgt | dmsetup create tgt; scan $s $c $t; mount $s $M || { echo "$1: doesn't mount"; bad=1; return; }; speed 0
    for i in $(seq 600); do btrfs replace status -1 $M | grep -q -E 'finished|cancel' && break; sleep .2; done; btrfs replace status -1 $M; umount $M; btrfs device scan --forget; scan $c $t
    btrfs check $t > /tmp/check 2>&1 || { echo "$1: btrfs check fails"; tail -n 5 /tmp/check; bad=1; }
    mount -o ro $t $M || { echo "$1: the new disk doesn't mount"; bad=1; return; }
    (cd $M; sha256sum --quiet -c /tmp/sums) > /tmp/diff 2>&1 && echo "$1: ok" || { echo "$1: $(grep -c FAILED /tmp/diff) of $(wc -l < /tmp/sums) files are damaged"; bad=1; }; umount $M; }
clean() { btrfs device scan --forget; dmsetup remove_all; for d in a b c; do head -c 100M /dev/zero > /dev/vd$d; done; }

replace; new 200; lose; dmsetup remove tgt; scan $s $c; mount -o ro,degraded $s $M || { echo "no degraded mount"; exit 2; }
umount $M; btrfs device scan --forget; check "log replay by a read-only mount"; clean
replace; stop; dmsetup remove tgt; scan $s $c; mount -o degraded,commit=300 $s $M || { echo "no degraded mount"; exit 2; }
new 1; lose; check "fsync, then a power failure"; exit $bad
