# "btrfs: restore the private data of a data folio that is dirtied without it" (7.3; needs large folios). process_vm_writev() pins pages of a
# shared mapping while MADV_COLD splits their folios. Without the fix, the kernel oopses.
cat > /tmp/t.c <<'C'
#define _GNU_SOURCE
#include <err.h>
#include <fcntl.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/uio.h>
#include <unistd.h>
static char *map; static size_t len = 4 << 20; static int fd; static volatile int stop;
static void *syncer(void *a) { while (!stop) { fdatasync(fd); for (size_t i = 4096; i < len; i += 65536) madvise(map + i, 4096, MADV_COLD); } return a; }
int main(int c, char **v) {
	int sfd = open(v[1], O_RDONLY); fd = open(v[2], O_RDWR | O_CREAT | O_TRUNC, 0644); if (sfd < 0 || fd < 0) err(1, "open");
	char *b = malloc(len); memset(b, 'b', len); if (write(fd, b, len) != (ssize_t)len) err(1, "write");
	map = mmap(NULL, len, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0); if (map == MAP_FAILED) err(1, "mmap");
	pthread_t t; pthread_create(&t, 0, syncer, 0);
	for (int i = 0; i < 60; i++) {
		posix_fadvise(sfd, 0, 0, POSIX_FADV_DONTNEED); char *s = mmap(NULL, len, PROT_READ, MAP_PRIVATE, sfd, 0); madvise(s, len, MADV_RANDOM);
		struct iovec l = { s, len }, r = { map, len }; if (process_vm_writev(getpid(), &l, 1, &r, 1, 0) != (ssize_t)len) warn("process_vm_writev");
		munmap(s, len);
	}
	stop = 1; pthread_join(t, 0); return 0;
}
C
gcc -O1 -o /tmp/t /tmp/t.c -lpthread || exit 2
mkfs.btrfs -q -f /dev/vda && mount /dev/vda /mnt/test && head -c 4M /dev/zero > /mnt/test/src && sync && timeout 100 /tmp/t /mnt/test/src /mnt/test/dst; rc=$?
umount /mnt/test; btrfs check /dev/vda > /dev/null 2>&1 && [ $rc = 0 ] && ! dmesg | grep -E 'BUG|WARNING'
