# "btrfs: don't evict deleted inodes while holding a transaction handle". While a new file in a/b is fsynced, b moves away and a is removed. The fsync can
# then drop the last reference to a, and must not evict it: without the fix, an assertion fails within seconds, or without assertions, unmount warns of a leak.
M=/mnt/test
mkfs.btrfs -q -f /dev/vda && mount -o noatime /dev/vda $M || exit 2
cat > /tmp/t.c <<'C'
#include <err.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <sys/xattr.h>
#include <time.h>
#include <unistd.h>
#define OK(x) do { if ((x) < 0) err(1, "%s", #x); } while (0)
int main(int argc, char **argv) {
    char *p = argv[1], x[3000] = "", a[9], b[9], f[9], c[9], g[9]; int fd, s, n = 0; time_t end = time(0) + 60;
    sprintf(a, "a%s", p); sprintf(b, "a%s/b", p); sprintf(f, "a%s/b/f", p); sprintf(c, "c%s", p); sprintf(g, "c%s/f", p); srand(atoi(p));
    for (; time(0) < end; n++) {
        OK(mkdir(a, 0755)); OK(mkdir(b, 0755)); OK(fd = open(f, O_CREAT | O_RDWR, 0644)); OK(write(fd, x, 1));
        for (char k[] = "user.0"; k[5] < '4'; k[5]++) OK(setxattr(a, k, x, sizeof x, 0));       // so that logging it takes longer
        if (!fork()) _exit(fsync(fd) != 0);
        for (volatile int i = rand() % 200000; i > 0; i--);
        OK(rename(b, c)); OK(rmdir(a)); OK(wait(&s)); if (s) errx(1, "fsync failed");
        OK(close(fd)); OK(unlink(g)); OK(rmdir(c));
    }
    printf("%d rounds\n", n); return n < 100;
}
C
gcc -O1 -o /tmp/t /tmp/t.c && cd $M || exit 2
for p in {1..12}; do /tmp/t $p & pids+=($!); done; for p in "${pids[@]}"; do wait $p || rc=1; done
cd / && umount $M && btrfs check /dev/vda > /tmp/check 2>&1 || { cat /tmp/check; rc=1; }
dmesg | grep -E 'WARNING:|BUG:' && rc=1; exit ${rc:-0}
