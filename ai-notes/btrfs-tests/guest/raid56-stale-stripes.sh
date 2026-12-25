# "btrfs: raid56: drop the cached stripes of a chunk that is removed". A new chunk at the address of a removed one must not get parity made from the
# old chunk's data: with a disk missing, all of the new file must be readable.
M=/mnt/test; last() { btrfs inspect-internal dump-tree -t chunk /dev/vda | awk '/CHUNK_ITEM/ {k = $6} /type DATA/ {l = k} END {print l + 0}'; }
w() { python3 -Ic "
import os, sys; name, step = sys.argv[1], int(sys.argv[2]); fd = os.open(name, os.O_CREAT | os.O_WRONLY)
for o in range(0, 48 << 20, step):  # small extents, which don't go to the chunk of the big one
    os.pwrite(fd, name[-1].encode() * 65536, o); step > 65536 and os.posix_fallocate(fd, o + 65536, step - 65536); os.fsync(fd)" "$@"; sync; }
mkfs.btrfs -q -f -d raid5 -m raid1 /dev/vd[abc] && mount -o nodiscard /dev/vda $M && fallocate -l 64M $M/big && sync && w $M/old 65536 || exit 2; a=$(last)
rm $M/old; sync; btrfs balance start -dusage=0 $M; b=$(last); fstrim $M; w $M/new 131072; c=$(last); echo "last data chunk: $a, $b, $c"; (( a != b && a == c )) || exit 2
umount $M; basename "$(readlink -f /sys/block/vdb/device)" > /sys/bus/virtio/drivers/virtio_blk/unbind; btrfs device scan --forget; btrfs device scan > /dev/null
mount -o ro,degraded /dev/vda $M || exit 2; n=$(dd if=$M/new of=/dev/null bs=64K conv=noerror 2>&1 | grep -c 'Input/output error'); echo "$n of 768 blocks unreadable"; (( n == 0 ))
