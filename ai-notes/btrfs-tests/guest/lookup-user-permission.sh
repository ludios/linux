# "btrfs: check each directory's own permissions in INO_LOOKUP_USER". nobody must not get the name of a subvolume in a directory that only root can read.
mkfs.btrfs -q -f /dev/vda && mount /dev/vda /mnt/test && cd /mnt/test && btrfs -q subvolume create v && mkdir -p v/public v/secret && btrfs -q subvolume create v/secret/hidden && btrfs -q subvolume create v/public/seen && chmod 755 /mnt . v && chmod 700 v/secret || exit 2
cat > /tmp/t.py <<'P'
import errno, fcntl, os, struct, sys
os.setgroups([]); os.setgid(65534); os.setuid(65534); fd = os.open('/mnt/test/v', os.O_RDONLY); b = bytearray(4096); fcntl.ioctl(fd, 0xd000943d, b, True); res = {}
for i in range(b[4088]):   # struct btrfs_ioctl_get_subvol_rootref_args: min_treeid, then pairs of treeid and dirid
    tree, d = struct.unpack_from('QQ', b, 8 + 16 * i); a = bytearray(4096); struct.pack_into('QQ', a, 0, d, tree)
    try: fcntl.ioctl(fd, 0xd000943e, a, True); res[tree] = a[16:272].rstrip(b'\0').decode()
    except OSError as e: res[tree] = errno.errorcode[e.errno]
print(res); sys.exit(sorted(res.values()) != ['EACCES', 'seen'])
P
python3 -I /tmp/t.py
