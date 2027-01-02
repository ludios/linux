#!/usr/bin/env python3
"""Power failures while many threads change and fsync the same few directories: is anything lost that was fsynced or committed?

Started by run-powerfail in a VM: powerfail.py SECONDS SEED [key=value ...]

A round runs powerfail-load.c on dm-log-writes: threads that create, write, rename over others, unlink, link, rmdir and fsync, directories that leave a parent
which is then deleted during an fsync below them, and in half of the rounds so little metadata space that evictions commit transactions. Then it makes the disk
as it was at 60 or so points of that log, and checks each: btrfs check, mount (log replay), names, contents, xattrs, link counts, sometimes a scrub, deleting
everything, btrfs check. The load's journal, in RAM, has the time of each operation's start and end, and a mark in the log after each fsync ties the two
together: what had returned before the last mark must be there, what had started before the next one may be. Of the writes that no flush had covered, all,
half or none reach the disk. Right after an fsync it is always none, as dm-log-writes logs them only with the next flush.

Options: what=replace|dirs|mix|early for the kind of load (early: two fsyncs of one file at a time); short=P (0.5) for the share of rounds with little
metadata space; balance=1 to balance all the time (short=0 then, as both together can abort the transaction after the mount, an open bug); load=N (15) seconds
of load and crashes=N (60) points per round; first=N last=N for which rounds (both included) (a seed gives the same configurations, not the same timing); save=N (2) failures
to keep with their journal and trees; and each option of the load and of mkfs that config() sets, such as hogs=3 nice=19 to have tasks lose the CPU in the
middle of an fsync, or race=0 for a kernel without "btrfs: fix deadlock between fsync and eviction of a deleted inode", which would hang.

Not in the load: truncate, reflinks, exchanges, whiteouts, snapshots, direct I/O, mmap, a second device. crashfuzz.py has most of them, one at a time.

guest.log has what each round did and found, rounds.jsonl the same as JSON. Exit status 1 if there was a failure of a kind that isn't in KNOWN, or an error of this script.
"""
import bisect, collections, ctypes, fcntl, json, mmap, os, random, re, shutil, stat, struct, subprocess, sys, threading, time, traceback
libc = ctypes.CDLL(None, use_errno=True); INF = 1 << 62
K_CREATE, K_NAME, K_WRITE, K_XATTR, K_FSYNC, K_SYNC, K_MARK, K_THREAD = range(1, 9)
FLUSH, FUA, DISCARD, MARK = 1, 2, 4, 8
M, S, T = '/mnt/test', '/mnt/scratch', '/sys/kernel/tracing'
# Open bugs in "Btrfs changes from 6.18 to 7.3.md". These lose no data: an old name is still there next to the new one, or a deleted file is back.
SOFT = {'STALE_NAME', 'DUPNAME', 'OLD_FILE_BACK'}
# XDIR_NAME: after a rename from another directory over a file, while another task logs the directory, neither file has the name. The new file must still have its
# old name. FSCK_BALANCE: in the middle of a balance, btrfs check finds wrong references before the mount, which finishes the relocation.
KNOWN = SOFT | {'XDIR_NAME', 'FSCK_BALANCE'}
opts = dict(x.split('=', 1) for x in sys.argv[3:])
def opt(k, d): return type(d)(opts.get(k, d))

def sh(*a, check=True, **k):
    r = subprocess.run(a, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, **k)
    if check and r.returncode: raise RuntimeError(f'{a}: {r.returncode}: {r.stdout}')
    return r.stdout.strip()
def mount(dev, d, o):
    if libc.mount(dev.encode(), d.encode(), b'btrfs', ctypes.c_ulong(1024), o.encode()): e = ctypes.get_errno(); raise OSError(e, os.strerror(e), 'mount')
def umount(d):
    for _ in range(400):
        if not libc.umount2(d.encode(), 0): return
        e = ctypes.get_errno()
        if e != 16: raise OSError(e, os.strerror(e), 'umount')
        time.sleep(.005)
    raise RuntimeError('umount: busy')
# dmsetup and `btrfs device scan --forget` as ioctls, as a new process takes long on a busy machine
dmc = os.open('/dev/mapper/control', os.O_RDWR); bctl = os.open('/dev/btrfs-control', os.O_RDWR)
def dm(nr, name, table=None):
    d = b''
    if table: start, n, kind, args = table.split(' ', 3); a = args.encode() + b'\0'; a += bytes(-len(a) % 8); d = struct.pack('<QQiI16s', int(start), int(n), 0, 40 + len(a), kind.encode()) + a
    b = bytearray(struct.pack('<6Ii3IQ128s129s7x', 4, 0, 0, 312 + len(d), 312, int(bool(table)), 0, 0, 0, 0, 0, name.encode(), b'') + d)
    fcntl.ioctl(dmc, 0xC138FD00 | nr, b); return struct.unpack('<Q', b[40:48])[0]
def dm_create(name, table):
    """Returns the path of the new device."""
    dev = dm(3, name); dm(9, name, table); dm(6, name); return f'/dev/dm-{os.minor(dev)}'
def dm_remove(name):
    for k in range(400):
        try: dm(4, name); return
        except OSError as e:
            if e.errno != 16 or k == 399: raise
        time.sleep(.005)
def forget():
    try: fcntl.ioctl(bctl, 0x50009405, bytearray(4096))
    except OSError as e:
        if e.errno != 16: raise
