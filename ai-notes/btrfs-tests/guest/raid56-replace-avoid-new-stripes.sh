# A scrub after "replace start -r" makes RAID5 redundant again (passes without a fix; without the scrub, files that were written during the replace are lost with a second disk)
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
# allocate 3 data chunks without writing to them, so that their P doesn't match, then
# free nearly all of the one that comes first on the second disk
for i in $(seq 9999); do [ $((i % 20)) != 0 ] || { sync; [ "$(python3 /tmp/chunks.py | wc -l)" -lt 4 ] || break; }; fallocate -l 1M $M/x$i || break; done
read -r _ start len _ <<< "$(python3 /tmp/chunks.py | sort -k2n | tail -1)"; inchunk $start $len x | xargs rm; sync; btrfs balance start -dusage=0 $M > /dev/null
read -r phys start len before <<< "$(python3 /tmp/chunks.py | sort -n | head -1)"; inchunk $start $len x | tail -n +3 | xargs rm; sync
echo "chunk with free space: logical $start length $len physical $phys; $(python3 /tmp/chunks.py | wc -l) data chunks"
U=$(ls /sys/fs/btrfs | grep -- -); echo 8M > /sys/fs/btrfs/$U/devinfo/2/scrub_speed_max; btrfs replace start -r -K -f 2 /dev/vdd $M
# wait until the replace is behind this chunk: 1600 MiB are 100 %
for i in $(seq 300); do sleep 0.1; btrfs replace status -1 $M | awk '{exit !($1 + 0 >= '$(((phys + len / 2) / 16777216))')}' && break; done; echo 256K > /sys/fs/btrfs/$U/devinfo/2/scrub_speed_max; btrfs replace status -1 $M
# a new chunk was allocated to make this one read-only: fill that first
for i in $(seq 99); do head -c 16M /dev/zero > $M/y$i; sync; [ -z "$(inchunk $start $len y)" ] || break; done
# now its full stripes get 64K of data each, and 64K that are never written
for i in $(seq 1500); do [ $((i % 50)) != 0 ] || { sync; [ $(inchunk $start $len f | wc -l) -lt 200 ] || break; }; fallocate -l 128K $M/f$i || break; dd if=/dev/urandom of=$M/f$i bs=64K count=1 conv=notrunc oflag=direct status=none; done; rm $M/y*
# the replace needs room for a spare chunk: wait until the empty ones are removed
for i in $(seq 100); do btrfs filesystem sync $M; [ "$(btrfs filesystem usage -b $M 2>/dev/null | sed -n '/^Unallocated/,$p' | awk '$1=="/dev/vdb"{print $2}')" -lt 400000000 ] || break; sleep 0.2; done
[ $i != 100 ] || { echo "the empty block groups stay (an open bug, hit when a commit is slow)"; exit 77; }
btrfs replace status -1 $M | grep "% done" || { echo "BAD: the replace was too fast"; bad=1; }
n=$(inchunk $start $len f | wc -l); echo "$n of the new files are in the chunk"; [ $n -gt 99 ] || bad=1
(cd $M && sha256sum f*) > /tmp/sums
echo 0 > /sys/fs/btrfs/$U/devinfo/2/scrub_speed_max; done=; for i in $(seq 400); do sleep 0.2; btrfs replace status -1 $M | grep finished && done=1 && break; done; [ -n "$done" ] || { echo "BAD: the replace didn't finish"; bad=1; }
btrfs scrub start -B $M || { echo "BAD: scrub: $?"; bad=1; }
# lose the disk that has the data in the full stripes in which the replaced one has the part that is never written
[ $before = 1 ] && gone=/dev/vda || gone=/dev/vdc; umount $M; wipefs -qa $gone; btrfs device scan --forget; btrfs device scan > /dev/null; mount -o ro,degraded /dev/vdd $M || exit 1
c=$(cd $M && sha256sum -c /tmp/sums 2>/dev/null | grep -vc ': OK'); echo "$c of $(wc -l < /tmp/sums) files unreadable after losing $gone"; ((c)) && bad=1
umount $M; exit $bad
