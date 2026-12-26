# btrfs: don't let IO wait for a device replace that waits for it (1): repair reads blocked the workqueue in which mirrored writes complete
M=/mnt/test; sz=$(blockdev --getsz /dev/vda)
dmsetup create aerr --table "0 $sz linear /dev/vda 0"; dmsetup create a --table "0 $sz delay /dev/mapper/aerr 0 0"
mkfs.btrfs -q -f -d raid1 -m raid1 /dev/mapper/a /dev/vdb; mount -o device=/dev/mapper/a,device=/dev/vdb /dev/mapper/a $M
dd if=/dev/urandom of=$M/bad bs=1M count=1 oflag=direct status=none; dd if=/dev/urandom of=$M/good bs=16M count=1 oflag=direct status=none; sync
logical=$(filefrag -v $M/bad | awk '$1=="0:"{sub(/\.\./,"",$4); print $4*4096}')
s=$(($(btrfs-map-logical -l "$logical" /dev/mapper/a | awk '/device .dev.(vda|mapper.a|dm-1)/{print $6; exit}') / 512)) || exit 2; n=2048
# reads of "bad" fail on the first disk, and everything there is slow
dmsetup suspend --nolockfs a; dmsetup suspend --nolockfs aerr
dmsetup reload aerr --table "0 $s linear /dev/vda 0
$s $n flakey /dev/vda $s 0 3600 1 error_reads
$((s + n)) $((sz - s - n)) linear /dev/vda $((s + n))"; dmsetup resume aerr
dmsetup reload a --table "0 $sz delay /dev/mapper/aerr 0 150 /dev/mapper/aerr 0 300"; dmsetup resume a
cat > /tmp/io.py <<'P'
import os,random,mmap,sys,time
w=sys.argv[1]=='w'; random.seed(int(sys.argv[2])); t=time.time()
fd=os.open('/mnt/test/'+('good' if w else 'bad'), (os.O_RDWR if w else os.O_RDONLY)|os.O_DIRECT)
b=mmap.mmap(-1,4096); b.write(os.urandom(4096))
while time.time()-t<100:
    off=random.randrange((16 if w else 1)*256)*4096
    if w: os.pwritev(fd,[b],off)
    else: os.preadv(fd,[b],off)
P
for i in $(seq 32); do python3 /tmp/io.py r "$i" & done; for i in $(seq 8); do python3 /tmp/io.py w "$i" & done; sleep 1
start=$SECONDS; timeout 90 btrfs replace start -B -f 1 /dev/vdc $M & rp=$!
for i in $(seq 90); do sleep 1; kill -0 $rp 2>/dev/null || break; done
if kill -0 $rp 2>/dev/null; then echo "the replace hangs"; exit 1; fi
wait $rp && echo "replaced in $((SECONDS - start)) s"
