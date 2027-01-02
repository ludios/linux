#!/usr/bin/env python3
"""Random fsync + power failure tester for btrfs. run-crashfuzz starts it, as root in a VM; results go to /out.

usage: crashfuzz.py SECONDS WORKERS SEED [key=value ...]   random search; shortens the op lists that fail and saves them as case-*.json
       crashfuzz.py replay CASE...                         run saved op lists, print each step, keep a tree dump of each crash image

Each iteration: mkfs, ops, sync, more ops, fsync, copy the image, mount the copy (which replays the log), compare it with a model of
what must and what may be there, btrfs check. The disk right after an fsync is what a power failure would leave, as nothing writes later.
All ops of an iteration run one after the other, so this finds no races. If the kernel panics, the last ops are in worker*.ops, which
can be replayed, too.

Options: WEIGHT_NAME=N (see Gen) for how often an op comes; mkfs=KIND,... (see MKFS); min=N (6) to shorten and save up to N failures
of a kind per worker; skip=KIND,... to do that for none of these kinds; dup=1 to report a renamed file that has both names (a known open bug that hides others);
deep=1 to demand that an fsync of a directory saves all that is new below new directories; sizes=1 to check sizes of unsynced files;
hold=P (0.3) for the share of iterations that keep everything open that is unlinked or replaced.

Exit status 1 if there was a failure of a kind that isn't in KNOWN, or an error of this script.
"""
import ctypes, errno, re, fcntl, hashlib, json, os, random, stat, struct, subprocess, sys, time, copy, traceback

libc = ctypes.CDLL(None, use_errno=True)
LOOP_SET_FD, LOOP_CLR_FD, LOOP_CTL_ADD = 0x4C00, 0x4C01, 0x4C80
FICLONERANGE = 0x4020940D
SUBVOL_CREATE, SNAP_DESTROY, INO_LOOKUP = 0x5000940E, 0x5000940F, 0xD0009412
KEEP, PUNCH, ZERO = 1, 2, 16
# Open bugs in "Btrfs changes from 6.18 to 7.3.md": a deleted file, a removed name of a file, or data that was truncated away comes back.
KNOWN = {'OLD_FILE_BACK', 'STALE_NAME_F', 'DUPNAME', 'OLD_TAIL', 'ODD_CSUM', 'AFTER_XCHG', 'AFTER_WHITE', 'AFTER_REPLACE'}
# And these lose a file or a name. After an exchange or a rename with a whiteout, any such loss counts as the open bug; after a rename over a file that
# has other names, only that of this file or name. xchg=0 white=0 link=0 mlink=0 hl=0 avoids them all.
LOSS = {'LOST_INODE', 'LOST_DEEP', 'LOST_NAME', 'WRONG_NAME', 'LOST_NAME_F'}
IMG = 256 << 20

def sysc(name, *a):
    ctypes.set_errno(0)
    r = getattr(libc, name)(*a)
    if r < 0:
        e = ctypes.get_errno(); raise OSError(e, os.strerror(e), name)
    return r

def mount(dev, d, opts): sysc('mount', dev.encode(), d.encode(), b'btrfs', ctypes.c_ulong(1024), opts.encode())  # MS_NOATIME
def umount(d): sysc('umount2', d.encode(), 0)
def renameat2(a, b, fl): sysc('renameat2', -100, a.encode(), -100, b.encode(), fl)
def fallocate(fd, mode, off, ln): sysc('fallocate', fd, mode, ctypes.c_longlong(off), ctypes.c_longlong(ln))

def sparse_copy(src, dst):
    s = os.open(src, os.O_RDONLY); d = os.open(dst, os.O_RDWR | os.O_CREAT | os.O_TRUNC, 0o600)
    size = os.fstat(s).st_size; os.ftruncate(d, size); pos = 0
    while pos < size:
        try: a = os.lseek(s, pos, os.SEEK_DATA)
        except OSError: break
        b = os.lseek(s, a, os.SEEK_HOLE)
        while a < b:
            buf = os.pread(s, min(1 << 20, b - a), a); os.pwrite(d, buf, a); a += len(buf)
        pos = b
    os.close(s); os.close(d)

class Fail(Exception):
    def __init__(self, kind, msg, what=()): self.kind, self.msg, self.what = kind, msg, set(what)
    def __str__(self): return f'{self.kind}: {self.msg}'

class State:
    """Namespace and inode contents at one moment. Values are immutable, so that copies are shallow."""
    __slots__ = ('dirs', 'ino')
    def __init__(self, dirs, ino): self.dirs, self.ino = dirs, ino
    def copy(self): return State({k: dict(v) for k, v in self.dirs.items()}, {k: dict(v) for k, v in self.ino.items()})
    def names(self, i): return {(d, n) for d, e in self.dirs.items() for n, x in e.items() if x == i}

def subvol_id(path):
    fd = os.open(path, os.O_RDONLY | os.O_DIRECTORY)
    try:
        b = bytearray(struct.pack('=QQ', 0, 256) + bytes(4080)); fcntl.ioctl(fd, INO_LOOKUP, b); return 'v%d' % struct.unpack('=Q', b[:8])
    finally: os.close(fd)

def scan(root):
    dirs, ino, bad = {}, {}, []
    def attrs(p):
        return {n: os.getxattr(p, n, follow_symlinks=False) for n in os.listxattr(p, follow_symlinks=False) if n.startswith('user.')}
    def walk(p, i):
        dirs[i] = {}
        for n in sorted(os.listdir(p)):
            q = p + '/' + n
            try: st = os.lstat(q)
            except OSError as e: bad.append(('STAT', f'{q}: {e}')); continue
            x = st.st_ino
            if stat.S_ISDIR(st.st_mode) and x == 256:
                x = subvol_id(q); dirs[i][n] = x; ino[x] = {'t': 'v'}; continue
            dirs[i][n] = x
            if x in ino:
                if ino[x]['t'] == 'd': bad.append(('DIRDUP', f'directory {x} seen again at {q}'))
                continue
            if stat.S_ISDIR(st.st_mode):
                ino[x] = {'t': 'd', 'm': st.st_mode & 0o777, 'x': attrs(q)}; walk(q, x)
            elif stat.S_ISLNK(st.st_mode): ino[x] = {'t': 'l', 'c': os.readlink(q).encode(), 'nl': st.st_nlink}
            elif stat.S_ISREG(st.st_mode):
                try:
                    with open(q, 'rb') as f: c = f.read()
                except OSError as e: bad.append(('READ', f'{q}: {e}')); c = b''
                if len(c) != st.st_size: bad.append(('READ', f'{q}: size {st.st_size}, read {len(c)}'))
                ino[x] = {'t': 'f', 'c': c, 'm': st.st_mode & 0o777, 'x': attrs(q), 'nl': st.st_nlink}
            else: ino[x] = {'t': 's', 'm': st.st_mode & 0o777, 'nl': st.st_nlink}
    ino[256] = {'t': 'd', 'm': os.lstat(root).st_mode & 0o777, 'x': attrs(root)}
    walk(root, 256)
    s = State(dirs, ino)
    for i, v in ino.items():
        if 'nl' in v and v['nl'] != len(s.names(i)): bad.append(('NLINK', f'inode {i}: st_nlink {v["nl"]}, names {s.names(i)}'))
    return s, bad

