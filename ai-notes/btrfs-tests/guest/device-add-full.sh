# "btrfs: insert the item of a new device before using the device". Adding a device to a full filesystem must not abort the transaction of a task
# that allocates a chunk on it at once.
M=/mnt/test; bad=0
for run in $(seq ${RUNS:-40}); do
    wipefs -qa /dev/vda /dev/vdb; mkfs.btrfs -q -f -b 300M -d single -m single /dev/vda && mount /dev/vda $M || exit 2
    dd if=/dev/zero of=$M/fill bs=1M status=none 2> /dev/null; sync
    for w in $(seq 6); do (while [ ! -e /tmp/stop ]; do xfs_io -f -c "falloc 0 8M" $M/w$w; done > /dev/null 2>&1) & done; sleep .2
    btrfs device add -f -K /dev/vdb $M > /tmp/add 2>&1 || { cat /tmp/add; bad=1; }
    sleep .1; touch /tmp/stop; wait; rm /tmp/stop
    grep -q "$M btrfs rw" /proc/mounts || { echo "run $run: read-only"; dmesg | grep -m 3 -E 'aborted|error in'; umount $M; exit 1; }
    umount $M; btrfs device scan --forget
done
echo "$run runs"; exit $bad