def out(*a): print(*a, flush=True)
kmsg = os.open('/dev/kmsg', os.O_RDONLY | os.O_NONBLOCK); os.lseek(kmsg, 0, os.SEEK_END)
def splat():
    """What the kernel complained about since the last call."""
    l = []
    while True:
        try: l.append(os.read(kmsg, 8192).decode(errors='replace').split('\n')[0].split(';', 1)[-1])
        except BlockingIOError: break
        except OSError as e:
            if e.errno != 32: raise
    return [x for x in l if any(y in x for y in ('WARNING:', 'BUG', 'Oops', 'KASAN', 'assertion failed', 'INFO: task', 'BTRFS error', 'BTRFS critical', 'BTRFS warning', 'BTRFS: error', 'Transaction aborted', 'I/O error', 'device-mapper: log-writes')) and 'logdev not found' not in x]

def wr(p, s, mode='w'):
    with open(p, mode) as f: f.write(s)
def ram_disk(name, mb):
    d = f'/sys/kernel/config/nullb/{name}'; os.mkdir(d)
    for k, v in dict(size=mb, memory_backed=1, discard=1, blocksize=512, irqmode=0, queue_mode=2, submit_queues=4, power=1).items(): wr(f'{d}/{k}', str(v))
    p = f'/dev/{name}'; return p if os.path.exists(p) else f'/dev/nullb{open(d + "/index").read().strip()}'
DATA, LOG, ORIGIN, COW = (ram_disk(*x) for x in (('pfdata', 1000), ('pflogd', 5000), ('pforigin', 1000), ('pfcow', 2000)))

# ---- events in the kernel
def probes():
    """Returns the probes that this kernel has. evicting: btrfs_iget_in_trans() met a deleted inode that is being evicted."""
    syms = {l.split()[2] for l in open('/proc/kallsyms') if ' btrfs' in l or '__wait_on_freeing' in l}; have = []
    want = [('evicting', 'btrfs_init_locked_inode_in_trans', 'r200', 'ret=$retval:s32 ino=+0($arg2):u64', 'ret == -2'), ('enoent', 'btrfs_iget_logging', 'r200', 'ret=$retval:s64 ino=$arg1:u64', 'ret == -2'),
            ('waitfree', '__wait_on_freeing_inode', 'p', '', ''), ('cstart', 'btrfs_commit_transaction', 'p', '', '')]
    try: os.mkdir(T + '/instances/pf')
    except FileExistsError: pass
    I = T + '/instances/pf/'; wr(I + 'trace_clock', 'mono'); wr(I + 'buffer_size_kb', '8192')
    for ev, sym, kind, args, filt in want:
        if sym not in syms: continue
        fd = os.open(T + '/kprobe_events', os.O_WRONLY | os.O_APPEND); os.write(fd, f'{kind}:pf/{ev} {sym} {args}\n'.encode()); os.close(fd); d = f'{I}events/pf/{ev}/'
        if filt: wr(d + 'filter', filt)
        wr(d + 'enable', '1'); have.append(ev)
    d = I + 'events/btrfs/btrfs_flush_space/'; wr(d + 'filter', 'state == 11'); wr(d + 'enable', '1'); wr(I + 'events/btrfs/btrfs_transaction_commit/enable', '1'); return have
def events():
    r = collections.defaultdict(list)
    for l in open(T + '/instances/pf/trace', errors='replace'):
        m = re.match(r'\s*(.*)-(\d+)\s+\[\d+\]\s+\S+\s+(\d+)\.(\d+): (\w+):(?:.* ino=(\d+))?', l)
        if m: r[m[5]].append((int(m[3]) * 10**9 + int(m[4]) * 1000, int(m[2]), m[1], int(m[6] or 0)))
    return r

# ---- what the load did
REC = struct.Struct('<7Q4IiHBB20s20s')
class Ino:
    __slots__ = ('n', 'dir', 'c0', 'c1', 'gone', 'ev', 'keys', 'w', 'x', 'nfs')
    def __init__(s, n, d, c0, c1): s.n, s.dir, s.c0, s.c1, s.gone, s.ev, s.keys, s.w, s.x, s.nfs = n, d, c0, c1, INF, [], [], ([], [], []), {}, 0
class Hist:
    """Values of a name over time: value k holds from T0[k-1] (the change to it started) to T1[k] (the change to the next one was done)."""
    __slots__ = ('t0', 't1', 'v', 'src')
    def __init__(s): s.t0, s.t1, s.v, s.src = [], [], [None], []
    def poss(s, a, q): return s.v[bisect.bisect_left(s.t1, a):bisect.bisect_right(s.t0, q) + 1]
class Model:
    def __init__(self, path):
        b = open(path, 'rb').read(); self.start = struct.unpack('<Q', b[:8])[0]; rs = [r for r in REC.iter_unpack(b[8:])]; rs.sort(key=lambda r: r[0])
        self.names = collections.defaultdict(dict); self.inos = {}; self.fs = []; self.syncs = []; self.marks = {}; self.ktid = {}; self.n = collections.Counter(r[13] for r in rs); self.fserr = 0
        for t0, t1, d1, v1, d2, v2, ino, b0, b1, ver, ln, e, tid, k, isdir, n1, n2 in rs:
            if k == K_CREATE: self.inos[ino] = Ino(ino, isdir, t0, t1); self.change(t0, t1, [(d1, n1, v1)])
            elif k == K_NAME:
                c = [(d1, n1, None)] if d1 else []
                if d2: c.append((d2, n2, v2))
                self.change(t0, t1, c)
            elif k == K_WRITE: w = self.inos[ino].w; w[0].append(t0); w[1].append(INF if e else t1); w[2].append((b0, b1, ver, ln))
            elif k == K_XATTR:
                if not e: self.inos[ino].x[b0] = (t0, t1)
            elif k == K_FSYNC:
                if e: self.fserr += 1
                else: self.fs.append((t1, t0, ino, tid))
            elif k == K_SYNC:
                if not e: self.syncs.append((t1, t0))
            elif k == K_MARK: self.marks[(tid, t0)] = t1
            elif k == K_THREAD: self.ktid[tid] = ino
        self.fs.sort(); self.syncs.sort()
        for i in self.inos.values():
            n = 0
            for t, d in sorted(i.ev):
                n += d
                if n == 0: assert i.gone == INF, i.n; i.gone = t
    def change(self, t0, t1, cs):
        d = collections.Counter()
        for dr, nm, v in cs:
            nm = nm.rstrip(b'\0').decode(); h = self.names[dr].get(nm)
            if h is None: h = self.names[dr][nm] = Hist()
            assert not h.t1 or h.t1[-1] <= t0, (dr, nm); old = h.v[-1]; h.t0.append(t0); h.t1.append(t1); h.v.append(v); h.src.append(cs[0][0] if len(cs) > 1 and cs[0][0] != dr else 0)
            if old: d[old] -= 1
            if v: d[v] += 1; self.inos[v].keys.append((dr, nm))
        for i, x in d.items():
            if x: self.inos[i].ev.append((t0, x))

