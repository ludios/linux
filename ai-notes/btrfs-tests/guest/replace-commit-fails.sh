# "btrfs: don't finish a device replace if the commit before failed". The source of a replace can't be written where the metadata is, so the last
# commit before the devices are swapped fails. The replace must fail then, and leave the super block of the source alone.
M=/mnt/test; sz=$(blockdev --getsz /dev/vda)
dmsetup create src --table "0 $sz linear /dev/vda 0"; mkfs.btrfs -q -f -d single -m single /dev/mapper/src; mount /dev/mapper/src $M
head -c 300M /dev/urandom > $M/f; sync; sum=$(sha256sum < $M/f); fsid=$(btrfs filesystem show --raw $M | sed -n 's/.*uuid: //p')
read -r s n < <(btrfs inspect-internal dump-tree -t chunk /dev/mapper/src | awk '/length .* type METADATA/ || /type METADATA/{for(i=1;i<=NF;i++) if($i=="length") n=$(i+1); m=1} m && /stripe 0 devid/{print $NF/512, n/512; exit}')
echo $((32 << 20)) > /sys/fs/btrfs/$fsid/devinfo/1/scrub_speed_max
btrfs replace start -B -f 1 /dev/vdb $M & p=$!
# the metadata was copied first, and the last block group takes 9 s
[ -n "$n" ] || exit 2; sleep 4; btrfs replace status -1 $M | tr -d '\r'; echo "metadata: sectors $s + $n"
printf '0 %s linear /dev/vda 0\n%s %s flakey /dev/vda %s 0 3600 1 error_writes\n%s %s linear /dev/vda %s\n' $s $s $n $s $((s + n)) $((sz - s - n)) $((s + n)) | dmsetup reload src
dmsetup suspend --nolockfs --noflush src; dmsetup resume src; echo 0 > /sys/fs/btrfs/$fsid/devinfo/1/scrub_speed_max
wait $p; rc=$?; echo "replace: exit $rc"; dmesg | grep -E "BTRFS.*(errno|dev_replace)" | tail -n 4; umount $M; btrfs device scan --forget
echo "0 $sz linear /dev/vda 0" | dmsetup reload src; dmsetup suspend src; dmsetup resume src; echo 3 > /proc/sys/vm/drop_caches
mount -o ro,degraded /dev/mapper/src $M && [ "$(sha256sum < $M/f)" = "$sum" ] || { echo "the filesystem is lost"; exit 1; }; [ $rc != 0 ]
