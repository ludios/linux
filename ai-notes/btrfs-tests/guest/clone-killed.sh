# "btrfs: invalidate the page cache after a failed clone, too" (7.3). After a clone was killed halfway, cached and direct reads must agree.
mkfs.btrfs -q -f /dev/vda && mount /dev/vda /mnt/test || exit 2
cat > /tmp/t.py <<'P'
import fcntl, mmap, os, signal, sys, time
n = 8000; s = os.open('/mnt/test/s', os.O_RDWR | os.O_CREAT | os.O_DIRECT); d = os.open('/mnt/test/d', os.O_RDWR | os.O_CREAT); m = mmap.mmap(-1, 4096); m[:] = b'S' * 4096
for i in range(n): os.pwrite(s, m, i * 4096)
os.pwrite(d, b'D' * 4096 * n, 0); os.fsync(d)
pid = os.fork()
if not pid: fcntl.ioctl(d, 0x40049409, s); os._exit(0)
time.sleep(float(sys.argv[1])); os.kill(pid, signal.SIGKILL); done = os.waitpid(pid, 0)[1] == 0; o = os.open('/mnt/test/d', os.O_RDONLY | os.O_DIRECT); cloned = differ = 0
for i in range(n): os.preadv(o, [m], i * 4096); cloned += m[0] == ord('S'); differ += os.pread(d, 1, i * 4096) != m[:1]
print(f'{cloned} of {n} blocks cloned{" (not interrupted)" if done else ""}, {differ} of them read as the old data'); sys.exit(1 if differ else 3 if done or cloned == n else 4 if not cloned else 0)
P
lo=0 hi=1000000 t=100000 # microseconds until the kill: search for a time at which the clone has begun but isn't done
for i in {1..20}; do
    python3 -I /tmp/t.py $((t / 1000000)).$(printf %06d $((t % 1000000))); rc=$?
    case $rc in 3) hi=$t;; 4) lo=$t;; *) exit $rc;; esac
    t=$(((lo + hi) / 2)); ((hi - lo > 200)) || { lo=0 hi=$((hi * 4)); t=$((hi / 3)); }; rm /mnt/test/[sd]
done; exit 2