MAGIC, U = 0x46435442, (1 << 64) - 1
def block(ino, b, v):
    x = (ino * 0x9E3779B97F4A7C15 ^ b * 0xC2B2AE3D27D4EB4F ^ v * 0x165667B19E3779F9) & U; y = x * 0xD6E8FEB86659FD93 & U; y ^= y >> 29
    return struct.pack('<4I2Q', MAGIC, ino & 0xffffffff, b, v, x, y) * 128
def what(d):
    if not any(d): return 'zeros'
    if len(d) >= 32:
        m, i, b, v = struct.unpack('<4I', d[:16])
        if m == MAGIC: return f'(inode {i} block {b} version {v})' + ('' if d == block(i, b, v)[:len(d)] else ' DAMAGED')
    return repr(d[:40])

class Scan:
    def __init__(self, top):
        self.dirs, self.files, self.bad, self.names = {}, {}, [], collections.defaultdict(list); self.walk(top, 256)
    def walk(self, p, i):
        self.dirs[i] = d = {}
        try: l = os.listdir(p)
        except OSError as x: self.bad.append(('READ', f'{p}: {x}')); return
        for e in l:
            q = f'{p}/{e}'
            try: st = os.lstat(q)
            except OSError as x: self.bad.append(('STAT', f'{q}: {x}')); continue
            n = st.st_ino; d[e] = n; self.names[n].append((i, e))
            if stat.S_ISDIR(st.st_mode):
                if n in self.dirs: self.bad.append(('DIRDUP', q)); continue
                self.walk(q, n)
            elif n not in self.files:
                c = None; x = {}
                if i != 256:
                    try:
                        with open(q, 'rb') as f: c = f.read()
                        x = {a: os.getxattr(q, a) for a in os.listxattr(q)}
                    except OSError as y: self.bad.append(('READ', f'{q} (inode {n}): {y}')); continue
                    if len(c) != st.st_size: self.bad.append(('READ', f'{q}: size {st.st_size}, read {len(c)}'))
                self.files[n] = (st.st_size, st.st_nlink, c, x, q)

