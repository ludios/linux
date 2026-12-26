# "iomap: return the short count when a partial direct write fails". However an append with O_DIRECT ends, the file must have grown by the
# count that it returned (or not at all after an error). The buffer's second half isn't resident, or the disk gets full.
cat > /tmp/uring.c <<'C'
#include <fcntl.h>
#include <linux/io_uring.h>
#include <stdio.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/syscall.h>
#include <unistd.h>
int main(int c, char **v) {
	size_t n = 1 << 20; struct io_uring_params p = {0}; int fd = open(v[1], O_WRONLY | O_APPEND | 040000), r = syscall(__NR_io_uring_setup, 4, &p);
	char *sq = mmap(0, p.sq_off.array + 64, 3, MAP_SHARED, r, IORING_OFF_SQ_RING), *cq = mmap(0, p.cq_off.cqes + 128, 3, MAP_SHARED, r, IORING_OFF_CQ_RING);
	struct io_uring_sqe *s = mmap(0, 4 * sizeof *s, 3, MAP_SHARED, r, IORING_OFF_SQES); char *b = mmap(0, n, 3, MAP_PRIVATE | 0x20, -1, 0);
	if (fd < 0 || r < 0 || s == MAP_FAILED) { perror("setup"); return 1; }
	memset(b, 'b', n / 2); memset(s, 0, sizeof *s); s->opcode = IORING_OP_WRITE; s->fd = fd; s->addr = (unsigned long)b; s->len = n; s->off = -1;
	*(unsigned *)(sq + p.sq_off.array) = 0; __atomic_store_n((unsigned *)(sq + p.sq_off.tail), 1, __ATOMIC_RELEASE);
	syscall(__NR_io_uring_enter, r, 1, 1, IORING_ENTER_GETEVENTS, 0, 0); printf("%d\n", ((struct io_uring_cqe *)(cq + p.cq_off.cqes))->res); return 0;
}
C
gcc -w -o /tmp/uring /tmp/uring.c || exit 2
cat > /tmp/t.py <<'P'
import mmap, os, subprocess, sys
M = '/mnt/test'; n = 1 << 20; bad = 0
def new(name, nocow, prealloc):
    f = f'{M}/{name}'; open(f, 'w').close()
    if nocow: subprocess.run(['chattr', '+C', f])
    subprocess.run(['fallocate', '-n', '-l', str(prealloc), f]); fd = os.open(f, os.O_WRONLY); os.write(fd, b'a' * 65536); os.fsync(fd); os.close(fd); return f
def judge(what, f, res):
    global bad; grown = os.stat(f).st_size - 65536; ok = grown == max(res, 0); bad |= not ok; print(f'{what}: returned {res}, the file grew by {grown}' + ('' if ok else ' FAILED'))
def write(f, flags):
    fd = os.open(f, os.O_WRONLY | os.O_DIRECT | os.O_APPEND); m = mmap.mmap(-1, n, mmap.MAP_PRIVATE | mmap.MAP_ANONYMOUS); m[:n // 2] = b'b' * (n // 2)
    try: return os.pwritev(fd, [m], 0, flags)
    except OSError as e: return -e.errno
for nocow in (True, False):
    k = 'nocow' if nocow else 'cow'; f = new('p' + k, nocow, 16 * n); judge(k + ', RWF_NOWAIT', f, write(f, os.RWF_NOWAIT))
    f = new('u' + k, nocow, 16 * n); judge(k + ', io_uring', f, int(subprocess.check_output(['/tmp/uring', f])))
f = new('full', False, 131072); fd = os.open(M + '/fill', os.O_WRONLY | os.O_CREAT)
for sz in (n, 65536, 4096):
    try:
        while True: os.write(fd, b'f' * sz)
    except OSError: pass
os.close(fd); os.sync(); judge('disk full', f, write(f, 0)); sys.exit(bad)
P
for o in defaults nodatasum; do echo "== $o"; mkfs.btrfs -q -f -b 400M /dev/vda && mount -o $o /dev/vda /mnt/test || exit 2; python3 -I /tmp/t.py || bad=1; umount /mnt/test; done; exit ${bad:-0}
