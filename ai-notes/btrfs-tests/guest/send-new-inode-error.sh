# "btrfs: send: don't ignore an error when creating a new inode" (7.3). Makes the Nth allocation of a send fail, for each N: if send returns 0, the stream must be complete.
mkfs.btrfs -q -f /dev/vda && mount /dev/vda /mnt/test && mkfs.btrfs -q -f /dev/vdb && mount /dev/vdb /mnt/scratch && btrfs -q subvolume create /mnt/test/v && mkdir -p /mnt/test/v/d/e && echo x > /mnt/test/v/d/e/f && ln -s f /mnt/test/v/d/e/l && btrfs -q subvolume snapshot -r /mnt/test/v /mnt/test/s && sync || exit 2
echo N > /sys/kernel/debug/failslab/ignore-gfp-wait 2>/dev/null; cat > /tmp/t.py <<'P'
import fcntl, os, struct, subprocess, sys, threading
def sh(c, **k): return subprocess.run(c, shell=True, **k).returncode
s = os.open('/mnt/test/s', os.O_RDONLY); fn = os.open('/proc/thread-self/fail-nth', os.O_RDWR)
def send(nth):   # returns the result of the ioctl, the stream, and whether an allocation failed
    r, w = os.pipe(); out = []; t = threading.Thread(target=lambda: out.extend(iter(lambda: os.read(r, 65536), b''))); t.start(); res = 0
    a = bytearray(struct.pack('qQQQQI', w, 0, 0, 0, 0, 1) + bytes(28)); os.pwrite(fn, b'%d' % nth, 0)
    try: fcntl.ioctl(s, 0x40489426, a, True)
    except OSError as e: res = e.errno
    left = int(os.pread(fn, 20, 0).strip(b'\0\n')); os.pwrite(fn, b'0', 0); os.close(w); t.join(); os.close(r); return res, b''.join(out), left == 0
good = send(0); bad = n = 0; assert good[0] == 0
while True:
    n += 1; r = send(n)
    if not r[2]: break
    if r[0] == 0 and r[1] != good[1]:   # The order of the utimes commands may differ, but not what receive makes of the stream.
        bad += sh('btrfs receive -q /mnt/scratch', input=r[1]) != 0 or sh('diff -r --no-dereference /mnt/test/s /mnt/scratch/s') != 0; sh('btrfs -q subvolume delete /mnt/scratch/s')
print(f'{n - 1} failed allocations, {bad} sends returned 0 with a broken stream'); sys.exit(1 if bad or n < 50 else 0)
P
python3 -I /tmp/t.py
