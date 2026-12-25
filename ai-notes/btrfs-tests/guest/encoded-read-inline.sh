# "btrfs: don't read past the end of an inline extent in an encoded read". Between the end of an inline extent's data and the end of its block are zeroes.
mkfs.btrfs -q -f /dev/vda && mount /dev/vda /mnt/test && cd /mnt/test || exit 2
cat > /tmp/t.py <<'P'
import ctypes, fcntl, os, struct, sys
fd = os.open('f', os.O_RDWR | os.O_CREAT); os.write(fd, b'S' * 1000); os.posix_fallocate(fd, 0, 16384); bad = 0; want = b'S' * 1000 + bytes(15384)
for i in range(20): open(f'neighbour{i}', 'w').write('NEIGHBOUR' * 100)
os.sync()
for pos, n in ((0, 4096), (999, 100), (1000, 8), (1500, 2000), (1500, 8000), (3000, 65536), (4095, 1)):
    buf = ctypes.create_string_buffer(n); iov = ctypes.create_string_buffer(struct.pack('QQ', ctypes.addressof(buf), n)); a = bytearray(struct.pack('QQqQ', ctypes.addressof(iov), 1, pos, 0) + bytes(96))
    try: r = fcntl.ioctl(fd, 0x80809440, a, True)
    except OSError as e: r = -e.errno
    ok = 0 < r <= n and buf.raw[:r] == want[pos:pos + r] and struct.unpack_from('Q', a, 32)[0] == r; bad += not ok; print(pos, n, 'returned', r, 'length', struct.unpack_from('Q', a, 32)[0], 'right' if ok else 'WRONG')
sys.exit(bad > 0)
P
python3 -I /tmp/t.py && ! dmesg | grep WARNING