class Run:
    """One iteration on its own image. ops is a list of lists; an op that the kernel refuses is skipped."""
    def __init__(self, w, cfg, verbose=False):
        self.w, self.cfg, self.v = w, cfg, verbose
        self.fds, self.held, self.logged, self.commits, self.done = {}, [], 0, 0, []
        w.ops.seek(0); w.ops.truncate(); w.ops.write(json.dumps(cfg) + '\n')
        w.fresh(cfg['mkfs']); w.attach('live'); w.mount(cfg['mnt'])
        self.S = scan(w.mnt)[0]; self.reset()
        self.k = 0
    def reset(self):
        self.hist = [self.S.copy()]; self.t = {}       # t: inode or directory -> state index of its last fsync
        self.texist = {i: 0 for i in self.S.ino}       # inode -> index from which it must exist
        self.tdeep, self.sync_at = {}, 0                # inode -> index from which it must exist with deep=1; index of the last sync
        self.ver = {}                                   # inode -> index of the last data change
        self.xchg = self.white = False                  # was there such an op since the last commit?
        self.replaced = set()                           # inodes that lost a name to a rename and had others, and these names
        for i in self.S.ino: self.t[i] = 0
    def p(self, path): return self.w.mnt + ('/' + path if path else '')
    def look(self, path):
        i = 256
        for n in path.split('/') if path else []: i = self.S.dirs[i][n]
        return i
    def parent(self, path):
        d, _, n = path.rpartition('/'); d = self.look(d)
        if d not in self.S.dirs: raise KeyError(path)       # in a subvolume, which the model doesn't look into
        return d, n
    def close(self):
        for fd, _ in self.fds.values(): os.close(fd)
        for fd in self.held: os.close(fd)
        self.fds, self.held = {}, []
    def hold(self, path):                               # with hold, what loses a name stays open, so that its inode outlives its last name
        if self.cfg.get('hold') and os.path.lexists(path): self.held.append(os.open(path, os.O_PATH | os.O_NOFOLLOW))
    def drop(self, d, n):
        x = self.S.dirs[d].pop(n)
        if x in self.S.dirs: del self.S.dirs[x]
        if not self.S.names(x): self.S.ino.pop(x, None)
    def replace(self, d, n):
        x = self.S.dirs[d][n]; self.drop(d, n)
        if x in self.S.ino: self.replaced |= {x, (d, n)}
    def setc(self, i, c):
        self.S.ino[i]['c'] = bytes(c); self.ver[i] = len(self.hist)
    def do(self, op):
        self.w.ops.write(json.dumps(op) + '\n')
        try: self.do1(op)
        except (OSError, KeyError) as e:
            if op[0] == 'crash' or getattr(e, 'errno', 0) in (errno.EIO, errno.EROFS, errno.EUCLEAN): raise Fail('ERROR', f'{op}: {e!r}')
            if self.v: print('   skip', op, e)
            return False
        self.hist.append(self.S.copy()); self.done.append(op)
        if self.v: print('  ', op); self.mark(op)
        return True
    def mark(self, op):
        try: open('/sys/kernel/tracing/trace_marker', 'w').write('AFTER ' + ' '.join(map(str, op)) + '\n')
        except OSError: pass
    def patch(self, i, off, data):
        if not data: return
        c = bytearray(self.S.ino[i]['c']); c.extend(bytes(max(0, off - len(c)))); c[off:off + len(data)] = data; self.setc(i, c)
    def do1(self, op):
        S, P, k = self.S, self.p, op[0]
        self.k += 1; fill = bytes([33 + self.k % 90])
        if k == 'creat':
            d, n = self.parent(op[1]); fd = os.open(P(op[1]), os.O_RDWR | os.O_CREAT | os.O_EXCL, 0o644)
            x = os.fstat(fd).st_ino; S.dirs[d][n] = x; S.ino[x] = {'t': 'f', 'c': b'', 'm': 0o644, 'x': {}}
            if op[2]: os.pwrite(fd, fill * op[2], 0); self.patch(x, 0, fill * op[2])
            os.close(fd)
        elif k == 'tmplink':
            d, n = self.parent(op[1]); fd = os.open(P(op[1].rpartition('/')[0]), os.O_RDWR | getattr(os, 'O_TMPFILE'), 0o644)
            try:
                if op[2]: os.pwrite(fd, fill * op[2], 0)
                if op[3]: os.fsync(fd)
                os.link(f'/proc/self/fd/{fd}', P(op[1]), follow_symlinks=True)
                x = os.fstat(fd).st_ino; S.dirs[d][n] = x; S.ino[x] = {'t': 'f', 'c': b'', 'm': 0o644, 'x': {}}; self.patch(x, 0, fill * op[2])
            finally: os.close(fd)
        elif k == 'mkdir':
            d, n = self.parent(op[1]); os.mkdir(P(op[1]), 0o755); x = os.lstat(P(op[1])).st_ino
            S.dirs[d][n] = x; S.dirs[x] = {}; S.ino[x] = {'t': 'd', 'm': 0o755, 'x': {}}
        elif k == 'symlink':
            d, n = self.parent(op[1]); os.symlink(op[2], P(op[1])); x = os.lstat(P(op[1])).st_ino
            S.dirs[d][n] = x; S.ino[x] = {'t': 'l', 'c': op[2].encode()}
        elif k == 'fifo':
            d, n = self.parent(op[1]); os.mkfifo(P(op[1]), 0o600); x = os.lstat(P(op[1])).st_ino
            S.dirs[d][n] = x; S.ino[x] = {'t': 's', 'm': 0o600}
        elif k == 'subvol':
            d, n = self.parent(op[1]); fd = os.open(P(op[1].rpartition('/')[0]), os.O_RDONLY)
            try: fcntl.ioctl(fd, SUBVOL_CREATE, bytearray(struct.pack('=q4088s', 0, n.encode())))
            finally: os.close(fd)
            x = subvol_id(P(op[1])); S.dirs[d][n] = x; S.ino[x] = {'t': 'v'}
        elif k == 'delsubvol':
            d, n = self.parent(op[1]); fd = os.open(P(op[1].rpartition('/')[0]), os.O_RDONLY)
            try: fcntl.ioctl(fd, SNAP_DESTROY, bytearray(struct.pack('=q4088s', 0, n.encode())))
            finally: os.close(fd)
            self.drop(d, n)
        elif k in ('unlink', 'rmdir'):
            d, n = self.parent(op[1]); self.hold(P(op[1])); (os.unlink if k == 'unlink' else os.rmdir)(P(op[1])); self.drop(d, n)
        elif k == 'link':
            i = self.look(op[1]); d, n = self.parent(op[2]); os.link(P(op[1]), P(op[2]), follow_symlinks=False); S.dirs[d][n] = i
        elif k == 'mlink':                              # path, dir, count: long names, so that extrefs are needed with small nodes
            i, d = self.look(op[1]), self.look(op[2])
            for j in range(op[3]):
                n = 'L%02d' % j + 'x' * 200
                try: os.link(P(op[1]), P(op[2]) + '/' + n, follow_symlinks=False)
                except FileExistsError: continue
                S.dirs[d][n] = i
        elif k == 'munlink':                            # dir, first, step
            d = self.look(op[1])
            for n in sorted(x for x in S.dirs[d] if x.startswith('L'))[op[2]::op[3]]: self.hold(P(op[1]) + '/' + n); os.unlink(P(op[1]) + '/' + n); self.drop(d, n)
        elif k == 'rename':
            i = self.look(op[1]); sd, sn = self.parent(op[1]); d, n = self.parent(op[2])
            self.hold(P(op[2])); os.rename(P(op[1]), P(op[2]))
            if S.dirs[d].get(n) != i:
                if n in S.dirs[d]: self.replace(d, n)
                del S.dirs[sd][sn]; S.dirs[d][n] = i
        elif k == 'xchg':
            a, (sd, sn), b, (d, n) = self.look(op[1]), self.parent(op[1]), self.look(op[2]), self.parent(op[2])
            renameat2(P(op[1]), P(op[2]), 2); S.dirs[sd][sn] = b; S.dirs[d][n] = a; self.xchg = True
        elif k == 'white':                              # rename that leaves a whiteout, as overlayfs does it
            i = self.look(op[1]); sd, sn = self.parent(op[1]); d, n = self.parent(op[2])
            self.hold(P(op[2])); renameat2(P(op[1]), P(op[2]), 4)
            if S.dirs[d].get(n) != i:
                if n in S.dirs[d]: self.replace(d, n)
                self.white = True; S.dirs[d][n] = i; st = os.lstat(P(op[1])); S.dirs[sd][sn] = st.st_ino; S.ino[st.st_ino] = {'t': 's', 'm': st.st_mode & 0o777}
        elif k in ('write', 'dwrite', 'swrite'):
            i = self.look(op[1])
            if S.ino[i]['t'] != 'f': raise KeyError
            fl = {'write': 0, 'dwrite': os.O_DIRECT, 'swrite': os.O_DSYNC}[k]
            fd = os.open(P(op[1]), os.O_WRONLY | fl)
            try:
                if k == 'dwrite':
                    import mmap
                    m = mmap.mmap(-1, op[3]); m.write(fill * op[3]); got = os.pwritev(fd, [m], op[2]); m.close()
                    if got != op[3]: raise RuntimeError('short dio')
                else: os.pwrite(fd, fill * op[3], op[2])
            finally: os.close(fd)
            self.patch(i, op[2], fill * op[3])
            if k == 'swrite': self.synced(i)
        elif k == 'trunc':
            i = self.look(op[1])
            if S.ino[i]['t'] != 'f': raise KeyError
            os.truncate(P(op[1]), op[2]); c = S.ino[i]['c'][:op[2]]; self.setc(i, c + bytes(op[2] - len(c)))
        elif k == 'falloc':                             # path, mode, off, len
            i = self.look(op[1])
            if S.ino[i]['t'] != 'f': raise KeyError
            fd = os.open(P(op[1]), os.O_RDWR)
            try: fallocate(fd, op[2], op[3], op[4])
            finally: os.close(fd)
            c, a, b = bytearray(S.ino[i]['c']), op[3], op[3] + op[4]
            if not op[2] & KEEP and b > len(c): c.extend(bytes(b - len(c)))
            if op[2] & (PUNCH | ZERO): e = min(b, len(c)); c[a:e] = bytes(max(0, e - a))
            self.setc(i, c)
        elif k == 'clone':                              # src, soff, dst, doff, len
            i, j = self.look(op[1]), self.look(op[3])
            if S.ino[i]['t'] != 'f' or S.ino[j]['t'] != 'f': raise KeyError
            s, t = os.open(P(op[1]), os.O_RDONLY), os.open(P(op[3]), os.O_RDWR)
            try: fcntl.ioctl(t, FICLONERANGE, struct.pack('=qQQQ', s, op[2], op[5], op[4]))
            finally: os.close(s); os.close(t)
            data = S.ino[i]['c'][op[2]:op[2] + op[5]] if op[5] else S.ino[i]['c'][op[2]:]
            self.patch(j, op[4], data)
        elif k == 'setx':
            i = self.look(op[1]); v = op[3].encode() if isinstance(op[3], str) else b'v' * op[3]; os.setxattr(P(op[1]), 'user.' + op[2], v, follow_symlinks=False)
            S.ino[i]['x'] = {**S.ino[i]['x'], 'user.' + op[2]: v}
        elif k == 'rmx':
            i = self.look(op[1]); os.removexattr(P(op[1]), 'user.' + op[2], follow_symlinks=False)
            S.ino[i]['x'] = {a: b for a, b in S.ino[i]['x'].items() if a != 'user.' + op[2]}
        elif k == 'chmod':
            i = self.look(op[1])
            if 'm' not in S.ino[i]: raise KeyError
            os.chmod(P(op[1]), op[2]); S.ino[i]['m'] = op[2]
        elif k == 'flush':                              # write the data back, without a commit
            i = self.look(op[1])
            if S.ino[i]['t'] != 'f': raise KeyError
            fd = os.open(P(op[1]), os.O_RDONLY); sysc('sync_file_range', fd, ctypes.c_longlong(0), ctypes.c_longlong(0), 7); os.close(fd)
        elif k == 'dropcache':
            with open('/proc/sys/vm/drop_caches', 'w') as f: f.write('2' if len(op) < 2 else str(op[1]))
        elif k == 'open':                               # slot, path
            i = self.look(op[2])
            if S.ino[i]['t'] not in 'df': raise KeyError
            fd = os.open(P(op[2]), os.O_RDONLY)
            if op[1] in self.fds: os.close(self.fds[op[1]][0])
            self.fds[op[1]] = (fd, i)
        elif k == 'fsyncfd':
            fd, i = self.fds[op[1]]; os.fsync(fd); self.synced(i)
        elif k == 'fsync':
            i = self.look(op[1])
            if S.ino[i]['t'] not in 'df': raise KeyError
            fd = os.open(P(op[1]), os.O_RDONLY)
            try: os.fsync(fd)
            finally: os.close(fd)
            self.synced(i)
        elif k == 'sync':
            fd = os.open(self.w.mnt, os.O_RDONLY); sysc('syncfs', fd); os.close(fd)
            for i in S.ino: self.t[i] = self.texist[i] = len(self.hist)
            self.xchg = self.white = False; self.replaced = set()
            self.sync_at = len(self.hist)
        elif k == 'commit':                             # commit the transaction without flushing data
            fd = os.open(self.w.mnt, os.O_RDONLY); b = bytearray(8)
            try: fcntl.ioctl(fd, 0x80089418, b); fcntl.ioctl(fd, 0x40089416, bytes(b))
            finally: os.close(fd)
            self.xchg = self.white = False; self.replaced = set()
        elif k == 'crash': self.crash()
        else: raise RuntimeError(f'unknown op {op}')
    def synced(self, i):
        at = len(self.hist)                             # index that the state after this op gets
        self.t[i] = at; self.texist[i] = at
        for x in self.S.dirs.get(i, {}).values(): self.texist[x] = at
        if self.cfg.get('deep') and i in self.S.dirs:   # btrfs also logs everything new below new directories
            todo = [i]; old = self.hist[self.sync_at].ino
            while todo:
                for x in self.S.dirs[todo.pop()].values():
                    self.tdeep[x] = at
                    if x in self.S.dirs and x not in old: todo.append(x)
    def crash(self):
        w = self.w; self.hist.append(self.S.copy())
        with open(w.img('live'), 'rb') as f: f.seek(65536 + 96); lr = struct.unpack('<Q', f.read(8))[0]
        if lr: self.logged += 1
        else: self.commits += 1
        sparse_copy(w.img('live'), w.img('crash'))
        if os.environ.get('DUMP'):
            with open(f'{os.environ["DUMP"]}.{self.commits + self.logged}.dump', 'w') as f: subprocess.run(['btrfs', 'inspect-internal', 'dump-tree', w.img('crash')], stdout=f, stderr=f)
        live, bad = scan(w.mnt)
        if bad: raise Fail('LIVE-' + bad[0][0], bad[0][1])
        self.same(live)
        self.close(); w.umount(); w.detach()
        os.rename(w.img('crash'), w.img('live')); w.attach('live')
        try: w.mount(self.cfg['mnt'])
        except OSError as e: raise Fail('MOUNT', str(e))
        R, bad = scan(w.mnt)
        self.open_bug = None; shown = ' | recovered: ' + self.show(R) + ' | before: ' + self.show(self.S)
        try:
            if bad: raise Fail(*bad[0])
            self.verify(R)
        except Fail as f:
            open_bug = 'XCHG' if self.xchg else 'WHITE' if self.white else 'REPLACE' if f.what & self.replaced else None
            if f.kind not in LOSS or not open_bug: f.msg += shown; raise
            self.open_bug = Fail('AFTER_' + open_bug, str(f))      # the kernel log and btrfs check come first
        w.splat()
        if self.v: print('   after the crash:', self.show(R), {i: (len(v['c']), [(b, v['c'][b], v['c'][min(b + 4095, len(v['c']) - 1)]) for b in range(0, len(v['c']), 4096)]) for i, v in R.ino.items() if v['t'] == 'f'})
        w.umount()
        w.fsck()
        if self.open_bug: self.open_bug.msg += shown; raise self.open_bug
        w.mount(self.cfg['mnt'])
        self.S = R; self.reset()
        for v in R.ino.values(): v.pop('nl', None)
    def show(self, s):
        def f(i): return re.sub('x{50,}', '+', g(i))
        def g(i): return '{' + ' '.join(f'{n}:{x}' + (f(x) if x in s.dirs else f'({len(s.ino[x]["c"])})' if 'c' in s.ino[x] else '') for n, x in sorted(s.dirs[i].items())) + '}'
        return f(256)
    def same(self, live):
        if live.dirs != self.S.dirs: raise RuntimeError(f'model {self.show(self.S)} live {self.show(live)}')
        for i, v in self.S.ino.items():
            for a in v:
                if v[a] != live.ino[i][a]: raise RuntimeError(f'model and live differ: inode {i} {a} {self.done}')
    def fail(self, kind, msg, what=()):
        """An open bug is raised only after all other checks, so that it doesn't hide another one."""
        if kind not in KNOWN: raise Fail(kind, msg, what)
        self.open_bug = self.open_bug or Fail(kind, msg)
    def verify(self, R):
        H = self.hist; now = len(H) - 1; get = lambda s, d, n: s.dirs.get(d, {}).get(n)
        reach = set(R.ino)
        # existence of what was committed or fsynced, and not deleted since
        for i, a in self.texist.items():
            if i == 256: continue
            if all(i in s.ino for s in H[a:]) and i not in reach:
                raise Fail('LOST_INODE', f'inode {i} ({H[a].ino[i]["t"]}) durable since step {a}, names then {sorted(H[a].names(i))}, now {sorted(H[now].names(i))}', {i} | H[a].names(i))
        for i, a in self.tdeep.items():
            if all(i in s.ino for s in H[a:]) and i not in reach:
                raise Fail('LOST_DEEP', f'inode {i} ({H[a].ino[i]["t"]}) was below a directory fsynced in step {a}, names then {sorted(H[a].names(i))}, now {sorted(H[now].names(i))}', {i} | H[a].names(i))
        for i in reach:
            if not any(i in s.ino for s in H): raise Fail('UNKNOWN_INODE', f'{i}')
        # names, by directory
        for d in set(R.dirs) | {x for s in H for x in s.dirs}:
            a = self.t.get(d, 0)
            if d not in R.dirs: continue
            for n in set(R.dirs[d]) | {x for s in H[a:] for x in s.dirs.get(d, {})}:
                ok = {get(s, d, n) for s in H[a:]}
                got = get(R, d, n)
                if got not in ok:
                    raise Fail('LOST_NAME' if got is None else 'WRONG_NAME', f'dir {d} (t={a}) name {n}: {got}, allowed {ok}', {(d, n)})
        # names, by fsynced inode
        for i, a in self.t.items():
            if a == 0 or i not in H[a].ino and i not in R.ino: continue
            for d, n in H[a].names(i):
                ok = {get(s, d, n) for s in H[a:]}
                got = get(R, d, n)
                if got not in ok: self.fail('LOST_NAME_F' if got is None or get(H[now], d, n) == i else 'OLD_FILE_BACK', f'fsynced inode {i} (t={a}) name {d}/{n}: {got}, allowed {ok}', {i, (d, n)})
            for d, n in R.names(i):
                if not any(get(s, d, n) == i for s in H[a:]): self.fail('REMOVED_DIR' if i in R.dirs and i not in H[a].ino else 'STALE_NAME_F', f'fsynced inode {i} (t={a}) still has old name {d}/{n}')
        # a rename must not leave both names
        for i in reach:
            a = self.t.get(i, 0); most = max(len(s.names(i)) for s in H[a:])
            if i != 256 and len(R.names(i)) > most and self.cfg.get('dup'): self.fail('DUPNAME', f'inode {i} has {sorted(R.names(i))}, never had more than {most}')
        # contents
        for i, r in R.ino.items():
            gone = i not in H[now].ino                  # a deleted file that is back: any older version of it will do
            a = 0 if gone else self.t.get(i, 0)
            vs = [s.ino[i] for s in H[a:] if i in s.ino]
            if any(r['t'] != v['t'] for v in vs): raise Fail('TYPE', f'{i}')
            new = gone or i not in self.t               # never durable: may be empty
            if 'm' in r and r['m'] not in {v['m'] for v in vs}: raise Fail('MODE', f'inode {i} mode {r["m"]:o}, allowed {vs}')
            if r['t'] == 'l' and r['c'] != vs[-1]['c']: raise Fail('TARGET', f'{i} {r["c"]}')
            if 'x' in r:
                for x in set(r['x']) | {y for v in vs for y in v['x']}:
                    if r['x'].get(x) not in {v['x'].get(x) for v in vs}: raise Fail('XATTR', f'inode {i} (t={a}) {x}={r["x"].get(x)}, allowed {[v["x"].get(x) for v in vs]}')
            if r['t'] != 'f': continue
            if not new and self.ver.get(i, 0) <= a:
                if r['c'] != vs[-1]['c']: raise Fail('CONTENT', f'inode {i} (t={a}) differs: size {len(r["c"])} want {len(vs[-1]["c"])}, first difference at {next((j for j, (x, y) in enumerate(zip(r["c"], vs[-1]["c"])) if x != y), "end")}')
            else:
                had = 0 if new else len(vs[0]['c'])         # blocks past the durable size may still be unwritten
                for b in range(0, len(r['c']), 4096):
                    blk = r['c'][b:b + 4096]
                    if b + 4096 > had and not any(blk[max(0, had - b):]) and any(v['c'][b:b + 4096].ljust(4096, b'\0')[:max(0, had - b)] == blk[:max(0, had - b)] for v in vs): continue
                    if not any(v['c'][b:b + 4096].ljust(4096, b'\0')[:len(blk)] == blk for v in vs):
                        tail = any(0 < h - b < 4096 and v['c'][b:h] == blk[:h - b] for v in vs for h in ({len(v['c']) for v in vs} if new else {had}))
                        self.fail('OLD_TAIL' if tail else 'BLOCK', f'{had} {[(len(v["c"]), set(v["c"][b:b+4096])) for v in vs]} inode {i} (t={a}, new={new}) size {len(r["c"])} block {b}: {blk[:8]!r}..{blk[-8:]!r}')
                if len(r['c']) < min(len(v['c']) for v in vs) and not new: raise Fail('SHORT', f'inode {i} (t={a}) size {len(r["c"])}, never had less than {min(len(v["c"]) for v in vs)}')
                if len(r['c']) not in {len(v['c']) for v in vs} | {0} and self.cfg.get('sizes'): raise Fail('SIZE', f'inode {i} size {len(r["c"])}, allowed {[len(v["c"]) for v in vs]}')
    def finish(self):
        """Everything must still be deletable after replay."""
        def rm(p):
            for e in list(os.scandir(p)):
                if e.is_dir(follow_symlinks=False):
                    if e.stat(follow_symlinks=False).st_ino == 256:
                        fd = os.open(p, os.O_RDONLY); fcntl.ioctl(fd, SNAP_DESTROY, bytearray(struct.pack('=q4088s', 0, e.name.encode()))); os.close(fd)
                    else: rm(e.path); os.rmdir(e.path)
                else: os.unlink(e.path)
        try: rm(self.w.mnt)
        except OSError as e: raise Fail('RMFAIL', str(e))
        self.w.umount(); self.w.splat(); self.w.fsck()