tm = collections.Counter(); tl = [0]
def lap(k): t = time.time(); tm[k] += t - tl[0]; tl[0] = t
class Checker:
    # a: everything before it was synced. am: the same for names, which any commit saves, but not for data.
    def __init__(self, m, commits): self.m = m; self.last = {}; self.fi = self.si = self.ci = 0; self.a = self.am = 0; self.by = {}; self.commits = commits
    def to(self, P):
        """Everything that returned by the time P must be there. P only grows."""
        m = self.m
        while self.fi < len(m.fs) and m.fs[self.fi][0] <= P:
            _, t0, i, tid = m.fs[self.fi]; self.fi += 1
            if t0 > self.last.get(i, 0): self.last[i] = t0
        while self.si < len(m.syncs) and m.syncs[self.si][0] <= P: self.a = max(self.a, m.syncs[self.si][1]); self.si += 1
        while self.ci < len(self.commits) and self.commits[self.ci][0] <= P: self.am = max(self.am, self.commits[self.ci][1]); self.ci += 1
        self.am = max(self.a, self.am)
        if P == INF: self.a = self.am = INF
    def since(self, i, a): return max(a if i.c1 <= a else 0, self.last.get(i.n, 0)) if a != INF else a
    def early(self, R, P, Q, bad):
        """Renames what is only missing because an fsync didn't wait for another one of the same file, which hadn't returned at P."""
        fix = {}
        for i in {b[2] for b in bad if b[2] in self.last and b[0] not in SOFT}:
            fs = [(t1, t0) for t1, t0, j, _ in self.m.fs if j == i]; good = [t0 for t1, t0 in fs if t1 <= P and not any(a < t1 and b > P for b, a in fs)]; new = max(good, default=0)
            if new != self.last[i]: fix[i] = new
        if not fix: return bad
        old = self.last; self.last = {**old, **fix}; left = {(k, i) for k, _, i, _ in self.check(R, Q)}; self.last = old
        return [b if b[2] not in fix or (b[0], b[2]) in left else ('EARLY_FSYNC', f'{b[0]}: {b[1]}', b[2], b[3]) for b in bad]
    def check(self, R, Q):
        """Returns [(kind, text, inode or None, time since which it must be there)]."""
        m, a, last = self.m, self.am, self.last; bad = [(k, t, None, 0) for k, t in R.bad]; F = lambda *x: bad.append(x); self.durable = self.exact = 0
        for d, e in R.dirs.items():
            if d != 256 and d not in m.inos: F('UNKNOWN_INODE', f'directory {d}', d, 0); continue
            h = m.names.get(d, {}); s = max(a, last.get(d, 0)) if a != INF else a
            for n in e.keys() - h.keys(): F('UNKNOWN_NAME', f'{d}/{n}', None, 0)
            for n, x in h.items():
                ok = x.poss(s, Q); got = e.get(n)
                xd = got is None and any(x.src[k] and x.v[k] and x.v[k + 1] in R.files for k in range(bisect.bisect_left(x.t1, s), bisect.bisect_right(x.t0, Q)))
                if got not in ok: F('XDIR_NAME' if xd else 'LOST_NAME' if got is None else 'WRONG_NAME', f'{d}/{n} is {got}, may be {ok}', got or ok[0], s)
        for i in m.inos.values():
            if i.gone <= Q: continue
            s = self.since(i, a)
            if s: self.durable += 1
            if s and i.n not in (R.dirs if i.dir else R.files): F('LOST_INODE', f'inode {i.n} ({"dir" if i.dir else "file"}), {"fsynced" if last.get(i.n, 0) == s else "synced"}', i.n, s)
        for n, s in last.items():
            i = m.inos[n]
            if s <= a and i.c1 <= a: continue                                                   # the checks of all names above say more
            for d, e in set(i.keys):
                h = m.names[d][e]; ok = h.poss(s, Q); got = R.dirs.get(d, {}).get(e)
                if ok[0] == n and got not in ok: F('LOST_NAME_F' if got is None else 'OLD_FILE_BACK' if ok[-1] != n and got in h.v else 'WRONG_NAME_F', f'{d}/{e} is {got}, may be {ok}', n, s)
            for d, e in R.names.get(n, ()):
                h = m.names.get(d, {}).get(e)
                if h and n not in h.poss(s, Q): F('STALE_NAME', f'{d}/{e} is still {n}', n, s)
        for n, l in R.names.items():
            if n in m.inos and len(l) > 1 and len(l) > self.most(m.inos[n]): F('DUPNAME', f'inode {n} has {l}', n, 0)
        for n, (size, nlink, c, x, q) in R.files.items():
            i = m.inos.get(n)
            if not i or i.dir: F('UNKNOWN_INODE', f'{q}: {n}', n, 0); continue
            if nlink != len(R.names[n]): F('NLINK', f'{q}: {nlink}, names {R.names[n]}', n, 0)
            s = self.since(i, self.a)
            if c is None: continue                          # a big file
            self.contents(F, i, s, Q, size, c, q)
            for k in set(i.x) | {int(y[5:]) for y in x if y.startswith('user.')}:
                v = x.get(f'user.{k}'); w = bytes((n * 7 + k + j) & 255 for j in range(3000)) if v is not None else None
                if v is not None and (v != w or k not in i.x): F('XATTR', f'{q}: user.{k} is wrong', n, s)
                elif v is None and i.x[k][1] <= s and i.gone > Q: F('LOST_XATTR', f'{q}: user.{k}', n, s)
        return bad
    def most(self, i):
        n = b = 0
        for _, d in sorted(i.ev): n += d; b = max(b, n)
        return b
    def contents(self, F, i, s, Q, size, c, q):
        t0, t1, w = i.w
        if i.gone <= Q: s = min(s, self.a) if i.c1 <= self.a else 0       # deleted, but still there: any version since the last sync will do
        lo, hi = bisect.bisect_left(t1, s), bisect.bisect_right(t0, Q)       # writes that were done by s, and those that had started by Q
        sizes = [0] + [x[3] for x in w]; ok = sizes[lo:hi + 1]
        if s and lo == hi:
            self.exact += 1
            if size != sizes[lo]: F('SIZE', f'{q} (inode {i.n}): {size} bytes, must be {sizes[lo]}', i.n, s)
        elif not min(ok if s else [0]) <= size <= max(ok): F('SIZE', f'{q} (inode {i.n}): {size} bytes, may be {ok}', i.n, s)
        nb = (size + 4095) // 4096
        for b in range(nb):
            d = c[b * 4096:b * 4096 + 4096]; cur = None; c2 = []
            for k in range(hi):
                if w[k][0] <= b < w[k][1]:
                    if k < lo: cur = w[k]
                    else: c2.append(w[k])
            for y in reversed(([cur] if cur else []) + c2):
                e = self.by.get((i.n, b, y[2]))
                if e is None: e = self.by[(i.n, b, y[2])] = block(i.n, b, y[2])
                if y[3] >= b * 4096 + len(d):
                    if d == e[:len(d)]: break
                else:
                    l = y[3] - b * 4096
                    if d[:l] == e[:l] and not any(d[l:]): break
            else:
                if cur or any(d): F('CONTENT', f'{q} (inode {i.n}) size {size} block {b} is {what(d)}, may be versions {[y[2] for y in ([cur] if cur else []) + c2]}{"" if cur else " or zeros"}', i.n, s)

def big_check(R, m, rng, size0):
    bad = []
    for n in ('big0', 'big1', 'big2', 'filler'):
        if n not in R.dirs[256]: continue
        fd = os.open(f'{S}/{n}', os.O_RDONLY); ino = R.dirs[256][n]; size = os.fstat(fd).st_size
        if n != 'filler' and size != size0: bad.append(('SIZE', f'{n}: {size} bytes, must be {size0}', ino, 0))
        for _ in range(60 if size >= 4096 else 0):
            b = rng.randrange(size >> 12)
            try: d = os.pread(fd, 4096, b << 12)
            except OSError as e: bad.append(('READ', f'{n} block {b}: {e}', ino, 0)); continue
            if n == 'filler':
                if any(d): bad.append(('CONTENT', f'{n} block {b} is {what(d)}', ino, 0))
            elif d != block(ino, b, struct.unpack('<4I', d[:16])[3]): bad.append(('CONTENT', f'{n} block {b} is {what(d)}', ino, 0))
        os.close(fd)
    return bad

