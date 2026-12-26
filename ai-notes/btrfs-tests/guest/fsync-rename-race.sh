# "btrfs: don't lose a name when its directory is logged during a rename" and "btrfs: don't lose a name that a file from another directory takes".
# Now and then, it also hits "btrfs: don't lose an entry when logging a directory races with a delete". In each of ten subvolumes, one task renames
# files over old ones while an fsync of another file logs their directory. After a power failure, each name must refer to its old or its new file.
# In the first five, the new files come from another directory: then the fsync may commit the transaction.
cat > /tmp/race.py <<'P'
import os, random, subprocess, sys, time
M, S, L, C, N, V = '/mnt/test', '/mnt/scratch', '/dev/shm/live', '/dev/shm/copy', 60, 10
def sh(*a): return subprocess.run(a, check=True, stdout=subprocess.PIPE, text=True).stdout.strip()
def copy(a, b):
    s, d = os.open(a, os.O_RDONLY), os.open(b, os.O_RDWR | os.O_CREAT | os.O_TRUNC, 0o600); size = os.fstat(s).st_size; os.ftruncate(d, size); p = 0
    while True:
        try: p = os.lseek(s, p, os.SEEK_DATA)
        except OSError: break
        e = os.lseek(s, p, os.SEEK_HOLE)
        while p < e: p += os.pwrite(d, os.pread(s, min(1 << 20, e - p), p), p)
    os.close(s); os.close(d)
with open(L, 'wb') as f: f.truncate(1 << 30)
sh('mkfs.btrfs', '-q', '-f', L); loop = sh('losetup', '-f', '--show', L); sh('dmsetup', 'create', 'live', '--table', f'0 {1 << 21} linear {loop} 0')
sh('mount', '-o', 'commit=300,discard=sync', '/dev/mapper/live', M)
for v in range(V):
    v = f'{M}/v{v}'; sh('btrfs', 'subvolume', 'create', v); os.mkdir(f'{v}/d'); os.mkdir(f'{v}/e'); open(f'{v}/d/x', 'w').close()
    for i in range(N): open(f'{v}/d/f{i}', 'w').close()
lost = {'d': 0, 'e': 0}; bad = logs = during = n = 0; end = time.time() + 60
while time.time() < end:
    n += 1; os.sync()
    for v in range(V):
        s = 'ed'[v >= V / 2]; v = f'{M}/v{v}'
        for i in range(N): open(f'{v}/{s}/t{i}', 'w').close()
        os.rename(f'{v}/d/x', f'{v}/d/y'); fd = os.open(f'{v}/d/y', os.O_RDONLY)       # an fsync of this file logs d, but doesn't take its lock
        pid = os.fork()
        if not pid:
            for i in range(N): os.rename(f'{v}/{s}/t{i}', f'{v}/d/f{i}')
            os._exit(0)
        while os.path.exists(f'{v}/{s}/t0'): pass
        time.sleep(random.random() / 2000); os.fsync(fd); os.close(fd)
        if os.waitpid(pid, os.WNOHANG)[0] == 0: during += 1; assert os.waitpid(pid, 0)[1] == 0
    sh('dmsetup', 'suspend', '--nolockfs', '--noflush', 'live')
    try: copy(L, C)
    finally: sh('dmsetup', 'resume', 'live')
    with open(C, 'rb') as x: x.seek(65536 + 96); logs += x.read(8) != bytes(8)
    sh('mount', '-o', 'loop', C, S)
    for v in range(V):
        have = os.listdir(f'{S}/v{v}/d'); gone = [f'v{v}/d/f{i}' for i in range(N) if f'f{i}' not in have]; s = 'ed'[v >= V / 2]
        if gone: print(f'  round {n}, new files from {s}: LOST: {gone}', flush=True); lost[s] += 1
        if 'y' not in have: print(f'  round {n}: the fsynced file is gone'); bad += 1
        os.rename(f'{M}/v{v}/d/y', f'{M}/v{v}/d/x')
    sh('umount', S)
    if subprocess.run(['btrfs', 'check', C], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode: print(f'  round {n}: BTRFS CHECK FAILED'); bad += 1
sh('umount', M); sh('dmsetup', 'remove', 'live'); sh('losetup', '-d', loop); sh('btrfs', 'device', 'scan', '--forget')
print(f'{n} power failures, {logs} with a log; {during} of {n * V} fsyncs ended before the renames; a name was lost {lost["d"]} times in one directory, {lost["e"]} times across two')
sys.exit(sum(lost.values()) + bad != 0 or logs < n / 2)
P
mount -t tmpfs -o size=3G shm /dev/shm; python3 -I /tmp/race.py
