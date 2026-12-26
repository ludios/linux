# btrfs: scrub: go on after an unrepairable sector in a RAID56 full stripe
. /out/raid56.lib
# a tree block of a RAID5 is beyond repair: the disk with its parity can be replaced, its own disk can't, as with other profiles
mkfs.btrfs -q -f -b 1G -d raid5 -m raid5 /dev/vda /dev/vdb /dev/vdc 2>/dev/null; mount /dev/vda $M
for i in $(seq 6000); do : > $M/a-file-with-a-name-of-some-length-$i; done; sync; umount $M
# a leaf whose neighbour in the column is in use, too: otherwise the replace's own commits may write there, which changes the parity
leaves=$(btrfs inspect-internal dump-tree -t 5 /dev/vda | awk '$1=="leaf" && $2 ~ /^[0-9]+$/{print $2}')
for B in $(sed 1,9d <<< "$leaves"); do stripe $B 0; i=$(((B - S) / 65536)) x=$(((B - S) % 65536)); grep -qx $((S + (1 - i) * 65536 + x)) <<< "$leaves" && found=1 && break; done; [ -n "${found:-}" ] || exit 2
corrupt ${D[i]} $((O[i] + x)); corrupt ${D[N]} $((O[N] + x)); p=$(sect ${D[N]} $((O[N] + x))); echo "tree block $B on ${D[i]}, parity on ${D[N]}"
c=${D[N]: -1}; devs /dev/vda /dev/vdb /dev/vdc; mount /dev/vda $M; btrfs replace start -B -K -f $(($(printf %d "'$c") - 96)) /dev/vdd $M; expect "replace of the disk with the parity: exit code" $? 0
expect "uncorrectable errors" "$(uncorr)" 4; expect "parity on the target" "$(sect /dev/vdd $((O[N] + x)))" $p
c=${D[i]: -1}; btrfs replace start -B -K -f $(($(printf %d "'$c") - 96)) /dev/vde $M; expect "replace of the disk with the tree block: exit code" $? 1
umount $M; exit $bad
