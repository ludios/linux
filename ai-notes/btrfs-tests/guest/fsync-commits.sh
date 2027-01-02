# An fsync must not commit the transaction in the ways in which common programs create, link, rename and remove files, or everything on the filesystem that
# fsyncs gets slower. The cases that may commit are those in which upstream does, too, or loses a file or a name. Prints commits per 20 rounds, and the time.
cat > /tmp/commits.py <<'P'
import ctypes, glob, os, subprocess, sys, time
M, N = '/mnt/test', 20; libc = ctypes.CDLL(None, use_errno=True); bad = 0
def P(p): return f'{M}/{p}'
def put(p, sync=0, size=5000, how=os.O_TRUNC):
    fd = os.open(P(p), os.O_CREAT | os.O_WRONLY | how, 0o644); os.write(fd, b'x' * size)
    if sync: os.fsync(fd)
    os.close(fd)
def app(p, sync=1): put(p, sync, 4096, os.O_APPEND)
def fsync(p): fd = os.open(P(p), os.O_RDONLY); os.fsync(fd); os.close(fd)
def ren(a, b, flags=0):
    if libc.renameat2(-100, P(a).encode(), -100, P(b).encode(), flags): raise OSError(ctypes.get_errno(), a)
def ln(a, b): os.link(P(a), P(b))
def rm(p): os.unlink(P(p))
def mk(p): os.mkdir(P(p))
def rmdir(p): os.rmdir(P(p))
def evict(): open('/proc/sys/vm/drop_caches', 'w').write('3')
def commits(): return int(open(glob.glob('/sys/fs/btrfs/*-*/commit_stats')[0]).readline().split()[1])
def wal(): app('db/wal')                                    # some other program that fsyncs
def files(*dirs):
    for d in dirs:
        mk(d)
        for i in range(N): put(f'{d}/f{i}')
def T(name, step, most=0, setup=None):                     # d and e have committed files, b0 and b1 have second and third links to those of d
    global bad
    subprocess.run(['mkfs.btrfs', '-q', '-f', '/dev/vda'], check=True); subprocess.run(['mount', '-o', 'commit=300', '/dev/vda', M], check=True)
    files('d', 'e'); [mk(x) for x in ('db', 'tmp', 'b0', 'b1', 'b2')]; wal()
    for i in range(N): ln(f'd/f{i}', f'b0/f{i}'); ln(f'd/f{i}', f'b1/f{i}')
    if setup: setup()
    os.sync(); c, t = commits(), time.time(); [step(i) for i in range(N)]; t = time.time() - t
    c = commits() - c; bad += c > most; print(f'{c:4}{t * 1000:7.0f} ms  {name}' + (f'  <<< TOO MANY, at most {most}' if c > most else ''), flush=True)
    subprocess.run(['umount', M], check=True)

