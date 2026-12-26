# "btrfs: disguise single-data-RAID56 as RAID1/RAID1C3" (6.18). On raid6 with 3 disks, some raid6 routines read before their array of pointers, and
# crash or make wrong parity. Which routine is used depends on the CPU and on a benchmark at boot, so also check that no write gets to raid56.c.
M=/mnt/test bad=0 V=/sys/bus/virtio/drivers/virtio_blk T=/sys/kernel/debug/tracing; mkfs.btrfs -q -f -d raid6 -m raid1c3 /dev/vd[abc] && mount /dev/vda $M && echo 1 > $T/events/btrfs/raid56_write/enable || exit 2
python3 -Ic "
import os; fd = os.open('$M/f', os.O_CREAT | os.O_WRONLY)
for i in range(3000): os.pwrite(fd, os.urandom(4096 * (1 + i % 5)), i * 20480); i % 10 or os.fsync(fd)"; sync; md5sum $M/f > /tmp/sum; umount $M
dmesg | grep -o 'raid6: using algorithm.*'; n=$(grep -c raid56_write: $T/trace); echo "$n writes in raid56.c"; (( n == 0 )) || bad=1
for l in a b c; do
    ids=(); for d in a b c; do [ $d = $l ] || ids+=("$(basename "$(readlink -f /sys/block/vd$d/device)")"); done; for i in "${ids[@]}"; do echo "$i" > $V/unbind; done; btrfs device scan --forget
    mount -o ro,degraded /dev/vd$l $M && md5sum -c /tmp/sum || { echo "only vd$l: FAILED"; bad=1; }; umount $M; for i in "${ids[@]}"; do echo "$i" > $V/bind; done; sleep 1
done; exit $bad
