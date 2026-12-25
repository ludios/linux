# "btrfs: don't warn if a resumed device replace fails" (7.3). All disks fail in the middle of a replace, so that the next mount resumes it.
M=/mnt/test n=$(blockdev --getsz /dev/vda) T=(); T[1]="0 $n delay /dev/vda 0 100 /dev/vda 0 0" T[2]="0 $n linear /dev/vdb 0" T[3]="0 $n linear /dev/vdc 0"
for i in 1 2 3; do dmsetup create d$i --table "${T[i]}"; done; mkfs.btrfs -q -f -d raid1 -m raid1 /dev/mapper/d[12] && mount /dev/mapper/d1 $M && head -c 400M /dev/urandom > $M/f && sync || exit 2
btrfs replace start -B -r -f 2 /dev/mapper/d3 $M & sleep 2; for i in 1 2 3; do dmsetup wipe_table --noflush d$i; done; wait; umount $M; btrfs device scan --forget
for i in 1 2 3; do dmsetup load d$i --table "${T[i]}"; dmsetup resume d$i; btrfs device scan /dev/mapper/d$i; done; dmesg -C; mount /dev/mapper/d1 $M || exit 2
btrfs replace status -1 $M | tee /tmp/s; grep -q '% done' /tmp/s || exit 2; fsfreeze -f $M; sleep 1; fsfreeze -u $M; sleep 1; btrfs replace status -1 $M; ! dmesg | grep WARNING
