# "btrfs: return 0 from GET_CSUMS when the range ends with a hole" (7.3). 6.18 doesn't have the ioctl.
mkfs.btrfs -q -f /dev/vda && mount /dev/vda /mnt/test && cd /mnt/test && truncate -s 1M hole && head -c 64K /dev/urandom > data && sync || exit 2
python3 -Ic "
import errno, fcntl, os, struct, sys; bad = 0
for f, n in ('hole', 1 << 20), ('data', 65536), ('data', 1 << 20):
    b = bytearray(struct.pack('QQQQ', 0, n, 65536, 0) + bytes(65536))
    try: r = fcntl.ioctl(os.open(f, os.O_RDONLY), 0xc0209442, b, True)
    except OSError as e:
        if e.errno != errno.ENOTTY: raise
        print('no GET_CSUMS'); sys.exit(77)
    bad |= r; print(f, n, 'returned', r)
sys.exit(bad != 0)"
