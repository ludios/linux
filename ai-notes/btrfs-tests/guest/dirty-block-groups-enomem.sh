# "btrfs: don't lose the dirty block groups when a path allocation fails". A sync fails because btrfs_start_dirty_block_groups() gets no path.
# If the next one works, the used bytes of all block groups on disk must be right. The data goes to a block group that is on disk already.
# A binary search finds which slab allocation of the sync has to fail.
cat > /tmp/t.py <<'P'
import ctypes, fcntl, os, re, subprocess, sys, time
M = '/mnt/test'; D = '/dev/vda'; F = '/sys/kernel/debug/failslab/'; buf = b'x' * (1 << 20)
def sh(c): return subprocess.run(['bash', '-c', c], capture_output=True, text=True)
for k, v in dict(probability=0, times=-1, verbose=2, verbose_ratelimit_interval_ms=0).items(): open(F + k, 'w').write(str(v))
open(F + 'ignore-gfp-wait', 'w').write('N')
def sync(d):
    try: fcntl.ioctl(d, 0x9408); return 0
    except OSError as e: return e.errno
def attempt(n):
    if sh(f'mkfs.btrfs -q -f -b 2G {D} && mount -o commit=300 {D} {M} && fallocate -l 16M {M}/first && sync -f {M} && dmesg -C').returncode: sys.exit(2)
    f = os.open(M + '/f', os.O_CREAT | os.O_WRONLY); d = os.open(M, os.O_RDONLY); nth = os.open('/proc/thread-self/fail-nth', os.O_RDWR)
    for i in range(64): os.write(f, buf); ctypes.CDLL(None).sync_file_range(f, ctypes.c_int64(0), ctypes.c_int64(0), 7) # 64 extents, not committed
    os.close(f); time.sleep(.3); os.pwrite(nth, b'%d' % n, 0); r = sync(d); os.pwrite(nth, b'0', 0); os.close(nth)
    trace = re.findall(r'\] +(\w+)\+0x', sh('dmesg').stdout.partition('forcing a failure')[2].partition('</TASK>')[0])
    trace = trace[3:]; again = sync(d); os.close(d); sh('umount ' + M); return r, again, trace
late = re.compile('btrfs_start_dirty_block_groups|btrfs_run_delayed_items|commit_fs_roots|commit_cowonly_roots|btrfs_write_and_wait_transaction|write_all_supers')
lo, hi, n = 0, 1024, 512
for i in range(60): # the number varies a bit, so keep stepping around it after the search
    r, again, trace = attempt(n)
    if 'btrfs_start_dirty_block_groups' in trace[:2] and 'btrfs_run_delayed_refs' not in trace: break
    if not trace or late.search(' '.join(trace)): hi = n; n = (lo + n) // 2 if n - lo > 1 else n - 1
    else: lo = n; n = (n + hi) // 2 if hi - n > 1 else n + 1
else: print('did not hit the path allocation, last trace:', trace); sys.exit(2)
print(f'allocation {n} failed in', ' < '.join(trace[:2])); print('sync:', os.strerror(r), '; next sync:', os.strerror(again))
c = sh(f'btrfs check {D}'); print(*[l for l in (c.stdout + c.stderr).splitlines() if re.search('block group|rror', l)], sep='\n'); sys.exit(c.returncode != 0 or not r or again != 0)
P
python3 -I /tmp/t.py
