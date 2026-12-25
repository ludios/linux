# "btrfs: hold the invalidate lock while cloning extents". Cloning a small file over pages that others read must not deadlock.
cat > /tmp/t.c <<'C'
#define _GNU_SOURCE
#include <err.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <unistd.h>
#include <linux/fs.h>
int main(int c, char **v) { // SRC DST
	static char b[262144]; volatile unsigned long *n = mmap(0, 4096, 3, MAP_SHARED | MAP_ANONYMOUS, -1, 0), last = 0; int s = open(v[1], O_RDWR | O_CREAT, 0600), d = open(v[2], O_RDWR | O_CREAT, 0600);
	if (pwrite(s, b, 500, 0) != 500 || fsync(s) || fallocate(s, 0, 0, 4096) || fsync(s) || pwrite(d, b, sizeof b, 0) != sizeof b || fsync(d)) err(2, "setup");
	for (int k = 0; k < 2; k++) if (!fork()) { int r = open(v[2], O_RDONLY); posix_fadvise(r, 0, 0, POSIX_FADV_RANDOM); srandom(k); for (;;) { off_t o = (1 + random() % 2) * 4096L; posix_fadvise(r, o, 4096, POSIX_FADV_DONTNEED); if (pread(r, b, 4096, o) < 0) _exit(1); } }
	if (!fork()) for (;; ++*n) { struct file_clone_range r = { .src_fd = s, .src_length = 4096, .dest_offset = (1 + random() % 2) * 4096L }; if (ioctl(d, FICLONERANGE, &r)) err(1, "clone"); }
	for (int i = 0; i < 4; i++) { sleep(10); printf("%lu clones\n", *n); fflush(stdout); if (*n == last) { puts("HANG"); return 1; } last = *n; }
	return 0;
}
C
gcc -O1 -w -o /tmp/t /tmp/t.c && mkfs.btrfs -q -f /dev/vda && mount /dev/vda /mnt/test || exit 2
/tmp/t /mnt/test/s /mnt/test/d; rc=$?; pkill -9 -x t; exit $rc
