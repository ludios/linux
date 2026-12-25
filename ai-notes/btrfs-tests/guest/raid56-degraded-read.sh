# btrfs: raid56: only rebuild the vertical stripes covered by the read (8942682641636 in btrfs's for-next)
. /out/raid56.lib
# RAID5 without one disk, and one unreadable sector on another: only the sector in the same column is lost
# prints a hash of each 4K of the 64K at an offset; without readahead, or a larger folio of the page cache fails as a whole
cat > /tmp/read.py <<'P'
import hashlib,os,sys
f=os.open(sys.argv[1],os.O_RDONLY); os.posix_fadvise(f,0,0,os.POSIX_FADV_RANDOM); o=int(sys.argv[2])
for i in range(16):
    try: print(hashlib.sha256(os.pread(f,4096,o+i*4096)).hexdigest()[:16])
    except OSError as e: print(e.strerror.replace(" ","_"))
P
mkfs.btrfs -q -f -b 1G -d raid5 -m raid1 /dev/vda /dev/vdb /dev/vdc 2>/dev/null; mount /dev/vda $M; head -c 60M /dev/urandom > $M/f; sync; L=$(logical $M/f); stripe $L 5; o=$((S - L))
python3 /tmp/read.py $M/f $o > /tmp/good; umount $M
x=${D[1]: -1}; dmsetup create $x --table "0 $(blockdev --getsz ${D[1]}) dust ${D[1]} 0 4096"; dmsetup message $x 0 addbadblock $((O[1] / 4096 + 7)); dmsetup message $x 0 enable
devs /dev/mapper/$x ${D[2]}; mount -o ro,degraded ${D[2]} $M
python3 /tmp/read.py $M/f $o > /tmp/now; echo "sectors: $(paste /tmp/good /tmp/now | awk '{print $1==$2 ? "ok" : $2}' | xargs)"
expect "unreadable sectors" "$(paste /tmp/good /tmp/now | awk '$1!=$2' | wc -l)" 1; umount $M; exit $bad