# ---- the log of dm-log-writes
class Log:
    def __init__(self):
        self.fd = os.open(LOG, os.O_RDONLY); fcntl.ioctl(self.fd, 0x1261); magic, ver, n, ss = struct.unpack('<QQQI', os.pread(self.fd, 28, 0)); assert magic == 0x6a736677736872 and ss == 512, (magic, ss)
        self.e = e = []; pos = 1; self.flush = []; self.marks = []; self.bytes = 0
        for k in range(n):
            h = os.pread(self.fd, 512, pos * 512); sec, ns, fl, dl = struct.unpack('<4Q', h[:32]); e.append((pos + 1, sec, ns, fl)); pos += 1
            if not fl & DISCARD: pos += ns; self.bytes += ns * 512
            if fl & FLUSH: self.flush.append(k)
            if fl & MARK and (q := re.fullmatch(rb'(\d+)-(\d+)\0*', h[32:32 + dl])): self.marks.append((k, int(q[1]), int(q[2])))   # the last one is the target's own
        self.mi = [x[0] for x in self.marks]; self.mm = mmap.mmap(-1, 1 << 20); self.junk = mmap.mmap(-1, 1 << 20); self.junk.write(b'\xdb' * (1 << 20)); self.done = 0
    def apply(self, k, dst):
        pos, sec, ns, fl = self.e[k]
        if fl & MARK or not ns: return
        if fl & DISCARD:
            if ns > 32768: return                            # what was there stays, which a disk may do, too
            for o in range(0, ns, 2048): os.pwritev(dst, [memoryview(self.junk)[:min(2048, ns - o) * 512]], (sec + o) * 512)
            return
        for o in range(0, ns, 2048):
            v = memoryview(self.mm)[:min(2048, ns - o) * 512]; r = os.preadv(self.fd, [v], (pos + o) * 512); assert r == len(v); assert os.pwritev(dst, [v], (sec + o) * 512) == r
    def crash(self, x, keep, rng, sectors):
        """Makes the disk after entries 0..x-1: what no flush had covered is there with the chance `keep`, each write on its own."""
        f = bisect.bisect_left(self.flush, x); f = self.flush[f - 1] + 1 if f else 0; o = os.open(ORIGIN, os.O_RDWR)
        for k in range(self.done, f): self.apply(k, o)
        self.done = max(self.done, f); os.fsync(o); fcntl.ioctl(o, 0x1261); os.close(o); dev = dm_create('pfsnap', f'0 {sectors} snapshot {ORIGIN} {COW} N 32'); o = os.open(dev, os.O_RDWR | os.O_DIRECT); lost = 0
        for k in range(f, x):
            if self.e[k][3] & FUA or rng.random() < keep: self.apply(k, o)
            elif self.e[k][2]: lost += 1
        sb = bytearray(4096); mm = memoryview(self.mm)[:4096]; os.preadv(o, [mm], 65536); sb = bytes(mm); os.close(o); return struct.unpack('<4Q', sb[72:104]) + (lost, dev)

USUAL = ('Opening', 'Checking', 'UUID', '[', 'found', 'total', 'btree', 'file data', ' referenced', 'cache and', 'no error')
def fsck(dev):
    r = subprocess.run(['btrfs', 'check', dev], capture_output=True, text=True); rest = [l for l in (r.stderr + r.stdout).splitlines() if l.strip() and not l.startswith(USUAL)]
    return f'status {r.returncode}: ' + ' / '.join(rest)[:600] if r.returncode or rest else ''
def scrub():
    try: open(S + '/commit', 'w').close()                   # a power failure can leave the copies of the super block old: commit once
    except OSError as e: return '' if e.errno == 28 else str(e)
    o = sh('sync', '-f', S, check=False)
    if o: return o
    r = subprocess.run(['btrfs', 'scrub', 'start', '-B', S], capture_output=True, text=True); o = r.stdout + r.stderr
    return o[:600] if r.returncode or 'no errors found' not in o else ''
def rmtree(p):
    for e in list(os.scandir(p)):
        if e.is_dir(follow_symlinks=False): rmtree(e.path); os.rmdir(e.path)
        else: os.unlink(e.path)

def config(rng):
    short = rng.random() < opt('short', 0. if opt('balance', 0) else .5); c = dict(short=short, n=rng.choice(['16k', '16k', '4k']), m=rng.choice(['single', 'dup']), size=700 if short else 600, delay=rng.choice([0, 0, 0, 1, 3]), mnt='commit=300' + rng.choice(['', '', '', ',nodiscard', ',max_inline=0', ',compress-force=zstd']))
    what = opts.get('what') or rng.choice(['replace', 'replace', 'dirs', 'mix', 'early'])
    l = dict(early=dict(workers=1, dirs=0, syncers=1, presync=100, dirsync=0, commit_ms=100, early=8), replace=dict(workers=rng.choice([6, 10]), dirs=0, syncers=rng.choice([2, 8]), presync=100, dirsync=rng.choice([0, 0, 8]), commit_ms=rng.choice([40, 100, 200])),
             dirs=dict(workers=2, dirs=rng.choice([8, 12]), syncers=1, presync=100, dirsync=0, commit_ms=rng.choice([100, 300, 1000])),
             mix=dict(workers=8, dirs=rng.choice([2, 6]), syncers=rng.choice([2, 8]), presync=rng.choice([30, 100]), dirsync=8, commit_ms=rng.choice([40, 100, 250, 800])))[what]
    if short: l['syncers'] = 2
    l.update(writers=rng.choice([3, 6, 12, 24]) if short else 0, links=int(rng.random() < .15), xdir=rng.choice([0, 0, 30]), dropc_ms=rng.choice([0, 0, 5, 60, 300]), pause=0 if short else rng.choice([0, 0, 1000]), shared=rng.choice([1, 3]), margin=150, bigmb=24, hogs=rng.choice([0, 0, 4, 8]), nice=rng.choice([0, 5, 19])); c['what'] = what
    for k in c.keys() - {'short'}:
        if k in opts: c[k] = type(c[k])(opts[k])
    l.update({k: int(v) for k, v in opts.items() if k not in c and k not in ('short', 'balance', 'load', 'crashes', 'first', 'last', 'save')})      # the load checks the names
    c['load'] = l; return c

