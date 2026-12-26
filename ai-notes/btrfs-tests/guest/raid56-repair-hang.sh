# "btrfs: raid56: do not repair data reads in rmw_workers". RAID6 with a missing disk and bad data on another one: reads that need the
# next mirror must not wait for checksum tree blocks that only the same workers can rebuild.
M=/mnt/test; mkfs.btrfs -q -f -b 3G -d raid6 -m raid6 /dev/vda /dev/vdb /dev/vdc /dev/vdd 2> /dev/null; mount -o commit=300 /dev/vda $M || exit 2
for i in $(seq 1500); do head -c 512K /dev/urandom > $M/f$i; done; sync; (cd $M; sha256sum f* > /tmp/sums); umount $M
python3 - <<'PY'
import os, re, subprocess
d = os.open("/dev/vdb", os.O_RDWR); dump = subprocess.run(["btrfs", "inspect", "dump-tree", "-t", "chunk", "/dev/vda"], capture_output=True, text=True).stdout
for it in re.split(r"\n\s*item \d+ key ", dump): # overwrite the data chunks of the second disk
    if re.match(r"\(FIRST_CHUNK_TREE CHUNK_ITEM", it) and re.search(r"type DATA\|RAID6", it):
        n = int(re.search(r"length (\d+)", it)[1]) // 2; o = int(re.search(r"devid 2 offset (\d+)", it)[1])
        for p in range(o, o + n, 1 << 20): os.pwrite(d, os.urandom(1 << 20), p)
os.fsync(d)
PY
wipefs -qa /dev/vdc; btrfs device scan --forget; for d in a b d; do btrfs device scan /dev/vd$d > /dev/null; done
for r in $(seq ${ROUNDS:-3}); do mount -o ro,degraded,thread_pool=1 /dev/vda $M || exit 2
    while :; do echo 3 > /proc/sys/vm/drop_caches; done & drop=$!
    (cd $M; ls f* | xargs -P 64 -n 4 sha256sum) > /tmp/got 2> /tmp/err & p=$!; t=$SECONDS last=$SECONDS n=0
    while kill -0 $p 2> /dev/null; do sleep .5; o=$n; n=$(awk '/vd[abd] / {n += $4} END {print n}' /proc/diskstats); [ $n = $o ] || last=$SECONDS
        [ $((SECONDS - last)) -gt 120 ] && { echo "round $r: the reads hang"; echo w > /proc/sysrq-trigger; exit 1; }; done
    sort /tmp/got | cmp - <(sort /tmp/sums) || { echo "round $r: wrong data"; head -n 3 /tmp/err; exit 1; }; echo "round $r: $((SECONDS - t)) s"; kill $drop; wait $drop; umount $M; done 2> /dev/null
