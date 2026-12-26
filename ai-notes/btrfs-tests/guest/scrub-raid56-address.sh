# btrfs: scrub: print the right device and address for RAID56
. /out/raid56.lib
raid5file 2M; devs /dev/vda /dev/vdb /dev/vdc
for i in 1 2 3 4 5 6; do
    row $L $i; [ $((i % 2)) = 0 ] && d=$A x=$AP || d=$B x=$BP; x=$((x + 4096 * i)); corrupt $d $x
    devs /dev/vda /dev/vdb /dev/vdc; mount /dev/vda $M; dmesg -C; btrfs scrub start -B $d > /dev/null 2>&1; umount $M
    expect "message" "$(dmesg | grep -o 'on dev.*physical [0-9]*' | sort -u)" "on dev $d physical $x"
done
umount $M 2>/dev/null; exit $bad
