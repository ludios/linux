# "btrfs: raid56: rebuild tree blocks in a workqueue of their own". RAID6 with a missing disk, random 4K writes and a csum tree that isn't in
# memory: the writes look up checksums, and must not wait for tree blocks that only their own workers can rebuild. Also with mixed block groups.
M=/mnt/test bad=0
run() { # LABEL MKFS_OPTIONS...
    echo "== $1"; shift; wipefs -qa /dev/vd[a-e]; btrfs device scan --forget
    mkfs.btrfs -q -f -b 3G -d raid6 -m raid6 "$@" /dev/vd[a-e] 2> /dev/null && mount -o noatime /dev/vda $M || exit 2
    head -c 1200M /dev/urandom > $M/big; sync
    # fragment the file, so that the csum tree gets large
    python3 -c '
import os, random
r = random.Random(1); fd = os.open("/mnt/test/big", os.O_WRONLY); b = os.urandom(4096)
for i in range(60000): os.pwrite(fd, b, r.randrange(1200 * 256) * 4096)'
    sync; umount $M; wipefs -qa /dev/vdc; btrfs device scan --forget; btrfs device scan > /dev/null; mount -o noatime,degraded /dev/vda $M || exit 2
    cat > /tmp/w.py <<'P'
import os, random, threading, time
stop = time.time() + 25; n = [0] * 6
def w(k):
    r = random.Random(k); fd = os.open("/mnt/test/big", os.O_WRONLY); b = os.urandom(4096)
    while time.time() < stop:
        for i in range(500): os.pwrite(fd, b, r.randrange(1200 * 256) * 4096); n[k] += 1
        if k % 2: os.fdatasync(fd)
ts = [threading.Thread(target=w, args=(k,), daemon=True) for k in range(6)]
[t.start() for t in ts]; last = idle = 0
while any(t.is_alive() for t in ts):
    time.sleep(1); idle = idle + 1 if sum(n) == last else 0; last = sum(n)
    if idle > 45: print("BAD: no write for 45 s, after", last, flush=True); os._exit(1)
    if time.time() < stop: open("/proc/sys/vm/drop_caches", "w").write("3\n")
print("ok:", last, "writes")
P
    python3 /tmp/w.py || {
        echo w > /proc/sysrq-trigger; dmesg > /out/hang.txt; echo "rmw_rbio waits in $(grep -c '^\S* *\S* *rmw_rbio+' /out/hang.txt) workers"
        echo 1 > /out/exit-code; sleep 1; echo o > /proc/sysrq-trigger; sleep 20; }   # nothing can be unmounted anymore
    umount $M || bad=1
    btrfs device scan > /dev/null; mount -o noatime,degraded /dev/vda $M && cat $M/big > /dev/null && umount $M || { echo "BAD: unreadable"; bad=1; }
}
run "separate block groups"
run "mixed block groups" --mixed
exit $bad
