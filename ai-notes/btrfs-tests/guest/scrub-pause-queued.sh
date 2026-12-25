# btrfs: scrub: finish the queued stripes before pausing for a commit
M=/mnt/test; export DM_DISABLE_UDEV=1; sz=$(blockdev --getsz /dev/vda)
# on slow disks, files that scrub has queued are deleted, a transaction is committed, and new files get their space
for d in a b; do dmsetup create $d --table "0 $sz linear /dev/vd$d 0"; done
mkfs.btrfs -q -f -b 400M -d raid1 -m raid1 /dev/mapper/a /dev/mapper/b; mount -o noatime,nodiscard,device=/dev/mapper/b /dev/mapper/a $M
for i in $(seq 9999); do head -c 64K /dev/urandom > $M/x$i || break; done 2>/dev/null; sync
cat > /tmp/t.py <<'P'
import fcntl,os,re,struct,subprocess,sys,threading,time
M="/mnt/test/"
def out(c): return subprocess.run(c,shell=True,capture_output=True,text=True).stdout
C=[(int(re.search(r"devid 1 offset (\d+)",it)[1]),int(re.search(r"CHUNK_ITEM (\d+)",it)[1]),int(re.search(r"length (\d+)",it)[1]),int(re.search(r"devid 2 offset (\d+)",it)[1])) for it in re.split(r"\n\s*item \d+ key ",out("btrfs inspect-internal dump-tree -t chunk /dev/mapper/a")) if "CHUNK_ITEM" in it and "type DATA|RAID1" in it]
phys,start,ln,phys2=max(C,key=lambda c:c[2]); L={}; f=None
for l in out("filefrag -v /mnt/test/x*").splitlines():
    w=l.split()
    if l.startswith("File size of"): f=w[3]
    elif w and w[0]=="0:": L[f]=int(w[3].rstrip("."))*4096
old=[f for f,l in L.items() if start<=l<start+(2<<20)]
for f in [f for f,l in L.items() if start+ln-(4<<20)<=l<start+ln][:4]: os.unlink(f)
os.sync()   # a bit of free space, which the reservation below makes too small to do without this block group
print("data chunk: logical",start,"length",ln,"physical",phys,"; files to delete:",len(old))
fs=[x for x in os.listdir("/sys/fs/btrfs") if "-" in x][0]
for d in 1,2: open("/sys/fs/btrfs/%s/devinfo/%d/scrub_speed_max"%(fs,d),"w").write("1572864")
def delay(ms):   # slow reads, but only from the data chunk: scrub also reads the super blocks. Ends an earlier delay at once.
    for d,p in ("a",phys),("b",phys2):
        p//=512; n=ln//512; t="0 {p} linear /dev/vd{d} 0\\n{p} {n} delay /dev/vd{d} {p} {ms} /dev/vd{d} {p} 0\\n{e} {r} linear /dev/vd{d} {e}\\n".format(p=p,n=n,d=d,e=p+n,r=int(sys.argv[1])-p-n,ms=ms)
        print(out("printf '%s' | (dmsetup suspend --nolockfs %s; dmsetup reload %s; dmsetup resume %s) 2>&1"%(t,d,d,d)),end="")
delay(5000)
hold=open(M+"hold","wb",buffering=0); hold.write(bytes(65536))   # not written yet: with its reservation, the block group can't become read-only
r=[]
def scrub():
    a=bytearray(struct.pack("<4Q",1,phys,phys+ln,0)+bytes(992)); fd=os.open(M,os.O_RDONLY)
    try: fcntl.ioctl(fd,0xC400941B,a,True)
    except OSError as e: print("scrub:",e)
    r.extend(struct.unpack("<15Q",a[32:152]))
t=threading.Thread(target=scrub); t0=time.time(); t.start(); time.sleep(0.3)
for f in old: os.unlink(f)
os.sync(); print("committed after %.1f s"%(time.time()-t0)); n=0
try:
    while True:
        fd=os.open(M+"n%d"%n,os.O_CREAT|os.O_WRONLY); os.write(fd,os.urandom(65536)); os.fsync(fd); os.close(fd); n+=1
except OSError: pass
print("wrote",n,"new files after %.1f s"%(time.time()-t0))
for d in 1,2: open("/sys/fs/btrfs/%s/devinfo/%d/scrub_speed_max"%(fs,d),"w").write("0")
delay(0)
t.join(); print("scrub: data bytes",r[2],"csum errors",r[5],"uncorrectable",r[11])
if n<len(old)-2 or not r[2]: print("BAD: the test didn't work"); sys.exit(1)
sys.exit(1 if r[5] or r[11] else 0)
P
timeout 60 python3 -u /tmp/t.py $sz; bad=$?; umount $M; exit $bad