MKFS = {'def': [], 'n4k': ['-n', '4096'], 'holes': ['-O', '^no-holes'], 'holes4k': ['-O', '^no-holes', '-n', '4096'], 'noext4k': ['-O', '^extref,^no-holes', '-n', '4096']}

class Worker:
    def __init__(self, n):
        self.n = n; self.dir = f'/dev/shm/w{n}'; self.mnt = f'/mnt/w{n}'; os.makedirs(self.dir, exist_ok=True); os.makedirs(self.mnt, exist_ok=True)
        c = os.open('/dev/loop-control', os.O_RDWR)
        try: fcntl.ioctl(c, LOOP_CTL_ADD, 20 + n)
        except OSError: pass
        os.close(c); self.dev = f'/dev/loop{20 + n}'; self.tmpl = {}
        self.kmsg = os.open('/dev/kmsg', os.O_RDONLY | os.O_NONBLOCK); os.lseek(self.kmsg, 0, os.SEEK_END); self.isup = self.isat = False
        self.ops = open(f'/out/worker{n}.ops', 'w', buffering=1)
    def img(self, x): return f'{self.dir}/{x}.img'
    def fresh(self, kind):
        self.reset()
        t = self.img('tmpl-' + kind)
        if kind not in self.tmpl:
            open(t, 'wb').close(); os.truncate(t, IMG)
            subprocess.run(['mkfs.btrfs', '-q', '-f', *MKFS[kind], t], check=True, stderr=subprocess.DEVNULL); self.tmpl[kind] = t
        sparse_copy(t, self.img('live'))
    def attach(self, x):
        f, l = os.open(self.img(x), os.O_RDWR), os.open(self.dev, os.O_RDWR)
        for _ in range(500):
            try: fcntl.ioctl(l, LOOP_SET_FD, f); break
            except OSError as e:
                if e.errno != errno.EBUSY: raise
                time.sleep(0.002)
        else: raise RuntimeError('loop busy')
        os.close(f); os.close(l); self.isat = True
    def detach(self):
        l = os.open(self.dev, os.O_RDWR); fcntl.ioctl(l, LOOP_CLR_FD, 0); os.close(l); self.isat = False
    def mount(self, opts): mount(self.dev, self.mnt, opts); self.isup = True
    def umount(self):
        for _ in range(200):
            try: umount(self.mnt); break
            except OSError as e:
                if e.errno != errno.EBUSY: raise
                time.sleep(0.005)
        else: raise RuntimeError('busy')
        self.isup = False
    def reset(self):
        if self.isup: self.umount()
        if self.isat: self.detach()
    def splat(self, quiet=False):
        out = []
        while True:
            try: out.append(os.read(self.kmsg, 8192).decode(errors='replace').split('\n')[0].split(';', 1)[-1])
            except BlockingIOError: break
            except OSError as e:
                if e.errno != errno.EPIPE: raise
        for l in out:
            if 'MAX_LOCKDEP_KEYS too low' in l or 'print_bfs_bug' in l: continue    # lockdep's tables are full after some hundred mounts, and it turns itself off
            m = re.search(r'PID: (\d+)|python3/(\d+)$', l)     # a warning in another worker's system call is not ours
            if m and (p := int(m[1] or m[2])) != os.getpid():
                try:
                    if open(f'/proc/{p}/comm').read() == 'python3\n': continue
                except OSError: pass
            if any(x in l for x in ('WARNING:', 'BUG:', 'kernel BUG', 'KASAN', 'UBSAN', 'possible circular', 'possible recursive', 'suspicious RCU', 'INFO: task', 'assertion failed')) or f'device loop{20 + self.n}' in l and any(x in l for x in ('corrupt', 'BTRFS critical', 'BTRFS error', 'BTRFS: error', 'BTRFS warning', 'aborted')):
                if quiet: return l
                raise Fail('SPLAT', l)
    def fsck(self):
        while True:                                         # it looks at all loop devices, and fails if another worker detaches one
            r = subprocess.run(['btrfs', 'check', self.img('live')], capture_output=True, text=True)
            if 'could not check mount status' not in r.stderr: break
        # 'Missing (file) extent item' and 'odd csum item' are wrong for a clone of a part of a prealloc extent
        usual = ('Opening', 'Checking', 'UUID', '[', 'found', 'total', 'btree', 'file data', ' referenced', 'cache and', 'no error', 'Missing file extent item', 'Missing extent item in extent tree')
        rest = [l for l in (r.stderr + r.stdout).splitlines() if l.strip() and not l.startswith(usual)]
        odd = rest and all(re.search(r' errors 800, odd csum item$|^ERROR: errors found in fs roots$', l) for l in rest)
        if r.returncode or rest: raise Fail('ODD_CSUM' if odd else 'FSCK', f'status {r.returncode}: ' + ' / '.join(rest)[:400])

