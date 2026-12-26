# "btrfs: don't use the log tree after RENAME_EXCHANGE". Six tasks exchange, replace and fsync files at the same time. The disk at any moment must have both names of each pair.
cat > /tmp/race.py <<'P'
import ctypes, os, random, subprocess, sys, threading, time
libc = ctypes.CDLL(None); M, S, L = '/mnt/test', '/mnt/scratch', '/dev/shm/live'; stop = False; bad = n = logs = 0; count = {}
def sh(*a): return subprocess.run(a, check=True, stdout=subprocess.PIPE, text=True).stdout.strip()
def fsync(p):
    fd = os.open(p, os.O_RDONLY); os.fsync(fd); os.close(fd)
def worker(k):                                          # owns the pair a<k> and b<k>, for some in the same directory
    r = random.Random(k); a, b = f'{M}/d{k % 3}/a{k}', f'{M}/d{k % 2}/b{k}'
    while not stop:
        op = r.choices(('exchange', 'replace', 'fsync', 'fsyncdir', 'other', 'sync'), (4, 20, 20, 5, 10, 1))[0]; count[op] = count.get(op, 0) + 1
        if op == 'exchange':
            assert libc.renameat2(-100, a.encode(), -100, b.encode(), 2) == 0
            if r.random() < .8: fsync(r.choice((a, b)))
        elif op == 'replace':
            p = r.choice((a, b)); os.close(os.open(p + '.t', os.O_CREAT | os.O_WRONLY, 0o644)); os.rename(p + '.t', p)
        elif op == 'fsync': fsync(r.choice((a, b)))
        elif op == 'fsyncdir': fsync(os.path.dirname(a))
        elif op == 'other':
            with open(f'{M}/x{k}', 'a') as f: f.write('x'); f.flush(); os.fsync(f.fileno())
        else: os.sync()
def copy(a, b):
    s, d = os.open(a, os.O_RDONLY), os.open(b, os.O_RDWR | os.O_CREAT, 0o600); size = os.fstat(s).st_size; os.ftruncate(d, size); p = 0
    while True:
        try: p = os.lseek(s, p, os.SEEK_DATA)
        except OSError: break
        e = os.lseek(s, p, os.SEEK_HOLE)
        while p < e: p += os.pwrite(d, os.pread(s, min(1 << 20, e - p), p), p)
    os.close(s); os.close(d)
with open(L, 'wb') as f: f.truncate(256 << 20)
sh('mkfs.btrfs', '-q', '-f', L); loop = sh('losetup', '-f', '--show', L); sh('dmsetup', 'create', 'live', '--table', f'0 524288 linear {loop} 0'); sh('mount', '-o', 'commit=300', '/dev/mapper/live', M)
for i in range(3): os.mkdir(f'{M}/d{i}')
for k in range(6):
    for p in f'd{k % 3}/a{k}', f'd{k % 2}/b{k}': open(f'{M}/{p}', 'w').close()
os.sync(); T = [threading.Thread(target=worker, args=(k,)) for k in range(6)]; [t.start() for t in T]; end = time.time() + 40
while time.time() < end:
    time.sleep(random.random() / 20); n += 1; sh('dmsetup', 'suspend', '--nolockfs', '--noflush', 'live')
    f = '/dev/shm/copy'
    try: copy(L, f)
    finally: sh('dmsetup', 'resume', 'live')
    with open(f, 'rb') as x: x.seek(65536 + 96); logs += x.read(8) != bytes(8)
    try: sh('mount', '-o', 'loop', f, S)
    except subprocess.CalledProcessError: print(f'  image {n}: MOUNT FAILED'); bad += 1; os.unlink(f); continue
    for k in range(6):
        try: a, b = os.stat(f'{S}/d{k % 3}/a{k}').st_ino, os.stat(f'{S}/d{k % 2}/b{k}').st_ino; assert a != b, 'the same file'
        except (OSError, AssertionError) as e: print(f'  image {n}: {e!r}'); bad += 1
    sh('umount', S)
    if subprocess.run(['btrfs', 'check', f], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode: print(f'  image {n}: BTRFS CHECK FAILED'); bad += 1
    os.unlink(f)
alive = sum(t.is_alive() for t in T); stop = True; [t.join() for t in T]; sh('umount', M); sh('dmsetup', 'remove', 'live'); sh('losetup', '-d', loop); os.unlink(L); sh('btrfs', 'device', 'scan', '--forget')
print(f'{n} power failures, {logs} with a log, {bad} problems, {alive} of 6 tasks alive at the end, {count}'); sys.exit(bad != 0 or alive != 6 or n < 5)
P
mount -t tmpfs -o size=3G shm /dev/shm; python3 -I /tmp/race.py; rc=$?; dmesg | grep -E 'WARNING|BUG:|KASAN: |possible circular' && rc=1; exit $rc
