# btrfs: scrub: don't compute P/Q from a hole that couldn't be read
. /out/raid56.lib
# the disk with the parity is missing and replaced, and a hole of a data stripe can't be read: the replace mustn't make up a parity without saying so
mkfs.btrfs -q -f -b 1G -d raid5 -m raid1 /dev/vda /dev/vdb /dev/vdc 2>/dev/null; mount /dev/vda $M
dd if=/dev/urandom of=$M/f bs=64K count=400 oflag=direct status=none; sync
read -r f L <<< "$(filefrag -v $M/f | awk '$1 ~ /^[0-9]+:$/ && $6+0>n{n=$6+0; f=$2*4096; l=$4*4096} END{print f,l}')"; stripe $L 9; o=$((f + S - L)) # in its longest contiguous part
[ "$(get $M/f $((o + 65536)))" = "$(sect ${D[1]} ${O[1]})" ] || { echo "BAD: f isn't contiguous"; bad=1; }
fallocate -p -o $((o + 65536)) -l 64K $M/f; sync; umount $M; echo "hole on ${D[1]} ${O[1]}, parity on ${D[2]}"
p=${D[2]: -1}; devid=$(($(printf %d "'$p") - 96)); h=${D[1]: -1}; good=$(sect ${D[2]} ${O[2]})
dmsetup create $h --table "0 $(blockdev --getsz ${D[1]}) dust ${D[1]} 0 4096"; dmsetup message $h 0 addbadblock $((O[1] / 4096)); dmsetup message $h 0 enable
devs /dev/mapper/$h ${D[0]}; mount -o degraded ${D[0]} $M; btrfs replace start -B -f $devid /dev/vdd $M; expect "replace: exit code" $? 0
n=$(uncorr); btrfs replace status -1 $M; echo "parity $(sect /dev/vdd ${O[2]}), right is $good"
[ "$(sect /dev/vdd ${O[2]})" = $good ] || [ $n -gt 0 ] || { echo "BAD: wrong parity, and no error"; bad=1; }
expect "uncorrectable errors" $n 1; umount $M; exit $bad
