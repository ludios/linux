# btrfs: scrub: don't skip the last P/Q stripe when resuming a scrub (7.3)
M=/mnt/test
mkfs.btrfs -q -f -b 1G -d raid5 -m raid1 /dev/vda /dev/vdb /dev/vdc 2>/dev/null; mount -o noatime,nodiscard /dev/vda $M
cat > /tmp/t.py <<'P'
import fcntl,mmap,os,re,struct,subprocess,sys,threading,time
M="/mnt/test/"
def out(c): return subprocess.run(c,shell=True,capture_output=True,text=True).stdout
# more than a chunk full of files that have a data stripe each
buf=os.urandom(65536)
for i in range(3800):
    with open(M+"f%d"%i,"wb") as f: f.write(buf)
os.sync()
c,ln,st=min((int(re.search(r"CHUNK_ITEM (\d+)",it)[1]),int(re.search(r"length (\d+)",it)[1]),[tuple(map(int,x)) for x in re.findall(r"stripe \d+ devid (\d+) offset (\d+)",it)]) for it in re.split(r"\n\s*item \d+ key ",out("btrfs inspect-internal dump-tree -t chunk /dev/vda")) if "DATA|RAID5" in it)
L={}; f=None
for l in out("cd /mnt/test; filefrag -v f*").splitlines():
    w=l.split()
    if l.startswith("File size of"): f=w[3]
    elif w and w[0]=="0:": L[f]=int(w[3].rstrip("."))*4096
# In the last 192 full stripes of the chunk, the device that has the last P stripe has 128 data stripes: as many as scrub queues at most. Only these stay.
rows=ln//131072; dev,phys=st[(rows-1+2)%3]; d="/dev/vd"+" abc"[dev]; keep=0
for f,l in L.items():
    if c<=l<c+(rows-192)*131072: os.unlink(M+f)
    elif l<c+ln: keep+=1
os.sync(); print("chunk",c,"full stripes",rows,"; files left in the last 192:",keep,"; last P stripe on",d)
out("umount /mnt/test"); m=mmap.mmap(-1,4096); p=phys+(rows-1)*65536
fd=os.open(d,os.O_RDWR|os.O_DIRECT); os.preadv(fd,[m],p); good=m[:]; m[:]=os.urandom(4096); os.pwritev(fd,[m],p)
out("btrfs device scan; mount /dev/vda /mnt/test"); fs=[x for x in os.listdir("/sys/fs/btrfs") if "-" in x][0]; speed="/sys/fs/btrfs/%s/devinfo/%d/scrub_speed_max"%(fs,dev)
def scrub(start):
    a=bytearray(struct.pack("<4Q",dev,start,phys+ln//2,0)+bytes(1992)); x=os.open(M,os.O_RDONLY)   # more than 1024 bytes: else Python drops the result after an error
    try: fcntl.ioctl(x,0xC400941B,a,True); e=0
    except OSError as o: e=o.errno
    os.close(x); return e,struct.unpack("<15Q",a[32:152])[13]
# with this limit, scrub waits when all 128 are queued. If it is cancelled then, it finishes these, and is at the last P stripe.
open(speed,"w").write("7864320"); r=[]; t=threading.Thread(target=lambda: r.extend(scrub(phys))); t.start(); time.sleep(0.6)
x=os.open(M,os.O_RDONLY); fcntl.ioctl(x,0x941C); os.close(x); t.join(); open(speed,"w").write("0")
print("cancelled scrub: errno",r[0],"; stripes done",(r[1]-phys)//65536); print("resumed scrub: errno",scrub(r[1])[0])
out("umount /mnt/test; blockdev --flushbufs "+d); os.preadv(fd,[m],p); ok=m[:]==good
print("the last P stripe is","right" if ok else "still wrong")
if keep!=384 or r[0]!=125 or (r[1]-phys)//65536 not in (rows-1,rows): print("BAD: the test didn't work"); ok=False
sys.exit(not ok)
P
python3 /tmp/t.py