class Gen:
    """Makes the next op from the model's current state."""
    NAMES = 'abcde'
    SIZES = [0, 0, 100, 3000, 4096, 5000, 8192, 12288, 20000, 65536, 70000]
    OFFS = [0, 0, 0, 100, 4096, 8192, 10000, 16384, 40960, 65536]
    def __init__(self, rng, opts):
        self.r = rng; self.o = opts
        self.w = dict(creat=10, mkdir=5, unlink=7, rmdir=3, link=12, rename=16, xchg=5, white=2, write=6, trunc=3, falloc=2, clone=2, setx=2, rmx=1, chmod=1,
                      symlink=1, fifo=.5, mlink=.0, munlink=.0, tmplink=1, subvol=.4, delsubvol=.5, dwrite=1, swrite=.5, flush=2, dropcache=1.5, commit=0.3, open=3, fsyncfd=2, fsync=8, hl=6, over=3, overdir=2)
        for k, v in opts.items():
            if k in self.w: self.w[k] = float(v)
        self.q = []
        # each run emphasises some ops, so that the runs differ more
        for k in rng.sample(sorted(self.w), 5): self.w[k] *= 3
        self.names = self.NAMES[:rng.choice([3, 4, 5])]
    def paths(self, S, types):
        out = []
        def walk(i, p, depth):
            if S.ino[i]['t'] in types: out.append(p)
            for n, x in S.dirs.get(i, {}).items():
                if x in S.dirs: walk(x, p + '/' + n if p else n, depth + 1)
                elif S.ino[x]['t'] in types: out.append(p + '/' + n if p else n)
        walk(256, '', 0); return out
    def some(self, S, types, nonroot=True):
        t = self.r.choice(types); types = t if t in {v['t'] for v in S.ino.values()} else types     # 'ffl': twice as many files as links
        l = [p for p in self.paths(S, types) if (p or not nonroot) and (len(p) < 100 or self.r.random() < .1)]; return self.r.choice(l) if l else None
    def newp(self, S):
        d = self.some(S, 'd', False)
        if d.count('/') >= 2: d = ''
        return (d + '/' if d else '') + self.r.choice(self.names)
    def op(self, S, only=None):
        if self.q and not only: return self.q.pop(0)
        r = self.r; w = {k: v for k, v in self.w.items() if not only or k in only}
        while True:
            k = r.choices(list(w), list(w.values()))[0]
            if k in ('creat', 'tmplink'): o = [k, self.newp(S), r.choice(self.SIZES)] + ([r.randrange(2)] if k == 'tmplink' else [])
            elif k in ('mkdir', 'fifo', 'subvol'): o = [k, self.newp(S)]
            elif k == 'symlink': o = [k, self.newp(S), 'target' + r.choice(self.names)]
            elif k == 'unlink': o = [k, self.some(S, 'fls')]
            elif k == 'rmdir': o = [k, self.some(S, 'd')]
            elif k == 'delsubvol': o = [k, self.some(S, 'v')]
            elif k == 'link': o = [k, self.some(S, 'ffffls'), self.newp(S)]
            elif k == 'mlink': o = [k, self.some(S, 'f'), self.some(S, 'd', False), r.choice([3, 10, 18, 25, 40])]
            elif k == 'munlink': o = [k, self.some(S, 'd', False), r.randrange(4), r.choice([1, 2, 5])]
            elif k == 'rename': o = [k, self.some(S, r.choice(['f', 'd', 'fdlsv'])), self.newp(S)]
            elif k == 'over':                       # fsync a directory, then replace a file in it from another directory, and fsync something else
                dst = self.some(S, 'ffffdls')
                if not dst: continue
                d = dst.rpartition('/')[0]; src = self.newp(S) if r.random() < .7 else self.some(S, 'fls')
                if not src or src.rpartition('/')[0] == d or (src + '/').startswith(dst + '/'): continue
                self.q = ([['creat', src, r.choice([0, 100])]] if r.random() < .7 else []) + ([['dropcache', 2]] if r.random() < .3 else []) + [['rename', src, dst]]
                if r.random() < .7: o = self.newp(S); self.q += [['creat', o, 0], ['fsync', o]]
                o = ['fsync', d]
            elif k == 'overdir':                    # empty a directory, which may be open, and replace it with another one
                dst, src = self.some(S, 'd'), self.some(S, 'd')
                if not dst or not src or (src + '/').startswith(dst + '/') or (dst + '/').startswith(src + '/'): continue
                i = 256
                for n in dst.split('/'): i = S.dirs[i][n]
                fd = r.randrange(3); o = r.random() < .5; q = [['open', fd, dst]] if o else []
                for n, x in S.dirs[i].items():
                    to = next((p for p in (self.newp(S) for _ in range(9)) if not p.startswith(dst + '/')), 'z')
                    q.append(['rename', dst + '/' + n, to] if r.random() < .5 or S.dirs.get(x) or S.ino[x]['t'] == 'v' else ['rmdir' if x in S.dirs else 'unlink', dst + '/' + n])
                if r.random() < .3: q.append(['setx', dst, 'p', 'v%d' % r.randrange(100)])
                q.append(['rename', src, dst])
                if r.random() < .5: q.append(['rename', dst, self.newp(S)])
                if r.random() < .5: q.append(['fsyncfd', fd] if o and r.random() < .5 else ['fsync', self.some(S, r.choice('fd'), False)])
                q = [x for x in q if None not in x]; self.q = q[1:]; o = q[0]
            elif k == 'hl':                         # give a file more names, replace one of them, and fsync some directory or file
                dst = self.some(S, 'fffl')
                if not dst: continue
                src = self.newp(S)
                if src == dst: continue
                q = [['link', dst, self.newp(S)] for _ in range(r.choice([0, 1, 2]))] + [['creat', src, r.choice([0, 100])]] + ([['commit']] if r.random() < .1 else [])
                r.shuffle(q); q.append(['rename', src, dst])
                if r.random() < .5: q.append(['link', self.some(S, 'fffl'), self.newp(S)])
                if r.random() < .3: q.append(['unlink', self.some(S, 'fffl')])
                if r.random() < .7: q.append(['fsync', self.some(S, r.choice(['d', 'd', 'f']), False)])
                q = [x for x in q if None not in x]; self.q = q[1:]; o = q[0]
            elif k == 'white': o = [k, self.some(S, 'fdls'), self.newp(S)]
            elif k == 'xchg': o = [k, self.some(S, 'fdlsv'), self.some(S, 'fdlsv')]
            elif k in ('write', 'swrite'): o = [k, self.some(S, 'f'), r.choice(self.OFFS), r.choice(self.SIZES[2:])]
            elif k == 'dwrite': o = [k, self.some(S, 'f'), 4096 * r.randrange(8), 4096 * r.randrange(1, 6)]
            elif k == 'trunc': o = [k, self.some(S, 'f'), r.choice(self.SIZES)]
            elif k == 'falloc': o = [k, self.some(S, 'f'), r.choice([0, KEEP, PUNCH | KEEP, PUNCH | KEEP, ZERO, ZERO | KEEP]), r.choice(self.OFFS), r.choice(self.SIZES[2:])]
            elif k == 'clone': o = [k, self.some(S, 'f'), 4096 * r.randrange(4), self.some(S, 'f'), 4096 * r.randrange(8), 4096 * r.randrange(6)]
            elif k == 'setx': o = [k, self.some(S, 'fd', False), r.choice('pq'), 'v%d' % r.randrange(100) if r.random() < float(self.o.get('bigx', 0.9)) else r.choice([500, 1500, 2500, 3500, 7000, 9000, 14000])]
            elif k == 'rmx': o = [k, self.some(S, 'fd', False), r.choice('pq')]
            elif k == 'chmod': o = [k, self.some(S, 'fds'), r.choice([0o600, 0o700, 0o755])]
            elif k == 'flush': o = [k, self.some(S, 'f')]
            elif k == 'dropcache': o = [k, r.choice([2, 2, 3])]
            elif k == 'commit': o = [k]
            elif k == 'open': o = [k, r.randrange(3), self.some(S, 'ffffd', False)]
            elif k == 'fsyncfd': o = [k, r.randrange(3)]
            elif k == 'fsync': o = [k, self.some(S, r.choice(['f', 'f', 'd', 'fd']), False)]
            if None not in o: return o
            if only and k in only and len(only) == 1: return None

