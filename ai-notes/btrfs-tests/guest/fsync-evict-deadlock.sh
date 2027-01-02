# "btrfs: fix deadlock between fsync and eviction of a deleted inode". Files that have just replaced others are fsynced while the old ones are evicted, and
# random writes make metadata space short, so that an eviction commits the transaction. It must not wait for an fsync that waits for the eviction.
M=/mnt/test
mkfs.btrfs -q -f -b 4G -m dup -d single /dev/vda && mount -o noatime /dev/vda $M || exit 2
cat > /tmp/t.py <<'P'
import errno, os, random, sys, threading, time
M, SIZE = '/mnt/test', 300 << 20; n = [0] * 64
threading.excepthook = lambda a: (sys.excepthook(*a[:3]), sys.stderr.flush(), os._exit(1))
def ok(f, *a, but=errno.ENOSPC):        # False if it failed with ENOSPC, which is normal here, or with another given error
    try: return f(*a) or True
    except OSError as e:
        if e.errno not in (errno.ENOSPC, but): raise
        return False
def write(k, r):
    fd = files[k % 3]; b = r.randbytes(4096)
    while time.time() < stop: n[k] += ok(os.pwrite, fd, b, r.randrange(SIZE >> 12) << 12) > 0
def replace(k, r):
    while time.time() < stop:
        fd = ok(os.open, f'{M}/t{k}', os.O_RDWR | os.O_CREAT | os.O_TRUNC)
        if fd: ok(os.write, fd, r.randbytes(4096 << r.randrange(7))); os.close(fd); n[k] += ok(os.rename, f'{M}/t{k}', f'{M}/f{r.randrange(100)}')
        time.sleep(r.random() / 500)
def sync(k, r):
    while time.time() < stop:
        fd = ok(os.open, f'{M}/f{r.randrange(100)}', os.O_RDWR, but=errno.ENOENT)
        if fd: n[k] += ok(os.fsync, fd); os.close(fd)
        time.sleep(r.random() / 1000)
def hung():     # no process that has a stuck thread can end, and nothing can be unmounted
    print(f'BAD: nothing happened for 30 s, after {last} operations, {sum(n[56:])} fsyncs', flush=True)
    os.system('echo w > /proc/sysrq-trigger; dmesg > /out/hang.txt; echo 1 > /out/exit-code; sleep 1; echo o > /proc/sysrq-trigger; sleep 20')
files = [os.open(f'{M}/big{i}', os.O_RDWR | os.O_CREAT) for i in range(3)]
for fd in files: os.pwrite(fd, random.randbytes(SIZE), 0)
os.sync(); os.posix_fallocate(os.open(f'{M}/filler', os.O_RDWR | os.O_CREAT), 0, 1800 << 20)
ts = [threading.Thread(target=f, args=(k, random.Random(k)), daemon=True) for k, f in enumerate([write] * 48 + [replace] * 8 + [sync] * 8)]
stop = time.time() + 60
for t in ts: t.start()
last = idle = 0
while any(t.is_alive() for t in ts):
    time.sleep(1); idle = idle + 1 if sum(n) == last else 0; last = sum(n)
    if idle > 30: hung()
print(f'{sum(n[:48])} writes, {sum(n[48:56])} renames, {sum(n[56:])} fsyncs'); sys.exit(min(sum(n[:48]), sum(n[48:56]), sum(n[56:])) < 100)
P
python3 -I /tmp/t.py
