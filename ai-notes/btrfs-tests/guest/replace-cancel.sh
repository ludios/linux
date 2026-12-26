# "btrfs: commit the state of a device replace that was cancelled or failed". The filesystem must mount after a cancel and a clean unmount.
M=/mnt/test; dmsetup create source --table "0 $(blockdev --getsz /dev/vda) delay /dev/vda 0 100 /dev/vda 0 0"
mkfs.btrfs -q -f -d single -m single /dev/mapper/source; mount /dev/mapper/source $M; head -c 400M /dev/urandom > $M/old; sync
btrfs replace start -f 1 /dev/vdc $M; sleep 3; btrfs replace status -1 $M; btrfs replace cancel $M || exit 2
umount $M; btrfs device scan --forget; mount /dev/mapper/source $M; rc=$?; dmesg | grep -i btrfs | tail -n 3; exit $rc
