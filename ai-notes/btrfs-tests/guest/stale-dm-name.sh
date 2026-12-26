# "btrfs: update the name of a scanned device if the old one is stale" (7.3). A raid1 on device-mapper must mount after its volumes got other names,
# and a valid /dev/mapper name must stay when udev scans /dev/dm-N. (btrfs-progs turns /dev/dm-N into the /dev/mapper name, hence the ioctl.)
M=/mnt/test bad=0; mk() { dmsetup create "$1" --table "0 4194304 linear $2 0"; }; dm() { echo "/dev/$(basename "$(readlink -f "/dev/mapper/$1")")"; }
scan() { python3 -Ic "
import fcntl, sys
for n in sys.argv[1:]: fcntl.ioctl(open('/dev/btrfs-control', 'rb'), 0x50009404, bytearray(bytes(8) + n.encode().ljust(4088, b'\0')))" "$@"; }
t() { if mount "/dev/mapper/$2" $M && btrfs filesystem show $M | grep -q "path /dev/mapper/$2\$"; then echo "$1: ok"; else echo "$1: FAILED"; btrfs filesystem show $M; bad=1; fi; umount $M; }
mk a /dev/vda; mk b /dev/vdb; mkfs.btrfs -q -f -d raid1 -m raid1 /dev/mapper/a /dev/mapper/b || exit 2; scan /dev/mapper/a /dev/mapper/b
scan "$(dm a)" "$(dm b)"; t "valid name" a
dmsetup rename a c; scan /dev/mapper/c; t "renamed" c
dmsetup remove b; dmsetup remove c; mk x /dev/vda; mk y /dev/vdb; scan /dev/mapper/x /dev/mapper/y; t "opened under other names" x
dmsetup rename x z; scan "$(dm z)" /dev/mapper/z; t "renamed, /dev/dm-N scanned first" z; exit $bad
