# "btrfs: qgroup: skip deleted qgroups in the quick inherit, too". Deletes the qgroup that a new snapshot is to inherit from while the snapshot flushes data.
mkfs.btrfs -q -f /dev/vda && mount /dev/vda /mnt/test && cd /mnt/test && btrfs -q subvolume create src && btrfs quota enable . && btrfs quota rescan -w . || exit 2
for i in {1..80}; do
  head -c 8M /dev/urandom > src/f; btrfs qgroup create 1/$i . || exit 1
  btrfs subvolume snapshot -i 1/$i src s$i > /dev/null 2>&1 & sleep 0.0$((RANDOM % 7)); btrfs qgroup destroy 1/$i . 2> /dev/null; wait
  grep -q ' /mnt/test btrfs rw' /proc/mounts || { echo "read-only in round $i"; dmesg | grep -i abort | tail -n 2; exit 1; }
done
