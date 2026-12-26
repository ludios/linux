# "btrfs: lock the range that readahead adds for a compressed extent". Readahead of a compressed extent goes beyond the range that it has locked, up to the end of the extent (btrfs_readahead_expand()). The second
# half of an extent, while two processes read the first half, must read as zeroes after each hole punch or zero range. Without the fix, one round in 500 to 5000 fails, so that a run can pass.
cat > /tmp/t.c <<'C'
#define _GNU_SOURCE
#include <err.h>
#include <fcntl.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include <linux/falloc.h>
int main(int c, char **v) { // FILE ZERO_RANGE
	int zero = atoi(v[2]), loops = 0, stale = 0; size_t half = 65536; char *b = malloc(2 * half); pid_t k[2]; time_t end = time(0) + 15;
	int fd = open(v[1], O_RDWR | O_CREAT | O_TRUNC, 0600); if (fd < 0 || ftruncate(fd, 1 << 20)) err(2, "open");
	for (int i = 0; i < 2; i++) if (!(k[i] = fork())) { int r = open(v[1], O_RDONLY); for (;;) { posix_fadvise(r, 0, half, POSIX_FADV_DONTNEED); if (pread(r, b, 4096, 0) < 0) _exit(1); } }
	for (; time(0) < end; loops++) {
		memset(b, 'A' + loops % 26, 2 * half); if (pwrite(fd, b, 2 * half, 0) != (ssize_t)(2 * half) || fdatasync(fd)) err(2, "write");
		if (fallocate(fd, (zero ? FALLOC_FL_ZERO_RANGE : FALLOC_FL_PUNCH_HOLE) | FALLOC_FL_KEEP_SIZE, half, half) || pread(fd, b, half, half) != (ssize_t)half) err(2, "fallocate");
		size_t i = 0; while (i < half && !b[i]) i++; stale += i < half;
	}
	kill(k[0], SIGKILL); kill(k[1], SIGKILL); printf("%s: old data after %d of %d rounds\n", zero ? "zero range" : "punch hole", stale, loops); return stale > 0;
}
C
gcc -O1 -o /tmp/t /tmp/t.c && mkfs.btrfs -q -f /dev/vda && mount -o compress-force=zstd /dev/vda /mnt/test || exit 2
for a in 0 1; do /tmp/t /mnt/test/f $a || bad=1; done; filefrag -v /mnt/test/f | head -n 6; exit ${bad:-0}
