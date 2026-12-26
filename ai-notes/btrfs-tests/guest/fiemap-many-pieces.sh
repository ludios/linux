# "btrfs: fiemap: don't go back or past the range when restarting". A preallocated extent with 300 dirty blocks, every second one.
mkfs.btrfs -q -f /dev/vda && mount -o commit=300 /dev/vda /mnt/test || exit 2; echo 100 > /proc/sys/vm/dirty_background_ratio
cat > /tmp/t.py <<'P'
import ctypes, fcntl, os, struct, sys
def new(name):
    fd = os.open('/mnt/test/' + name, os.O_RDWR | os.O_CREAT); os.posix_fallocate(fd, 0, 64 << 20); os.fsync(fd)
    for i in range(300): os.pwrite(fd, b'x' * 4096, 4096 + i * 8192)
    return fd
def fiemap(fd, length, count):
    b = bytearray(struct.pack('=QQLLLL', 0, length, 0, 0, count, 0) + bytes(56 * count)); fcntl.ioctl(fd, 0xC020660B, b)
    n = struct.unpack_from('=L', b, 20)[0]; return n, [struct.unpack_from('=QQQ', b, 32 + 56 * i) for i in range(min(n, count))]
if sys.argv[1] == 'part': fd = new('part'); fiemap(fd, 4096, 1000); sys.exit()
fd = new('whole'); n, e = fiemap(fd, 64 << 20, 1000); back = sum(b[0] < a[0] + a[2] for a, b in zip(e, e[1:])); print(f'{n} extents, {back} of them out of order', flush=True)
m = fiemap(fd, 64 << 20, 0)[0]; print('only counted:', m); sys.exit(back > 0 or n < 600 or m != n)
P
timeout 20 python3 -I /tmp/t.py whole || { echo "whole file: FAILED"; bad=1; }
timeout 20 python3 -I /tmp/t.py part || { echo "first block: FAILED"; bad=1; }; rm /mnt/test/part & r=$!; for i in $(seq 20); do kill -0 $r 2> /dev/null || break; sleep 0.5; done
if kill -0 $r 2> /dev/null; then echo "rm after fiemap of the first block: HANGS"; bad=1; fi; exit ${bad:-0}