def describe(m, i, n, s, P, Q, flagged):
    """The history around a failure, times in us relative to the power failure."""
    if i is None or i not in m.inos: return ''
    x = m.inos[i]; t = lambda v: 'inf' if v >= INF else f'{(v - P) / 1000:.0f}'; l = [f'    inode {i}: created {t(x.c0)}..{t(x.c1)}, last name removed from {t(x.gone)}, must be there as of {t(s)}; power failure 0..{t(Q)}']
    for d, e in dict.fromkeys(x.keys):
        h = m.names[d][e]; l.append(f'      {d}/{e}: ' + ' '.join(f'{t(a)}..{t(b)}={v}' for a, b, v in list(zip(h.t0, h.t1, h.v[1:]))[-400:] if b > s - 3 * 10**7 and a < Q + 10**6 or v == i))
    w = x.w; l.append('      writes: ' + ' '.join(f'{t(a)}..{t(b)}=v{y[2]}[{y[0]}:{y[1]}) size {y[3]}' for a, b, y in zip(*w)))
    l.append('      fsyncs: ' + ' '.join(f'{t(a)}..{t(b)} by {tid}{"*" if (tid, a) in flagged else ""}' for b, a, j, tid in m.fs if j == i)); return '\n'.join(l)

class Tester:
    def __init__(self):
        self.seed = sys.argv[2]; self.tot = collections.Counter(); self.kinds = collections.Counter(); self.saved = 0; self.have = probes()
    def round(self, no):
        rng = random.Random(f'{self.seed}-{no}')
        c = config(rng); tot = self.tot; sec = c['size'] * 2048; secs = opt('load', 15); J = '/dev/shm/journal'; bal = opt('balance', 0); splat()
        for d in (DATA, LOG, ORIGIN, COW): sh('blkdiscard', '-f', d)
        pd = dm_create('pfdisk', f'0 {sec} delay {DATA} 0 0 {DATA} 0 {c["delay"]}' if c['delay'] else f'0 {sec} linear {DATA} 0')
        dev = dm_create('pflog', f'0 {sec} log-writes {pd} {LOG}')
        sh('mkfs.btrfs', '-q', '-f', '-K', '-m', c['m'], '-d', 'single', '-n', c['n'], dev); mount(dev, M, c['mnt']); wr(T + '/instances/pf/trace', '')
        going = [True]; nbal = collections.Counter()
        def balance():
            time.sleep(1)
            while going[0]: nbal[subprocess.run(['btrfs', 'balance', 'start', '--full-balance', M], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode] += 1; time.sleep(.2)
        if bal: th = threading.Thread(target=balance); th.start()
        with open('/dev/shm/load', 'w') as f: r = subprocess.Popen(['/tmp/powerfail-load', M, 'pflog', str(secs), str(rng.getrandbits(60)), J] + [f'{k}={v}' for k, v in c['load'].items()], stdout=f, stderr=f)
        try: rc = r.wait(secs + 300)
        except subprocess.TimeoutExpired: rc = 9             # it noticed the hang, but can't exit while a thread of it is stuck in the kernel
        if rc == 9: self.hung(no, c, J)
        if bal: going[0] = False; subprocess.run(['btrfs', 'balance', 'cancel', M], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL); th.join(); tot['balances'] += sum(nbal.values()); out('balances by exit status:', dict(nbal))
        uuid = os.listdir('/sys/fs/btrfs'); uuid = [u for u in uuid if '-' in u]; cs = dict(l.split() for l in open(f'/sys/fs/btrfs/{uuid[0]}/commit_stats')) if uuid else {}
        ev = events(); bad = []; out(f'round {no} {json.dumps(c)}: load exit {rc} {open("/dev/shm/load").read().strip()[:3000]}')
        if rc: raise RuntimeError('load failed: ' + open('/dev/shm/load').read()[-3000:])
        umount(M)
        forget(); dm_remove('pflog'); dm_remove('pfdisk')
        x = splat(); full = any('Ran out of space on the logdev' in y for y in x); x = [y for y in x if 'Ran out of space on the logdev' not in y]; tot['log_full'] += full
        if x: bad.append(('SPLAT', 'while the load ran: ' + ' | '.join(x[:5]), None, 0))
        t = time.time(); m = Model(J); log = Log(); kt = {v: k for k, v in m.ktid.items()}; byt = collections.defaultdict(list)
        for t1, t0, i, tid in m.fs: byt[tid].append((t0, t1))
        for l in byt.values(): l.sort()
        fl = collections.defaultdict(set); n = collections.Counter()
        live = []                                           # fsyncs that treated an inode as deleted that had a name: must never happen
        for name, l in ev.items():
            for t_, ktid, comm, ino in l:
                n[name] += 1; alive = name in ('evicting', 'enoent') and (ino not in m.inos or m.inos[ino].gone > t_ + 1000)
                if alive: bad.append(('LIVE_INODE_GONE', f'{name} for inode {ino} at {t_}, last name removed from {m.inos[ino].gone if ino in m.inos else None}', None, 0))
                if ktid in kt:
                    f = byt.get(kt[ktid], []); k = bisect.bisect_right(f, (t_ + 1000, INF)) - 1
                    if k >= 0 and f[k][0] - 1000 <= t_ <= f[k][1] + 1000: fl[(kt[ktid], f[k][0])].add(name); live += [(kt[ktid], f[k][0])] * alive
                    elif name == 'btrfs_flush_space': n['commit_by_pf'] += 1
        nfl = collections.Counter(k for s in fl.values() for k in s); start = next(k for k, t_, x in log.marks if x >= m.start - 10**6)
        ops = sum(v for k, v in m.n.items() if k in (K_CREATE, K_NAME, K_WRITE, K_XATTR))
        tot.update(rounds=1, ops=ops, fsyncs=len(m.fs), fsync_enospc=m.fserr, commits=int(cs.get('commits', 0)), **{'ev_' + k: v for k, v in n.items()}, **{'fsyncs_with_' + k: v for k, v in nfl.items()})
        # When does it fail? Right after an fsync that took one of the new paths, right after another fsync, at a flush or FUA write, or anywhere.
        fm = {}                                             # (tid, t0) of an fsync -> its mark, the first of that thread after it
        mk = collections.defaultdict(list)
        for k, tid, x in log.marks: mk[tid].append((x, k))
        def after(key):
            t1 = next(b for a, b in byt[key[0]] if a == key[1]); l = mk[key[0]]; j = bisect.bisect_left(l, (t1, 0)); return l[j][1] + 1 if j < len(l) else None
        pts = {}; N = opt('crashes', 60)
        def pick(kind, l, k): l = [x for x in l if x]; [pts.setdefault(x, kind) for x in rng.sample(l, min(k, len(l)))]
        pick('live', [after(k) for k in live], N // 2)
        l = [x for x in (after(k) for k, s in fl.items() if 'evicting' in s) if x]; pick('evicting', l, N // 3); pick('evicting_later', [min(x + rng.randrange(1, 300), len(log.e) - 1) for x in l], N // 6)
        cs_ = {}; commits = []                              # (end, start) of each transaction commit: what had been done by the start is saved
        for t_, pid, kind in sorted([(t_, pid, 0) for t_, pid, _, _ in ev.get('cstart', ())] + [(t_, pid, 1) for t_, pid, _, _ in ev.get('btrfs_transaction_commit', ())]):
            if kind == 0: cs_[pid] = t_
            elif pid in cs_: commits.append((t_ + 1000, cs_[pid] - 1000))
        tk = []; sy = [t0 for _, t0 in commits]; firsts = {}         # first fsyncs of files that took over the name of a file or directory that still exists under another name
        for t1, t0, i, tid in m.fs:
            if i in firsts or t0 < m.start: continue
            firsts[i] = 1; z = bisect.bisect_right(commits, (t0, 0)); z = sy[z - 1] if z else 0
            for d, e in m.inos[i].keys:
                h = m.names[d][e]; k = h.v.index(i, 1)
                if h.t1[k - 1] > t0: continue
                while k > 0 and h.t0[k - 1] > z: k -= 1                # who had the name when the last sync started?
                o = h.v[k]
                if o and o != i and m.inos[o].gone > t1 and m.inos[o].c1 < z and not any(z < a < t0 for a in m.inos[o].w[0]): tk.append((tid, t0)); break
        pick('takeover_evicting', [after(x) for x in tk if 'evicting' in fl.get(x, ())], N // 3); pick('takeover', [after(x) for x in tk], N // 5); tot['fsyncs_with_takeover'] += len(tk); nfl['takeover'] = len(tk)
        if c['what'] == 'early':                            # the second fsync of a file returned while the first one was still running
            by = collections.defaultdict(list)
            for t1, t0, i, tid in m.fs: by[i].append((t0, t1, tid))
            pick('overlap', [after((tid, t0)) for l in by.values() for t0, t1, tid in l if any(a < t1 < b for a, b, _ in l)], N)
        if c['load']['xdir'] or c['what'] in ('dirs', 'mix'):  # the first fsync to return after the start of a rename from another directory over a file, which it overlapped
            xr = []; en = [f[0] for f in m.fs]
            for d, hs in m.names.items():
                for h in hs.values(): xr += [(t0, t1) for t0, t1, a, b, z in zip(h.t0, h.t1, h.v, h.v[1:], h.src) if z and a and b]
            xr = [next(((f[3], f[1]) for f in m.fs[bisect.bisect_left(en, t0):][:40] if f[1] < t1 and 'cstart' not in fl.get((f[3], f[1]), ())), None) for t0, t1 in xr]; xr = [x for x in xr if x]; nfl['xdir_rename'] = len(xr)
            tot['fsyncs_with_xdir_rename'] += len(xr); pick('xdir', [after(x) for x in xr], N // 5)
        pick('waitfree', [after(k) for k, s in fl.items() if 'waitfree' in s], N // 3)
        if 'evicting' not in self.have: pick('enoent', [after(k) for k, s in fl.items() if 'enoent' in s], N // 3)
        keys = [(f[3], f[1]) for f in m.fs if f[1] > m.start]; pick('fsync', [after(k) for k in rng.sample(keys, min(len(keys), N // 6))], N // 6)
        fua = [k for k in range(start, len(log.e)) if log.e[k][3] & (FUA | FLUSH)]; pick('fua', [k + rng.randrange(2) for k in rng.sample(fua, min(len(fua), N // 6))], N // 6)
        pick('any', [rng.randrange(start + 1, len(log.e)) for _ in range(max(5, N - len(pts)))], max(5, N - len(pts)))
        if not full: pts[len(log.e)] = 'end'                # the state after the unmount must be exactly what the journal says
        if bad: out(f'  FAIL round {no} during the load: ' + ' | '.join(f'{k}: {t_}' for k, t_, _, _ in bad[:6]))
        ck = Checker(m, commits); nb = 0; c0 = collections.Counter(); cc = collections.Counter()
        for x in sorted(pts):
            kind = pts[x]; j = bisect.bisect_left(log.mi, x); end = kind == 'end'
            P = INF if end else log.marks[j - 1][2]; Q = INF if end or j == len(log.marks) else m.marks[(log.marks[j][1], log.marks[j][2])]; ck.to(P)
            b = self.crash(no, c, log, m, ck, x, kind, 1 if end else rng.choice([0, 0, .5, 1]), P, Q, rng, sec, fl, cc); c0[kind] += 1; nb += bool(b); bad += b
        tot.update({'crash_' + k: v for k, v in c0.items()}); tot.update(cc); tot['crashes'] += len(pts) - (not full)
        for b in bad: self.kinds[b[0]] += 1
        r = dict(round=no, config=c, ops=ops, fsyncs=len(m.fs), commits=cs.get('commits'), log_MB=log.bytes >> 20, events={k: v for k, v in n.items() if v}, fsyncs_with=dict(nfl), crashes=dict(c0), seen=dict(cc), bad=collections.Counter(b[0] for b in bad), check_s=round(time.time() - t), times={k: round(v, 1) for k, v in tm.items()}); tm.clear()
        os.close(log.fd); wr('/out/rounds.jsonl', json.dumps(r) + '\n', 'a'); out('  ' + json.dumps({k: v for k, v in r.items() if k != 'config'})); return bad
    def crash(self, no, c, log, m, ck, x, kind, keep, P, Q, rng, sec, fl, cc):
        tl[0] = time.time(); state = rng.getstate(); gen, root, chunk, lroot, lost, dev = log.crash(x, keep, rng, sec); lap('replay'); bad = []; R = None; up = False; cc['with_log'] += bool(lroot); cc[f'{kind}_with_log'] += bool(lroot); cc['unflushed_writes_lost'] += lost
        try:
            e = fsck(dev); lap('fsck')
            if kind == 'end': cc['orphans_left_at_unmount'] += sh('btrfs', 'inspect-internal', 'dump-tree', '-t', '5', dev).count(' ORPHAN_ITEM ')
            if e: bad.append(('FSCK_BALANCE' if opt('balance', 0) and kind != 'end' else 'FSCK_BEFORE', e, None, 0))
            try: mount(dev, S, 'commit=300'); up = True
            except OSError as e: bad.append(('MOUNT', f'{e}', None, 0))
            if up:
                lap('mount'); R = Scan(S); lap('scan'); bad += ck.early(R, P, Q, ck.check(R, Q)) if P < INF else ck.check(R, Q); lap('check'); bad += big_check(R, m, rng, c['load']['bigmb'] << 20); lap('big'); cc['durable_inodes'] += ck.durable; cc['exact_files'] += ck.exact
                if rng.random() < .15 or bad:
                    cc['scrubs'] += 1; e = scrub()
                    if e: bad.append(('SCRUB', e, None, 0))
                lap('scrub')
                try: rmtree(S)
                except OSError as e: bad.append(('RMFAIL', str(e), None, 0))
                lap('rm'); umount(S); lap('umount'); up = False; e = fsck(dev); lap('fsck')
                if e: bad.append(('FSCK_AFTER', e, None, 0))
            l = splat()
            if l: bad.append(('SPLAT', ' | '.join(l[:6]), None, 0))
            if bad:
                hard = [b for b in bad if b[0] not in KNOWN]; out(f'  {"FAIL" if hard else "known"} round {no} {kind} x={x} keep={keep} gen={gen} log={lroot != 0}: {dict(collections.Counter(b[0] for b in bad))}')
                for k, tx, i, s in hard[:6] + [b for b in bad if b[0] in KNOWN and self.kinds[b[0]] == 0][:1]: out(f'   {k}: {tx}\n' + describe(m, i, tx, s, P if P < INF else m.marks[(log.marks[-1][1], log.marks[-1][2])], Q, fl))
                if hard and self.saved < opt('save', 2):
                    self.saved += 1; d = f'/out/fail-{no}-{x}'; os.mkdir(d); shutil.copy('/dev/shm/journal', d); wr(d + '/info.json', json.dumps(dict(config=c, x=x, kind=kind, keep=keep, P=P, Q=Q, bad=bad)))
                    forget(); dm_remove('pfsnap'); rng.setstate(state); dev = log.crash(x, keep, rng, sec)[-1]; wr(d + '/log-tree', sh('btrfs', 'inspect-internal', 'dump-tree', '-t', 'TREE_LOG', dev, check=False)); wr(d + '/fs-tree', sh('btrfs', 'inspect-internal', 'dump-tree', '-t', '5', dev, check=False))
        finally:
            if up: umount(S)
            forget(); dm_remove('pfsnap'); lap('remove')
        return bad
    def hung(self, no, c, journal):
        out(f'  FAIL round {no} {json.dumps(c)}: HUNG, see hung-dmesg'); wr('/out/hung-dmesg', sh('dmesg')); self.kinds['HUNG'] += 1; self.summary()
        if os.path.exists(journal): shutil.copy(journal, '/out/hung-journal')
        wr('/out/exit-code', '1\n'); time.sleep(1); wr('/proc/sysrq-trigger', 'o'); time.sleep(60)
    def summary(self): out('TOTAL ' + json.dumps(dict(self.tot)) + ' failures ' + json.dumps(dict(self.kinds)))
def main():
    t = Tester(); end = time.time() + int(sys.argv[1]); no = opt('first', 0); hard = 0; out('probes:', t.have)
    while time.time() < end and no <= opt('last', 10**9): hard += any(b[0] not in KNOWN for b in t.round(no)); no += 1; t.summary()
    return 1 if hard or not t.tot['crashes'] else 0
sys.exit(main())