def execute(w, cfg, ops, verbose=False):
    """Returns (Fail or None, ops that succeeded)."""
    run = None; last = []; w.splat(quiet=True)
    try:
        run = Run(w, cfg, verbose)
        for op in ops: last = [op]; run.do(op)
        last = []
        run.close()
        if cfg.get('rm'): run.finish()
        else: w.umount()
        w.splat()
        return None, run.done
    except Fail as f:
        s = w.splat(quiet=True)
        if s and f.kind != 'SPLAT': f.msg += ' | dmesg: ' + s
        return f, run.done + last if run else ops
    finally:
        if run: run.close()
        w.reset()

def minimise(w, cfg, ops, kind, budget=60):
    end = time.time() + budget; best = None
    for name in ('rm', 'hold'):
        if cfg.get(name):
            c = {**cfg, name: 0}; f, d = execute(w, c, ops)
            if f and f.kind == kind: cfg, best, ops = c, f, d
    f, d = execute(w, cfg, ops)
    if not f or f.kind != kind: return cfg, ops, None
    best = f; changed = True
    while changed and time.time() < end:
        changed = False; n = max(1, len(ops) // 3)
        while n >= 1 and time.time() < end:
            i = len(ops) - n
            while i >= 0 and time.time() < end:
                t = ops[:i] + ops[i + n:]
                f, d = execute(w, cfg, t)
                if f and f.kind == kind and len(d) < len(ops): ops, best, changed = d, f, True; i = min(i, len(ops))
                i -= n
            n //= 2
    # smaller numbers, simpler options
    for m in ('def', 'n4k'):
        if cfg['mkfs'] == m: break
        c = {**cfg, 'mkfs': m}; f, d = execute(w, c, ops)
        if f and f.kind == kind: cfg, best = c, f; break
    if cfg['mnt'] != 'commit=300':
        c = {**cfg, 'mnt': 'commit=300'}; f, d = execute(w, c, ops)
        if f and f.kind == kind: cfg, best = c, f
    for i, op in enumerate(ops):
        if op[0] == 'creat' and op[2]:
            t = copy.deepcopy(ops); t[i][2] = 0; f, d = execute(w, cfg, t)
            if f and f.kind == kind: ops, best = t, f
    return cfg, ops, best

def canon(ops):
    """Names in order of appearance, so that equal cases look equal."""
    m = {}
    def c(p): return '/'.join(m.setdefault(x, (('abcdefghij'+'klmnopqrstuvwxyz')[len(m)] if len(m) < 26 else 'n%d' % len(m))) if x and x[0] != 'L' else x for x in p.split('/'))
    out = []
    for o in ops:
        o = list(o)
        for i in {'creat': [1], 'tmplink': [1], 'mkdir': [1], 'symlink': [1], 'fifo': [1], 'subvol': [1], 'delsubvol': [1], 'unlink': [1], 'rmdir': [1], 'link': [1, 2], 'mlink': [1, 2], 'rename': [1, 2], 'xchg': [1, 2], 'white': [1, 2], 'clone': [1, 3], 'open': [2], 'fsyncfd': [], 'dropcache': [], 'commit': [], 'sync': [], 'crash': []}.get(o[0], [1]): o[i] = c(o[i])
        out.append(o)
    return out

def search(n, seconds, seed, opts):
    w = Worker(n); rng = random.Random(f'{seed}-{n}'); end = time.time() + seconds; it = logged = commits = fails = nops = 0; kinds = {}; bad = False
    skip = opts.get('skip', '').split(',') if opts.get('skip') else []
    out = open(f'/out/worker{n}.log', 'w', buffering=1)
    while time.time() < end:
        it += 1
        cfg = {'mkfs': rng.choice(opts['mkfs'].split(',') if 'mkfs' in opts else ['def', 'def', 'n4k', 'n4k', 'holes', 'holes4k', 'noext4k']),
               'mnt': 'commit=300' + rng.choice(['', '', '', ',compress-force=zstd', ',nossd', ',max_inline=0']), 'rm': rng.random() < .3, 'hold': rng.random() < float(opts.get('hold', .3)), 'dup': int(opts.get('dup', 0)), 'deep': int(opts.get('deep', 0)), 'sizes': int(opts.get('sizes', 0))}
        g = Gen(rng, opts); run = None; w.splat(quiet=True); op = None; fail = None
        try:
            run = Run(w, cfg)
            for _ in range(rng.randrange(3, 14)): run.do(g.op(run.S, ('creat', 'mkdir', 'link', 'rename', 'write', 'falloc', 'setx', 'symlink', 'subvol', 'mlink')))
            op = ['sync']; run.do(op)
            for ep in range(rng.choice([1, 1, 2, 3])):
                for _ in range(rng.randrange(1, rng.choice([4, 8, 16, 25]))): op = g.op(run.S); nops += run.do(op)
                while True:
                    op = g.op(run.S, ('fsync',) if not run.fds or rng.random() < .7 else ('fsyncfd',))
                    if op and run.do(op): break
                op = ['crash']; run.do(op)
            op = ['rm']; run.close()
            if cfg['rm']: run.finish()
            else: w.umount()
            w.splat()
        except Fail as f: fail = f; done = run.done + ([op] if op != ['rm'] else [])
        except Exception:
            bad = True; out.write(f'TESTER ERROR seed {seed} worker {n} iteration {it}\n{traceback.format_exc()}\n{run and run.done} {op}\n')
        finally:
            if run: run.close(); logged += run.logged; commits += run.commits
            w.reset()
        if fail:
            fails += 1; kinds[fail.kind] = kinds.get(fail.kind, 0) + 1
            if kinds[fail.kind] <= int(opts.get('min', 6)) and fail.kind not in skip:
                try: c, o, b = minimise(w, cfg, done, fail.kind)
                except Exception: out.write('TESTER ERROR minimise: ' + traceback.format_exc()); bad = True; w.reset(); c, o, b = cfg, done, None
                o = canon(o); h = hashlib.sha1(json.dumps([[x[0]] + [y for y in x[1:] if isinstance(y, str)] for x in o]).encode()).hexdigest()[:8]
                with open(f'/out/case-{fail.kind}-{len(o):02d}-{h}.json', 'w') as f: json.dump({'cfg': c, 'ops': o, 'msg': str(b or fail)}, f)
                out.write(f'FAIL {fail.kind} it {it} {"min" if b else "NOT REPRODUCED"} {c}\n  {json.dumps(o)}\n  {b or fail}\n')
            else: out.write(f'FAIL {fail.kind} it {it} (not minimised) {str(fail)[:300]}\n')
    out.write(f'DONE worker {n}: {it} iterations, {nops} ops, {logged} crashes with a log, {commits} without, {fails} failures {kinds}\n')
    return 1 if bad or set(kinds) - KNOWN else 0

def main():
    if sys.argv[1] == 'replay':
        w = Worker(0); rc = 0
        for a in sys.argv[2:]:
            with open(a) as f: c = json.load(f) if a.endswith('.json') else {'cfg': json.loads(f.readline()), 'ops': [json.loads(l) for l in f]}
            os.environ['DUMP'] = os.path.splitext(a)[0]; print('==', a, c['cfg']); f, _ = execute(w, c['cfg'], c['ops'], True); print('  =>', f or 'ok', flush=True)
            if f and f.kind not in KNOWN: rc = 1
        return rc
    seconds, workers, seed = int(sys.argv[1]), int(sys.argv[2]), sys.argv[3]
    opts = dict(a.split('=', 1) for a in sys.argv[4:]); pids = []
    for n in range(workers):
        p = os.fork()
        if p == 0:
            rc = 1
            try: rc = search(n, seconds, seed, opts)
            except BaseException: open(f'/out/worker{n}.err', 'w').write(traceback.format_exc())
            finally: os._exit(rc)
        pids.append(p)
    return max(os.waitstatus_to_exitcode(os.waitpid(p, 0)[1]) != 0 for p in pids)

sys.exit(main())
