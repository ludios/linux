# "btrfs: don't abort when splitting a checksum item of a log tree fails" (7.3). Fsyncs of files that share 4K pieces of a file that was logged
# in the same transaction, while metadata is nearly full: some log tree block can't be allocated, and that must not abort the transaction.
cat > /tmp/t.c <<'C'
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <linux/btrfs.h>
#include <linux/fs.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>
static volatile int stop, dead;
static void check(int failed) { if (failed && (errno == EROFS || errno == EIO)) dead = 1; }
static void *hog(void *a) { // fills metadata with inline files, and frees some when it is full
	char p[64], b[2040]; long n = 0; unsigned s = 7;
	for (memset(b, 'h', sizeof b); !stop && !dead;) {
		sprintf(p, "h/%ld", n); int fd = open(p, O_CREAT | O_WRONLY, 0600), ok = fd >= 0 && write(fd, b, sizeof b) >= 0; check(!ok); if (fd >= 0) close(fd);
		if (ok) { n++; continue; }
		for (int i = 0; i < 1000 && n; i++) { sprintf(p, "h/%ld", --n); unlink(p); }
		usleep(rand_r(&s) % 100000);
	}
	return 0;
}
static unsigned long long gen(int fd) { struct btrfs_ioctl_fs_info_args a = { .flags = BTRFS_FS_INFO_FLAG_GENERATION }; ioctl(fd, BTRFS_IOC_FS_INFO, &a); return a.generation; }
static void *cloner(void *a) {
	unsigned s = 100 + (long)a; char p[64]; int *b = malloc(4 << 20);
	while (!stop && !dead) {
		sprintf(p, "a%ld", (long)a); unlink(p); int f = open(p, O_CREAT | O_RDWR | O_TRUNC, 0600); for (int i = 0; i < 1 << 20; i++) b[i] = rand_r(&s);
		if (f < 0 || write(f, b, 4 << 20) < 0 || fsync(f)) { check(1); if (f >= 0) close(f); usleep(1000); continue; }
		unsigned long long g = gen(f);
		for (int i = 0; i < 6 && !stop && !dead && gen(f) == g; i++) {
			sprintf(p, "b%ld.%d", (long)a, rand_r(&s) % 200); int d = open(p, O_CREAT | O_RDWR, 0600); if (d < 0) { check(1); continue; }
			for (int k = 0; k < 60; k++) { struct file_clone_range c = { f, (1 + rand_r(&s) % 1022) * 4096, 4096, k * 4096 }; if (ioctl(d, FICLONERANGE, &c)) { check(1); break; } }
			check(fsync(d)); close(d);
		}
		close(f);
	}
	return 0;
}
int main(int c, char **v) { // SECONDS, in the filesystem
	pthread_t t[5]; mkdir("h", 0700); pthread_create(t, 0, hog, 0); for (long i = 1; i < 5; i++) pthread_create(t + i, 0, cloner, (void *)i);
	for (int i = atoi(v[1]) * 10; i > 0 && !dead; i--) usleep(100000);
	stop = 1; for (int i = 0; i < 5; i++) pthread_join(t[i], 0);
	return dead;
}
C
gcc -O1 -w -pthread -o /tmp/t /tmp/t.c || exit 2
M=/mnt/test; T=/sys/kernel/tracing; mount -t tracefs t $T 2> /dev/null; echo 'r:split btrfs_split_item ret=$retval:s32' > $T/kprobe_events && echo 'ret == -28' > $T/events/kprobes/split/filter && echo 1 > $T/events/kprobes/split/enable || exit 2
rounds=5; case $(uname -r) in 6.*) rounds=1; echo 'In 6.18, log trees may use the global reserve, so no split is expected to fail';; esac
for ((i = 1; i <= rounds; i++)); do
    mkfs.btrfs -q -f -n 4096 --csum sha256 -b 1500M -m single -d single /dev/vda && mount -o commit=300,nodiscard /dev/vda $M || exit 2
    # Metadata gets a 168M block group and no other: use enough of it for a second one, free that, and give the unallocated space to data.
    (cd $M; mkdir pre; head -c 60000000 /dev/zero | split -b 1900 -a 5 - pre/z; sync -f .; rm -rf pre; sync -f .; fallocate -l 400M room; for s in 64M 1M; do for j in {1..99}; do fallocate -l $s fill$s$j 2> /dev/null || break; done; done; rm room; sync -f .)
    (cd $M; /tmp/t 12); rc=$?; failed=$(grep -c 'split:' $T/trace); umount $M
    echo "round $i: $failed splits of checksum items failed; unmounted"
    [ $rc = 0 ] || { echo 'FAILED: the filesystem went read-only'; dmesg | grep aborted; exit 1; }
    btrfs check /dev/vda > /tmp/check 2>&1 || { cat /tmp/check; exit 1; }
    ((failed)) && exit 0
done
((rounds == 1)) || { echo 'no split failed: nothing tested'; exit 2; }
