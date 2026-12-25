# "btrfs: don't fail commits because a replace target is missing" and "btrfs: don't remove the source of a suspended device replace". The target
# of a suspended replace is still registered, but can't be opened at the mount. The filesystem must work, and the source can't be removed.
. /out/raid56.lib
s=/dev/mapper/src t=/dev/mapper/tgt; tgt() { dmsetup create tgt --table "$(plain tgt /dev/vdb)"; }
suspended() { # MKFS-OPTIONS DISK...: a replace of device 1 whose target has gone, on a filesystem mounted with -o degraded
    dmsetup create src --table "$(plain src /dev/vda)"; tgt; mkfs.btrfs -q -f "$@" || exit 2; mount $s $M || exit 2; head -c 300M /dev/urandom > $M/f; sync; sha256sum $M/f > /tmp/sum
    speed 1 20M; btrfs replace start -K -f 1 $t $M || exit 2; sleep 1; running; mount -o remount,ro $M; until umount $M 2> /dev/null; do sleep .1; done; dmsetup remove tgt
    mount -o degraded $s $M || { echo "BAD: no degraded mount"; bad=1; return 1; }; btrfs replace status -1 $M | grep -q suspended || { echo "the replace isn't suspended"; exit 2; }; }
again() { # with the target again, the replace must start over and finish
    umount $M; tgt; mount $s $M || { echo "BAD: no mount with the target"; bad=1; return; }; speed 1 0; finished; btrfs replace status -1 $M; umount $M; btrfs device scan --forget; dmsetup remove src
    mount $t $M || { echo "BAD: the new disk doesn't mount"; bad=1; return; }; sha256sum --quiet -c /tmp/sum && head -c 4 $M/new > /dev/null || { echo "BAD: damaged files"; bad=1; }; umount $M; btrfs device scan --forget; dmsetup remove_all; }
if suspended -m single $s; then echo new > $M/new; sync; echo x > $M/x && sync $M/x || { echo "BAD: the filesystem is read-only"; bad=1; }; again; fi
umount $M 2> /dev/null; btrfs device scan --forget; dmsetup remove_all; dmesg | grep -E "errors while writing|aborted" && bad=1; dmesg -C
suspended -d single -m raid1 $s /dev/vdc /dev/vdd || exit 1
btrfs device remove 1 $M 2> /tmp/err && { echo "BAD: the source was removed"; bad=1; }; cat /tmp/err
btrfs replace status -1 $M; btrfs replace cancel $M || { echo "BAD: no cancel"; bad=1; }; btrfs device remove 1 $M; expect "removing the source after the cancel" $? 0
sha256sum --quiet -c /tmp/sum || bad=1; umount $M; dmesg | grep -E "KASAN|BUG:|WARNING:" && bad=1; exit $bad
