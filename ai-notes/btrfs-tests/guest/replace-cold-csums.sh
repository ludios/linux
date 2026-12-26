# btrfs: don't let IO wait for a device replace that waits for it (2): a data read holds a reference while it reads the checksum tree
M=/mnt/test; sz=$(blockdev --getsz /dev/vda)
for d in a b; do dmsetup create $d --table "0 $sz delay /dev/vd$d 0 0"; done
mkfs.btrfs -q -f -n 4096 --csum sha256 -d single -m single /dev/mapper/a; mount /dev/mapper/a $M; head -c 260M /dev/urandom > $M/data; umount $M
for d in a b; do dmsetup suspend $d; dmsetup reload $d --table "0 $sz delay /dev/vd$d 0 12 /dev/vd$d 0 0"; dmsetup resume $d; done; mount /dev/mapper/a $M
cat > /tmp/reader.py <<'P'
import os,random,mmap,sys
random.seed(int(sys.argv[1])); fd=os.open('/mnt/test/data', os.O_RDONLY|(os.O_DIRECT if int(sys.argv[1])%2 else 0)); b=mmap.mmap(-1,4096)
while True: os.preadv(fd,[b],random.randrange(260*256)*4096)
P
for i in $(seq 12); do python3 /tmp/reader.py "$i" & done; ( while :; do echo 3 > /proc/sys/vm/drop_caches; sleep 0.01; done ) &
sleep 1; new=b old=a
for round in 1 2 3 4 5 6; do
    start=$SECONDS; btrfs replace start -B -f 1 /dev/mapper/$new $M & rp=$!
    for i in $(seq 60); do sleep 1; kill -0 $rp 2>/dev/null || break; done
    if kill -0 $rp 2>/dev/null; then echo "round $round: the replace hangs"; exit 1; fi
    wait $rp || exit 1; echo "round $round: replaced in $((SECONDS - start)) s"; t=$new new=$old old=$t
done
