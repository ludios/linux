# "btrfs: take the backup roots from the commit roots". While subvolumes are created during commits, no backup root may be newer than the super
# block, and rescue=usebackuproot must work when the tree root is lost.
cat > /tmp/t.py <<'P'
import mmap, os, struct, subprocess, sys, threading, time
M = '/mnt/test'; D = '/dev/mapper/A'; n = int(subprocess.check_output(['blockdev', '--getsz', '/dev/vda']))
def sh(c, inp=None): return subprocess.run(['bash', '-c', c], input=inp, capture_output=True, text=True)
def table(t): sh('dmsetup suspend --nolockfs A; dmsetup load A; dmsetup resume A', t)
def sup():
    fd = os.open('/dev/vda', os.O_RDONLY | os.O_DIRECT); m = mmap.mmap(-1, 4096); os.preadv(fd, [m], 65536); os.close(fd)
    return *struct.unpack_from('<QQ', m, 72), [struct.unpack_from('<QQ', m, 0xb2b + 168 * i) for i in range(4)]
sh('dmsetup create A', f'0 {n} linear /dev/vda 0\n'); sh(f'mkfs.btrfs -q -f {D} && mount -o nodiscard,commit=300 {D} {M}'); table(f'0 {n} delay /dev/vda 0 0 /dev/vda 0 100\n')
stop = False; newer = 0
def mk():
    i = 0
    while not stop: i += 1; sh(f'btrfs subvolume create {M}/s{i}'); time.sleep(.02)
t = threading.Thread(target=mk); t.start()
for i in range(20):
    open(f'{M}/f{i}', 'w').write('x'); sh(f'sync -f {M}'); gen, root, slots = sup(); newer += any(g > gen for _, g in slots)
table(f'0 {n} error\n'); stop = True; t.join(); gen, root, slots = sup(); sh('umount ' + M); table(f'0 {n} linear /dev/vda 0\n')
print(f'{newer} of 20 commits have a backup root newer than the super block')
copies = [l for l in sh(f'btrfs-map-logical -l {root} {D}').stdout.splitlines() if 'physical' in l]
if not copies: sys.exit('no tree root')
for l in copies: sh(f"dd if=/dev/zero of={D} bs=4096 seek={int(l.split('physical')[1].split()[0]) // 4096} count=4 conv=notrunc,fsync")
r = sh(f'mount -o ro,rescue=usebackuproot {D} {M}'); print('rescue=usebackuproot: exit', r.returncode, r.stderr.strip()); sys.exit(newer > 0 or r.returncode != 0)
P
python3 -I /tmp/t.py
