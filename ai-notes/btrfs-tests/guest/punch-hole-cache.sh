# "btrfs: hold the invalidate lock while punching a hole's page cache". While two processes read the range, it must read as zeroes after each
# hole punch or zero range.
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
int main(int c, char **v) { // FILE ZERO_RANGE PAGES
	int zero = atoi(v[2]), n = atoi(v[3]), loops = 0, stale = 0; size_t len = n * 4096UL; off_t off = 65536; char *b = malloc(len); pid_t k[2]; time_t end = time(0) + 12;
	int fd = open(v[1], O_RDWR | O_CREAT | O_TRUNC, 0600); if (fd < 0 || ftruncate(fd, 1 << 20)) err(2, "open");
	for (int i = 0; i < 2; i++) if (!(k[i] = fork())) { int r = open(v[1], O_RDONLY); posix_fadvise(r, 0, 0, POSIX_FADV_RANDOM); for (;;) for (int j = 0; j < n; j++) if (pread(r, b, 4096, off + j * 4096L) < 0) _exit(1); }
	for (; time(0) < end; loops++) {
		memset(b, 'A' + loops % 26, len); if (pwrite(fd, b, len, off) != (ssize_t)len || fdatasync(fd)) err(2, "write");
		if (fallocate(fd, (zero ? FALLOC_FL_ZERO_RANGE : FALLOC_FL_PUNCH_HOLE) | FALLOC_FL_KEEP_SIZE, off, len) || pread(fd, b, len, off) != (ssize_t)len) err(2, "fallocate");
		size_t i = 0; while (i < len && !b[i]) i++; stale += i < len;
	}
	kill(k[0], SIGKILL); kill(k[1], SIGKILL); printf("%s, %d pages: old data after %d of %d rounds\n", zero ? "zero range" : "punch hole", n, stale, loops); return stale > 0;
}
C
gcc -O1 -o /tmp/t /tmp/t.c && mkfs.btrfs -q -f /dev/vda && mount /dev/vda /mnt/test || exit 2
for a in "0 1" "1 1" "0 4"; do /tmp/t /mnt/test/f $a || bad=1; done; exit ${bad:-0}