for s in 1, 0:
    how = 'fsync, ' * s
    T(f'{how}rename over an old file', lambda i: (put('d/t', s), ren('d/t', f'd/f{i}'), wal()))
    T(f'{how}rename over an old file, fsync of the directory', lambda i: (put('d/t', s), ren('d/t', f'd/f{i}'), fsync('d')))
    T(f'{how}rename over an old file in another directory', lambda i: (put('tmp/t', s), ren('tmp/t', f'd/f{i}'), wal()))
    T(f'{how}rename over an old file in another directory, fsync of that', lambda i: (put('tmp/t', s), ren('tmp/t', f'd/f{i}'), fsync('d')))
    T(f'{how}rename over a new file', lambda i: (put('d/t', s), ren('d/t', 'd/conf'), app('d/wal')))
    T(f'{how}rename over a new file in another directory', lambda i: (put('tmp/t', s), ren('tmp/t', 'd/conf'), app('d/wal')))
    T(f'{how}rename over a new file in another directory, fsync of that', lambda i: (put('tmp/t', s), ren('tmp/t', f'd/n{i % 3}'), fsync('d')), (1 - s) * N // 4) # upstream: any other fsync before that of d loses the name
    T(f'link as a backup, {how}rename over the old file, fsync of the directory', lambda i: (ln(f'd/f{i}', f'd/f{i}~'), put('d/t', s), ren('d/t', f'd/f{i}'), fsync('d')), 1 - s)
    T(f'the same with the backup in another directory', lambda i: (ln(f'd/f{i}', f'e/b{i}'), put('d/t', s), ren('d/t', f'd/f{i}'), fsync('d')), 1 - s)
    T(f'{how}rename over a file with other names (rsync into a tree of links)', lambda i: (put('b1/t', s), ren('b1/t', f'b1/f{i}'), wal()))
T('dpkg: new files, links as a backup, fsync, rename, unlink', lambda i: (put(f'd/f{i}.new'), ln(f'd/f{i}', f'd/f{i}.tmp'), fsync(f'd/f{i}.new'), ren(f'd/f{i}.new', f'd/f{i}'), rm(f'd/f{i}.tmp'), wal()))
T('dpkg: its status file', lambda i: (put('db/new', 1), ln('db/wal', 'db/old'), ren('db/new', 'db/wal'), fsync('db'), rm('db/old')))
T('rename to a backup, write, fsync, unlink the backup', lambda i: (ren(f'd/f{i}', f'd/f{i}~'), put(f'd/f{i}', 1), rm(f'd/f{i}~')))
T('git: fsync, link into another directory, unlink', lambda i: (put('tmp/o', 1), ln('tmp/o', f'd/o{i}'), rm('tmp/o')))
T('maildir: fsync, link into another directory, unlink, fsync of that', lambda i: (put('tmp/m', 1), ln('tmp/m', f'd/m{i}'), rm('tmp/m'), fsync('d')))
T('maildir: fsync, rename into another directory, fsync of that', lambda i: (put(f'tmp/m{i}', 1), ren(f'tmp/m{i}', f'd/m{i}'), fsync('d')))
T('lock files made with link', lambda i: (put('d/l'), ln('d/l', 'd/lock'), rm('d/l'), app('d/wal'), rm('d/lock')))
T('move old files with link and unlink', lambda i: (ln(f'd/f{i}', f'e/m{i}'), rm(f'd/f{i}'), app('d/wal')))
T('rename old files with link and unlink', lambda i: (ln(f'd/f{i}', f'd/m{i}'), rm(f'd/f{i}'), fsync('d')))
T('move old files with rename', lambda i: (ren(f'd/f{i}', f'e/m{i}'), app('d/wal')))
T('nix store optimise', lambda i: (ln(f'd/f{i}', f'b2/{i}'), ln(f'b2/{i}', 'tmp/l'), ren('tmp/l', f'e/f{i}'), wal()))
T('ostree: rename a link to an old file over another one, fsync it', lambda i: (ln(f'd/f{i}', 'tmp/l'), ren('tmp/l', f'e/f{i}'), fsync(f'e/f{i}')))
T('cp -al', lambda i: (ln(f'b1/f{i}', f'b2/f{i}'), wal()))
T('remove two of three links', lambda i: (rm(f'b0/f{i}'), rm(f'b1/f{i}'), app('b1/wal')))
T('remove two of three links, fsync of a directory', lambda i: (rm(f'b0/f{i}'), rm(f'b1/f{i}'), fsync('b1')))
T('unlink, fsync of the directory', lambda i: (rm(f'e/f{i}'), fsync('e')))
T('database journal', lambda i: (put('db/j', 1), fsync('db'), app('db/db'), rm('db/j')))
T('recycle log segments', lambda i: (wal(), ren(f'd/f{i}', f'd/s{i}'), fsync(f'd/s{i}'), fsync('d'), app(f'd/s{i}')))
T('rotate logs', lambda i: (ren('d/log', f'd/log{i}'), put('d/log', 1), app(f'd/log{i}')), setup=lambda: put('d/log'))
T('rotate logs into another directory', lambda i: (ren(f'd/f{i}', f'e/g{i}'), put(f'd/f{i}', 1)))
T('make and remove directories', lambda i: (mk(f'tmp/{i}'), put(f'tmp/{i}/a', 1), rm(f'tmp/{i}/a'), rmdir(f'tmp/{i}'), wal()))
T('exchange old files of two directories', lambda i: (ren(f'd/f{i}', f'e/f{i}', 2), wal()))
T('exchange a file with a new one, unlink that, fsync of the directory', lambda i: (put('d/n', 1), ren('d/n', 'd/f0', 2), rm('d/n'), fsync('d')))
T('exchange a directory with a new one', lambda i: (mk('d/n'), put('d/n/x', 1), ren('d/n', 'd/v', 2), rm('d/n/x'), rmdir('d/n'), fsync('d')), setup=lambda: (mk('d/v'), put('d/v/x')))
T('rename a new directory over an old empty one, fsync of the parent', lambda i: (mk('d/n'), put('d/n/x', 1), ren('d/n', f'd/v{i}'), fsync('d')), N, setup=lambda: [mk(f'd/v{i}') for i in range(N)]) # upstream: none, but what was moved or removed from the old one can come back
T('rename with a whiteout', lambda i: (ren(f'd/f{i}', f'd/g{i}', 4), wal()))
T('write, fsync, truncate, rename over an old file', lambda i: (put('d/t', 1, 70000), os.truncate(P('d/t'), 5000), ren('d/t', f'd/f{i}'), wal()), 1)
T('chmod, evict, append, fsync a file with other names', lambda i: (os.chmod(P(f'd/f{i}'), 0o600), evict(), app(f'd/f{i}')))
T('fsync a changed directory, evict it, append to and fsync an old file in it', lambda i: (put(f'd/n{i}'), fsync('d'), os.chmod(P(f'd/f{i}'), 0o600), evict(), app(f'd/f{i}')), N // 2) # upstream: a directory that was evicted commits at its own fsync
T('the same with a rename', lambda i: (put(f'd/n{i}'), fsync('d'), os.chmod(P(f'd/f{i}'), 0o600), evict(), ren(f'd/f{i}', f'd/r{i}'), wal()), N // 2)
T('unlink evicted files, fsync of the directory', lambda i: (os.chmod(P(f'd/f{i}'), 0o600), evict(), rm(f'd/f{i}'), fsync('d')), N) # upstream: half as many, but it loses a file if a link into another directory came first
T('unlink evicted files', lambda i: (os.chmod(P(f'd/f{i}'), 0o600), evict(), rm(f'd/f{i}'), app('b0/wal')))
T('rename a file into a new directory, write one with the old name, fsync it', lambda i: (mk(f'e/{i}'), ren(f'd/f{i}', f'e/{i}/f'), put(f'd/f{i}', 1)), N) # upstream loses the renamed file
T('replace a file, sometimes with an fsync', lambda i: (put('d/t', i % 2 == 0), ren('d/t', 'd/conf'), wal()), N // 2) # upstream loses the name
sys.exit(bad != 0)
P
python3 -I /tmp/commits.py
