# "btrfs: send: check for relocation after an encoded read". The extent that a blocked send --compressed-data will read next moves meanwhile.
mkfs.btrfs -q -f /dev/vda && mkfs.btrfs -q -f /dev/vdb && mount -o compress-force=zstd /dev/vda /mnt/test && mount /dev/vdb /mnt/scratch || exit 2
btrfs -q subvolume create /mnt/test/v; yes | head -c 128K > /mnt/test/v/f; n=$(printf '%0240d'); for i in {1..2000}; do ln /mnt/test/v/f "/mnt/test/v/$n$i"; done
btrfs -q subvolume snapshot -r /mnt/test/v /mnt/test/s; (btrfs send -q --proto 2 --compressed-data /mnt/test/s; echo $? > /tmp/rc) | { until [ -e /tmp/go ]; do sleep .1; done; cat > /tmp/stream; } &
sleep 2; [ ! -e /tmp/rc ] || exit 2   # send now waits for the reader: it wrote a part of the 2000 links, and comes to the data after them
btrfs balance start --full-balance /mnt/test || exit 2; sync; touch /tmp/go; wait; echo "send exits with $(cat /tmp/rc)"; dmesg | grep 'unable to find chunk map'
[ "$(cat /tmp/rc)" = 0 ] && btrfs receive -q -f /tmp/stream /mnt/scratch && cmp /mnt/test/s/f /mnt/scratch/s/f
