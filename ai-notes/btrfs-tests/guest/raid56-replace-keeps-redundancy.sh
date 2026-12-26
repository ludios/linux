# btrfs: scrub: copy what can't be repaired to a RAID56 replace target
. /out/raid56.lib
# data stripe 0 has a sector with a wrong checksum, and the parity matches it; after a replace of its disk, or of the one with the parity, data stripe 1 must still be redundant
for r in 2 0; do
    dd if=/dev/urandom of=/dev/vdd bs=1M count=1100 status=none
    mkfs.btrfs -q -f -b 1G -d raid5 -m raid1 /dev/vda /dev/vdb /dev/vdc 2>/dev/null; mount /dev/vda $M; head -c 60M /dev/urandom > $M/f; sync; L=$(logical $M/f); stripe $L 5; o=$((S - L)); good=$(get $M/f $((o + 65536))); umount $M
    corrupt ${D[0]} ${O[0]}
    python3 -c 'import os,sys
def rw(d,o,b=None):
    f=os.open(d,os.O_RDWR); r=os.pread(f,4096,int(o)) if b is None else os.pwrite(f,b,int(o)); os.fsync(f); os.close(f); return r
a,ao,b,bo,p,po=sys.argv[1:]; x,y=rw(a,ao),rw(b,bo); rw(p,po,bytes(i^j for i,j in zip(x,y)))' ${D[0]} ${O[0]} ${D[1]} ${O[1]} ${D[2]} ${O[2]}
    for d in a b c; do blockdev --flushbufs /dev/vd$d; done
    x=${D[r]: -1}; devid=$(($(printf %d "'$x") - 96)); [ $r = 2 ] && what="the parity" || what="the bad sector"
    devs /dev/vda /dev/vdb /dev/vdc; mount /dev/vda $M; btrfs replace start -B -K -f $devid /dev/vdd $M; expect "replace of the disk with $what: exit code" $? 0; expect "uncorrectable errors" "$(uncorr)" 1; umount $M
    corrupt ${D[1]} ${O[1]}; mount /dev/vdd $M; expect "data stripe 1, after its sector went bad" "$(get $M/f $((o + 65536)))" $good
    [ "$(get $M/f $o)" = "$(printf "" | sha256sum | cut -c1-16)" ] || { echo "BAD: the bad sector can be read"; bad=1; }
    umount $M; wipefs -qa /dev/vd[a-d]; btrfs device scan --forget
done; exit $bad
