# btrfs: scrub: copy holes of RAID56 data stripes to the replace target
M=/mnt/test; export DM_DISABLE_UDEV=1; bad=0
# every disk has other old content, and mkfs doesn't discard it
cat > /tmp/junk.py <<'P'
import os,sys
for d in sys.argv[1:]:
    b=os.urandom(1<<20); f=open(d,"r+b",buffering=0)
    for i in range(700): f.seek(i<<20); f.write(b)
    os.fsync(f.fileno())
P
# physical addresses on DEVID of the logical addresses on stdin, for RAID5 with 3 disks
cat > /tmp/phys.py <<'P'
import re,subprocess,sys
dev,devid=sys.argv[1],int(sys.argv[2]); C=[]
for it in re.split(r"\n\s*item \d+ key ", subprocess.run(["btrfs","inspect-internal","dump-tree","-t","chunk",dev],capture_output=True,text=True).stdout):
    m=re.match(r"\(FIRST_CHUNK_TREE CHUNK_ITEM (\d+)\)", it)
    if m and "DATA|RAID5" in it: C.append((int(m[1]), int(re.search(r"length (\d+)", it)[1]), [(int(a),int(b)) for a,b in re.findall(r"stripe \d+ devid (\d+) offset (\d+)", it)]))
for L in map(int, sys.stdin):
    for s,l,st in C:
        if s<=L<s+l:
            row,i=divmod((L-s)//65536,2); d,p=st[(row+i)%3]
            if d==devid: print(p+row*65536+(L-s)%65536)
P
sums() { (cd $M && sha256sum f*) > /tmp/sums; }
lose() { # NAME LOST-DISK... : unmount, lose these disks, and count the files that can't be read
    n=$1; shift; umount $M; wipefs -qa "$@"; btrfs device scan --forget; btrfs device scan > /dev/null
    mount -o ro,degraded /dev/vde $M || { echo "$n: can't mount"; bad=1; return; }
    c=$(cd $M && sha256sum -c /tmp/sums 2>/dev/null | grep -vc ': OK'); echo "$n: $c of $(wc -l < /tmp/sums) files unreadable after losing $*"; ((c)) && bad=1
}
new() { umount $M 2>/dev/null; dmsetup remove_all -f 2>/dev/null; btrfs device scan --forget; wipefs -qa /dev/vd[a-e]; python3 /tmp/junk.py /dev/vd[a-e]; dmsetup create src --table "0 $(blockdev --getsz /dev/vdb) dust /dev/vdb 0 4096"; }
replace() { # -r or nothing; the source is /dev/mapper/src or missing, the target /dev/vde
    timeout 60 btrfs replace start -B -f "$@" 2 /dev/vde $M || { echo "replace failed"; bad=1; }; btrfs replace status -1 $M | grep -q "0 write errs, 0 uncorr" || { btrfs replace status -1 $M; bad=1; }
}
files() { # MODE PROFILE OTHER-DISK...: files of 4 to 60 KiB, a third deleted
    mode=$1 p=$2; shift 2; new; mkfs.btrfs -q -f -K -b 700M -d $p -m $p /dev/vda /dev/mapper/src "$@" 2>/dev/null; mount -o noatime,nodiscard /dev/vda $M
    for i in $(seq 1200); do head -c $((4096 * (1 + i % 15))) /dev/urandom > $M/f$i; done; sync
    for i in $(seq 1 3 1200); do filefrag -v $M/f$i | awk '$1=="0:"{print $4*4096}'; done > /tmp/holes
    rm $(seq -f "$M/f%.0f" 1 3 1200); btrfs filesystem sync $M; sums
    umount $M; opt=
    case $mode in
    missing) dmsetup remove src; wipefs -qa /dev/vdb; opt=,degraded;;
    badholes) n=0; for x in $(python3 /tmp/phys.py /dev/vda 2 < /tmp/holes); do dmsetup message src 0 addbadblock $((x / 4096)); ((++n)); done; dmsetup message src 0 enable; echo "$n unreadable holes";;
    esac 2>/dev/null
    btrfs device scan --forget; for d in /dev/vda /dev/mapper/src "$@"; do [ -e $d ] && btrfs device scan $d; done > /dev/null; mount -o noatime,nodiscard$opt /dev/vda $M
    [ $mode = -r ] && replace -r || replace
}
cached() { # full stripes that have no extent when the replace runs, but are in the raid56 cache, and get new files afterwards
    new; mkfs.btrfs -q -f -K -b 700M -d raid5 -m raid1 /dev/vda /dev/mapper/src /dev/vdc 2>/dev/null; mount -o noatime,nodiscard /dev/vda $M
    for r in 1 2; do
        for i in $(seq 400); do fallocate -l 128K $M/f$r.$i; done; sync
        for i in $(seq 400); do dd if=/dev/urandom of=$M/f$r.$i bs=4K count=1 seek=$((r + i % 28)) conv=notrunc oflag=direct status=none; done; sync
        filefrag -v $M/f$r.* | awk '$1=="0:"{print int($4*4096/131072)}' | sort -u > /tmp/rows$r
        # some files stay, as a chunk without any would be removed
        if [ $r = 1 ]; then for i in $(seq 400); do [ $((i % 40)) = 0 ] || rm $M/f1.$i; done; btrfs filesystem sync $M; replace; fi
    done
    echo "full stripes used before and after the replace: $(sort /tmp/rows1 /tmp/rows2 | uniq -d | wc -l)"; sums
}
files live raid5 /dev/vdc; lose "raid5, readable source" /dev/vda
files -r raid5 /dev/vdc; lose "raid5, -r" /dev/vdc
files missing raid5 /dev/vdc; lose "raid5, missing source" /dev/vda
files badholes raid5 /dev/vdc; lose "raid5, unreadable holes" /dev/vda
files missing raid6 /dev/vdc /dev/vdd; lose "raid6, missing source" /dev/vda /dev/vdc
cached; lose "raid5, cached full stripes" /dev/vda
umount $M; exit $bad
