# btrfs: raid56: write the whole data stripe to the target of a replace
M=/mnt/test; bad=0
# "physical address on the second disk, logical address, length, the devid that precedes the second disk's in the chunk" of each data chunk
cat > /tmp/chunks.py <<'P'
import re,subprocess
for it in re.split(r"\n\s*item \d+ key ", subprocess.run("btrfs inspect-internal dump-tree -t chunk /dev/vda",shell=True,capture_output=True,text=True).stdout):
    m=re.match(r"\(FIRST_CHUNK_TREE CHUNK_ITEM (\d+)\)", it); d=re.search(r"devid 2 offset (\d+)",it)
    if m and d and "DATA|RAID5" in it: st=re.findall(r"stripe \d+ devid (\d+)",it); print(d[1], m[1], re.search(r"length (\d+)",it)[1], st[st.index("2")-1])
P
inchunk() { filefrag -v $M/$3* 2>/dev/null | awk -v s="$1" -v l="$2" '/^File size/{f=$4} $1=="0:"{x=$4*4096; if (x>=s && x<s+l) print f}'; }
# every disk has other old content
for d in a b c d; do head -c 8M /dev/urandom > /tmp/junk$d; for i in $(seq 0 8 1592); do dd if=/tmp/junk$d of=/dev/vd$d bs=1M seek=$i conv=notrunc status=none; done; done
mkfs.btrfs -q -f -K -b 1600M -d raid5 -m raid1 /dev/vda /dev/vdb /dev/vdc 2>/dev/null; mount -o noatime,nodiscard /dev/vda $M
# fill 3 data chunks, then remove the one that comes first on the second disk
for i in $(seq 9999); do [ $((i % 20)) != 0 ] || { sync; [ "$(python3 /tmp/chunks.py | wc -l)" -lt 4 ] || break; }; head -c 1M /dev/zero > $M/x$i || break; done
read -r _ start len _ <<< "$(python3 /tmp/chunks.py | sort -k2n | tail -1)"; inchunk $start $len x | xargs rm; sync; btrfs balance start -dusage=0 $M > /dev/null
read -r phys start len _ <<< "$(python3 /tmp/chunks.py | sort -n | head -1)"; inchunk $start $len x | xargs rm; sync; btrfs balance start -dusage=0 $M > /dev/null
python3 /tmp/chunks.py | grep -q "^$phys " && { echo "BAD: the chunk is still there"; bad=1; }; echo "removed chunk: length $len physical $phys; $(python3 /tmp/chunks.py | wc -l) data chunks"
U=$(ls /sys/fs/btrfs | grep -- -); echo 8M > /sys/fs/btrfs/$U/devinfo/2/scrub_speed_max; btrfs replace start -K -f 2 /dev/vdd $M
# wait until the replace is behind this chunk: 1600 MiB are 100 %
for i in $(seq 300); do sleep 0.1; btrfs replace status -1 $M | awk '{exit !($1 + 0 >= '$(((phys + len / 2) / 16777216))')}' && break; done; echo 256K > /sys/fs/btrfs/$U/devinfo/2/scrub_speed_max; btrfs replace status -1 $M
# write until a new chunk is there; the replace may have put a system chunk at the start of the gap
last=$((phys + len / 2))
for i in $(seq 99); do head -c 16M /dev/zero > $M/y$i; sync; read -r start len before <<< "$(python3 /tmp/chunks.py | awk -v p=$phys -v e=$last '$1>=p && $1<e{print $2,$3,$4}')"; [ -n "$start" ] && break; done; echo "new chunk: logical $start"; [ -n "$start" ] || { echo "BAD: no new chunk"; python3 /tmp/chunks.py; btrfs filesystem usage -b $M | grep -E "Unallocated|Data,"; exit 1; }
# its full stripes get 64K of data each, and 64K that are never written; the first files may still fit into the other chunks
for i in $(seq 1600); do
    fallocate -l 128K $M/f$i || break; dd if=/dev/urandom of=$M/f$i bs=64K count=1 conv=notrunc oflag=direct status=none
    [ $((i % 200)) = 0 ] && { sync; n=$(inchunk $start $len f | wc -l); [ $n -gt 99 ] && break; }
done; sync
btrfs replace status -1 $M | grep "% done" || { echo "BAD: the replace was too fast"; bad=1; }
n=$(inchunk $start $len f | wc -l); echo "$n of the new files are in the chunk"; [ $n -gt 99 ] || bad=1
(cd $M && sha256sum f*) > /tmp/sums
echo 0 > /sys/fs/btrfs/$U/devinfo/2/scrub_speed_max; done=; for i in $(seq 400); do sleep 0.2; btrfs replace status -1 $M | grep finished && done=1 && break; done; [ -n "$done" ] || { echo "BAD: the replace didn't finish"; bad=1; }
# lose the disk that has the data in the full stripes in which the replaced one has the part that is never written
[ $before = 1 ] && gone=/dev/vda || gone=/dev/vdc; umount $M; wipefs -qa $gone; btrfs device scan --forget; btrfs device scan > /dev/null; mount -o ro,degraded /dev/vdd $M || exit 1
c=$(cd $M && sha256sum -c /tmp/sums 2>/dev/null | grep -vc ': OK'); echo "$c of $(wc -l < /tmp/sums) files unreadable after losing $gone"; ((c)) && bad=1
umount $M; exit $bad
