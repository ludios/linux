// The load of powerfail.py: many threads in a few shared directories, each name written by one thread only, so that the journal
// has the exact history of each name. Fsyncs come from everywhere. After each fsync, a mark goes into the dm-log-writes log.
#define _GNU_SOURCE
#include <err.h>
#include <errno.h>
#include <fcntl.h>
#include <linux/dm-ioctl.h>
#include <linux/futex.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/resource.h>
#include <sys/stat.h>
#include <sys/statvfs.h>
#include <sys/syscall.h>
#include <sys/xattr.h>
#include <time.h>
#include <unistd.h>

enum { K_CREATE = 1, K_NAME, K_WRITE, K_XATTR, K_FSYNC, K_SYNC, K_MARK, K_THREAD };
struct rec { uint64_t t0, t1, d1, v1, d2, v2, ino; uint32_t b0, b1, ver, len; int32_t err; uint16_t tid; uint8_t kind, isdir; char n1[20], n2[20]; };
_Static_assert(sizeof(struct rec) == 120, "rec");
struct th { int id; struct rec *r; size_t n, cap; uint64_t rng; char *buf; _Atomic uint64_t ops; };
struct file { uint64_t ino; uint32_t size, ver; int names, bad, synced; };     // synced: fsynced by its owner, so that a rename over another file needs no commit
struct partner { struct th t; _Atomic int cmd; int fd, spin; };        // cmd: 0 idle, 1 fsync, 2 close, 3 exit, 4 drop the caches

static int SHARED = 3, WORKERS = 8, DIRS = 6, SYNCERS = 6, WRITERS = 0, LINKS = 0, RACE = 1, XDIR = 30, COMMIT_MS = 300, DROPC_MS = 0, BIGMB = 64, MARGIN = 200, STATICS = 20, PAUSE = 0, PRESYNC = 30, DIRSYNC = 8, EARLY = 0, HOGS = 0, NICE = 0;
enum { NS = 8, NP = 10, MAXT = 256, MAXF = 1 << 20 };
static const char *M, *DM; static int root, dfd[16], ctl, bigfd[3]; static uint64_t dino[16], bigino[3]; static int bigblocks;
static atomic_int stop; static struct th *all[MAXT]; static atomic_int nall;

static uint64_t now(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return t.tv_sec * 1000000000ull + t.tv_nsec; }
static uint64_t rnd(struct th *t) { uint64_t x = t->rng; x ^= x << 13; x ^= x >> 7; x ^= x << 17; return t->rng = x; }
static int pct(struct th *t, int p) { return (int)((rnd(t) >> 8) % 100) < p; }
static int below(struct th *t, int n) { return (rnd(t) >> 11) % n; }
static struct rec *add(struct th *t, int kind) {
    if (t->n == t->cap) { t->cap = t->cap ? t->cap * 2 : 1024; t->r = realloc(t->r, t->cap * sizeof *t->r); if (!t->r) err(3, "realloc"); }
    struct rec *r = &t->r[t->n++]; memset(r, 0, sizeof *r); r->kind = kind; r->tid = t->id; atomic_fetch_add(&t->ops, 1); return r;
}
static void init(struct th *t, uint64_t seed) {
    t->id = atomic_fetch_add(&nall, 1); if (t->id >= MAXT) errx(3, "too many threads");
    all[t->id] = t; t->rng = (seed + 1) * 0x9E3779B97F4A7C15ull ^ (t->id + 1) * 0xD1B54A32D192ED03ull; for (int i = 0; i < 9; i++) rnd(t); t->buf = aligned_alloc(4096, MAXF + 4096);
}
static void hello(struct th *t) { struct rec *r = add(t, K_THREAD); r->ino = gettid(); r->t0 = r->t1 = now(); }
static void die(const char *w) { fprintf(stderr, "FATAL: %s: %s\n", w, strerror(errno)); system("dmesg | tail -n 60 >&2"); _exit(3); }
static int ok(int e) { return e == 0 || e == ENOSPC; }                      // anything else is a failure of the filesystem

static void mark(struct th *t) {
    struct buf { struct dm_ioctl io; struct dm_target_msg msg; char s[80]; } a; memset(&a, 0, sizeof a);
    a.io.version[0] = DM_VERSION_MAJOR; a.io.data_size = sizeof a; a.io.data_start = offsetof(struct buf, msg); strcpy(a.io.name, DM);
    uint64_t t0 = now(); sprintf(a.s, "mark %d-%llu", t->id, (unsigned long long)t0);
    if (ioctl(ctl, DM_TARGET_MSG, &a)) die("mark");
    struct rec *r = add(t, K_MARK); r->t0 = t0; r->t1 = now();
}
static int do_fsync(struct th *t, int fd) {
    struct stat st; if (fstat(fd, &st)) die("fstat");
    uint64_t t0 = now(); int e = fsync(fd) ? errno : 0; uint64_t t1 = now();
    struct rec *r = add(t, K_FSYNC); r->t0 = t0; r->t1 = t1; r->ino = st.st_ino; r->err = e; r->isdir = S_ISDIR(st.st_mode);
    if (!ok(e)) die("fsync");
    mark(t); return e;
}
static void fill(char *buf, uint64_t ino, uint32_t block, uint32_t ver) {
    struct { uint32_t m, i, b, v; uint64_t x, y; } h = { 0x46435442, ino, block, ver, 0, 0 };
    h.x = (ino * 0x9E3779B97F4A7C15ull) ^ (block * 0xC2B2AE3D27D4EB4Full) ^ (ver * 0x165667B19E3779F9ull); h.y = h.x * 0xD6E8FEB86659FD93ull; h.y ^= h.y >> 29;
    for (int i = 0; i < 4096; i += 32) memcpy(buf + i, &h, 32);
}
// Writes blocks b0.. up to byte `end` with a new version; the file is then `size` bytes long.
static int do_write(struct th *t, int fd, struct file *f, uint32_t b0, uint32_t end, uint32_t size) {
    uint32_t b1 = (end + 4095) / 4096, v = ++f->ver; if (end <= b0 * 4096) return 0;
    for (uint32_t b = b0; b < b1; b++) fill(t->buf + (b - b0) * 4096, f->ino, b, v);
    uint32_t len = end - b0 * 4096; uint64_t t0 = now(); errno = 0; ssize_t n = pwrite(fd, t->buf, len, b0 * 4096ull); int e = errno; uint64_t t1 = now();
    struct rec *r = add(t, K_WRITE); r->t0 = t0; r->t1 = t1; r->ino = f->ino; r->b0 = b0; r->b1 = b1; r->ver = v; r->len = size; r->err = n == len ? 0 : 1;
    if (n != len) { if (n < 0 && !ok(e)) { errno = e; die("write"); } f->bad = 1; return -1; }
    f->size = size; return 0;
}
static void do_xattr(struct th *t, int fd, struct file *f, int i) {
    char v[3000], n[] = "user.0"; n[5] += i; for (int j = 0; j < 3000; j++) v[j] = f->ino * 7 + i + j; uint64_t t0 = now(); int e = fsetxattr(fd, n, v, sizeof v, 0) ? errno : 0;
    if (!ok(e)) die("setxattr");
    struct rec *r = add(t, K_XATTR); r->t0 = t0; r->t1 = now(); r->ino = f->ino; r->b0 = i; r->err = e;
}
static int do_create(struct th *t, int at, uint64_t d, const char *path, const char *name, int dir, struct file *f) {
    struct stat st; int fd; uint64_t t0 = now();
    if (dir) { if (mkdirat(at, path, 0755)) { if (!ok(errno)) die("mkdir"); return -1; } fd = openat(at, path, O_RDONLY | O_DIRECTORY); }
    else fd = openat(at, path, O_RDWR | O_CREAT | O_EXCL, 0644);
    uint64_t t1 = now();
    if (fd < 0) { if (dir || !ok(errno)) die("create"); return -1; }
    if (fstat(fd, &st)) die("fstat");
    struct rec *r = add(t, K_CREATE); r->t0 = t0; r->t1 = t1; r->d1 = d; r->v1 = r->ino = st.st_ino; r->isdir = dir; strcpy(r->n1, name);
    *f = (struct file){ .ino = st.st_ino, .names = 1 }; return fd;
}
static int do_rename(struct th *t, int a1, const char *p1, uint64_t d1, const char *n1, int a2, const char *p2, uint64_t d2, const char *n2, uint64_t ino) {
    uint64_t t0 = now(); int e = renameat(a1, p1, a2, p2) ? errno : 0; uint64_t t1 = now(); if (!ok(e)) die("rename"); if (e) { atomic_fetch_add(&t->ops, 1); return -1; }
    struct rec *r = add(t, K_NAME); r->t0 = t0; r->t1 = t1; r->d1 = d1; r->d2 = d2; r->v2 = ino; strcpy(r->n1, n1); strcpy(r->n2, n2); return 0;
}
static int do_unlink(struct th *t, int at, const char *p, uint64_t d, const char *n, int dir) {
    uint64_t t0 = now(); int e = unlinkat(at, p, dir ? AT_REMOVEDIR : 0) ? errno : 0; uint64_t t1 = now(); if (!ok(e)) die(dir ? "rmdir" : "unlink"); if (e) { atomic_fetch_add(&t->ops, 1); return -1; }
    struct rec *r = add(t, K_NAME); r->t0 = t0; r->t1 = t1; r->d1 = d; strcpy(r->n1, n); return 0;
}
static void do_link(struct th *t, int a1, const char *p1, int a2, const char *p2, uint64_t d2, struct file *f, int *done) {
    uint64_t t0 = now(); int e = linkat(a1, p1, a2, p2, 0) ? errno : 0; uint64_t t1 = now(); *done = !e; if (!ok(e)) die("link"); if (e) return;
    struct rec *r = add(t, K_NAME); r->t0 = t0; r->t1 = t1; r->d2 = d2; r->v2 = f->ino; strcpy(r->n2, p2); f->names++;
}
static void spin(int n) { for (volatile int i = n; i > 0; i--) ; }
static void fwait(_Atomic int *a, int while_is) { while (atomic_load(a) == while_is) syscall(SYS_futex, a, FUTEX_WAIT, while_is, NULL, NULL, 0); }
static void fset(_Atomic int *a, int v) { atomic_store(a, v); syscall(SYS_futex, a, FUTEX_WAKE, 1, NULL, NULL, 0); }
static void *partner_main(void *x) {        // fsyncs or closes an fd while its owner changes names
    struct partner *p = x; hello(&p->t); if (NICE) setpriority(PRIO_PROCESS, gettid(), NICE);      // so that it often has to wait for a CPU in the middle of an fsync
    for (;;) { fwait(&p->cmd, 0); int c = p->cmd; if (c == 3) return 0; spin(p->spin); if (c == 1) do_fsync(&p->t, p->fd); else if (c == 2) close(p->fd); else { int fd = open("/proc/sys/vm/drop_caches", O_WRONLY); for (int i = 0; i < 3; i++) if (write(fd, "3", 1) != 1) die("drop_caches"); close(fd); } atomic_fetch_add(&p->t.ops, 1); fset(&p->cmd, 0); }
}
static void hand(struct partner *p, int cmd, int fd, int spin) { p->fd = fd; p->spin = spin; fset(&p->cmd, cmd); }
static void wait_partner(struct partner *p) { int c; while ((c = atomic_load(&p->cmd)) && c != 3) fwait(&p->cmd, c); }

struct slot { struct file *f; int d; char n[20]; };
struct worker { struct th t; struct partner p; struct slot s[NS]; int perm; char tmp[20]; };
static const uint32_t SIZES[] = { 50, 700, 2000, 3000, 4096, 10000, 10000, 40000, 65536, 200000, 900000 };
static uint32_t some_size(struct th *t) { uint32_t s = SIZES[below(t, pct(t, 70) ? 7 : 11)]; return pct(t, 20) ? s + below(t, 500) : s; }
static void drop(struct slot *s) { if (s->f && --s->f->names == 0) free(s->f); s->f = NULL; }
static int new_contents(struct th *t, int fd, struct file *f) {
    uint32_t s = some_size(t), a = s > 8192 && pct(t, 30) ? 4096 * (1 + below(t, s / 4096)) : s;
    if (do_write(t, fd, f, 0, a, a)) return -1;
    if (a < s && do_write(t, fd, f, a / 4096, s, s)) return -1;
    if (pct(t, 15)) for (int i = 0; i < 2; i++) do_xattr(t, fd, f, i);
    return 0;
}
static void unlink_slot(struct worker *w, struct slot *s) { if (s->f && !do_unlink(&w->t, dfd[s->d], s->n, dino[s->d], s->n, 0)) drop(s); }
static int fresh(struct worker *w, struct slot *s) {      // a new file under the slot's name, which must be free
    struct file *f = malloc(sizeof *f); int fd = do_create(&w->t, dfd[s->d], dino[s->d], s->n, s->n, 0, f); if (fd < 0) { free(f); return -1; }
    s->f = f; if (new_contents(&w->t, fd, f)) { close(fd); unlink_slot(w, s); return -1; } return fd;
}
static void worker_op(struct worker *w) {
    struct th *t = &w->t; struct slot *s = &w->s[below(t, NS)], *b = &w->s[below(t, NS)]; int k = below(t, 100), fd;
    if (k < 42) {                                           // replace, as programs save files
        int d = pct(t, XDIR) ? below(t, SHARED) : s->d; struct file *f = malloc(sizeof *f); if ((fd = do_create(t, dfd[d], dino[d], w->tmp, w->tmp, 0, f)) < 0) { free(f); return; }
        int bad = new_contents(t, fd, f), hot = pct(t, 50); if (!bad && pct(t, PRESYNC)) f->synced = !do_fsync(t, fd);
        if (bad) { close(fd); while (do_unlink(t, dfd[d], w->tmp, dino[d], w->tmp, 0) && !stop) ; free(f); return; }
        if (hot) hand(&w->p, 1, fd, below(t, pct(t, 50) ? 60000 : 300000));
        int r; while ((r = do_rename(t, dfd[d], w->tmp, dino[d], w->tmp, dfd[s->d], s->n, dino[s->d], s->n, f->ino)) && !stop) ;
        if (!r) { drop(s); s->f = f; }
        if (hot) wait_partner(&w->p); else if (pct(t, 40)) do_fsync(t, fd);
        if (pct(t, DIRSYNC)) do_fsync(t, dfd[s->d]);
        close(fd);
    } else if (k < 57) {                                    // unlink and create anew; now and then, the partner closes the old file, and evicts it
        if (s->f && pct(t, 60) && (fd = openat(dfd[s->d], s->n, O_RDONLY)) >= 0) { unlink_slot(w, s); hand(&w->p, 2, fd, below(t, 60000)); } else unlink_slot(w, s);
        if (!s->f && (fd = fresh(w, s)) >= 0) { if (pct(t, 70)) s->f->synced = !do_fsync(t, fd); close(fd); }
        wait_partner(&w->p);
    } else if (k < 70) {                                    // move, and take over the old name
        if (s == b || !s->f || s->f == b->f) return;
        if (PRESYNC == 100 && !s->f->synced && (fd = openat(dfd[s->d], s->n, O_RDONLY)) >= 0) { s->f->synced = !do_fsync(t, fd); close(fd); }
        if (do_rename(t, dfd[s->d], s->n, dino[s->d], s->n, dfd[b->d], b->n, dino[b->d], b->n, s->f->ino)) return;
        drop(b); b->f = s->f; s->f = NULL;
        if (DROPC_MS && pct(t, 40)) { hand(&w->p, 4, 0, 0); if (pct(t, 70)) usleep(below(t, 3000)); }       // the moved file leaves memory while the new one with its old name is fsynced
        if (pct(t, 70) && (fd = fresh(w, s)) >= 0) { if (pct(t, 70)) do_fsync(t, fd); close(fd); }
        wait_partner(&w->p);
    } else if (k < 84) {                                    // overwrite or append
        if (!s->f || s->f->bad || (fd = openat(dfd[s->d], s->n, O_RDWR)) < 0) return;
        struct file *f = s->f; uint32_t nb = (f->size + 4095) / 4096; int r;
        if (pct(t, 50) && f->size < 900000) { uint32_t e = f->size + 1 + below(t, 30000); r = do_write(t, fd, f, f->size / 4096, e, e); }
        else { uint32_t b0 = nb ? below(t, nb) : 0, e = (b0 + 1 + below(t, 8)) * 4096; if (e > f->size) e = f->size; r = do_write(t, fd, f, b0, e, f->size); }
        if (!r && pct(t, 60)) do_fsync(t, fd);
        close(fd); if (r) unlink_slot(w, s);
    } else if (k < 88) unlink_slot(w, s);
    else if (k < 91) { if (DIRSYNC) do_fsync(t, dfd[s->d]); }
    else if (k < 93 && w->perm < NP) {                      // never touched again
        char n[20]; sprintf(n, "w%dp%d", t->id, w->perm); int d = below(t, SHARED); struct file f; if ((fd = do_create(t, dfd[d], dino[d], n, n, 0, &f)) < 0) return;
        if (new_contents(t, fd, &f)) { do_unlink(t, dfd[d], n, dino[d], n, 0); w->perm = NP; } else { w->perm++; if (pct(t, 50)) do_fsync(t, fd); } close(fd);
    } else if (LINKS) {
        if (s == b || !s->f || s->f->bad || s->f == b->f) return;
        unlink_slot(w, b); if (b->f) return;
        int done; do_link(t, dfd[s->d], s->n, dfd[b->d], b->n, dino[b->d], s->f, &done); if (done) b->f = s->f;
    }
}
static void *worker_main(void *x) {
    struct worker *w = x; pthread_t p; hello(&w->t); if (pthread_create(&p, 0, partner_main, &w->p)) die("thread");
    while (!stop) { worker_op(w); if (PAUSE) usleep(below(&w->t, PAUSE)); }
    wait_partner(&w->p); fset(&w->p.cmd, 3); pthread_join(p, 0); return 0;
}
struct dirw { struct th t; struct partner p; int d; };
static void *dir_main(void *x) {                            // a new directory moves out of its parent during an fsync below it, and the parent goes
    struct dirw *w = x; struct th *t = &w->t; pthread_t p; hello(t); if (pthread_create(&p, 0, partner_main, &w->p)) die("thread");
    int S = dfd[w->d]; uint64_t SI = dino[w->d]; char A[20], C[20], Q[20], a[60], c[60]; sprintf(A, "x%da", t->id); sprintf(C, "x%dc", t->id); sprintf(Q, "x%dq", t->id);
#define MUST(e) do { int k_ = 0; while (e) { if (stop && k_++ > 2000) goto out; usleep(500); } } while (0)
    while (!stop) {
        struct file up[5], fb, f[3], g; int deep = pct(t, 50) ? 4 : below(t, 4), n = 1 + below(t, 3), fd[3], h, gfd = -1, slow = pct(t, 80); char mid[10]; uint64_t pd;
#define SLOW(x) do { if (slow) for (int j = 0; j < 8; j++) do_xattr(t, h, x, j); close(h); } while (0)     // so that it takes longer to log it
        sprintf(mid, "%.*s", 2 * deep, "m/m/m/m/"); MUST((h = do_create(t, S, SI, A, A, 1, &up[0])) < 0); SLOW(&up[0]);
        for (int l = 1; l <= deep; l++) { sprintf(a, "%s/%.*s", A, 2 * l - 1, "m/m/m/m"); MUST((h = do_create(t, S, up[l - 1].ino, a, "m", 1, &up[l])) < 0); SLOW(&up[l]); }
        pd = up[deep].ino;
        sprintf(a, "%s/%sb", A, mid); MUST((h = do_create(t, S, pd, a, "b", 1, &fb)) < 0); SLOW(&fb);
        for (int i = 0; i < n; i++) {
            char nm[8]; sprintf(nm, "f%d", i); sprintf(a, "%s/%sb/f%d", A, mid, i); MUST((fd[i] = do_create(t, S, fb.ino, a, nm, 0, &f[i])) < 0);
            uint32_t s = pct(t, i ? 50 : 85) ? 1 + below(t, i ? 3000 : 1500) : 4096 * (1 + below(t, 10)); do_write(t, fd[i], &f[i], 0, s, s);     // f0 is mostly inline: then the fsync gets to the directories without waiting for data
        }
        if (pct(t, 15)) { struct file fc; if ((h = do_create(t, S, SI, C, C, 1, &fc)) >= 0) close(h); }     // the move replaces an empty directory
        sprintf(a, "%s/%sb", A, mid);
        if (RACE) hand(&w->p, 1, fd[0], below(t, 60000)); else do_fsync(t, fd[0]);
        spin(below(t, "\1\5\24"[below(t, 3)] * 20000));
        MUST(do_rename(t, S, a, pd, "b", S, C, SI, C, fb.ino));
        for (int l = deep; l > 0; l--) { sprintf(a, "%s/%.*s", A, 2 * l - 1, "m/m/m/m"); MUST(do_unlink(t, S, a, up[l - 1].ino, "m", 1)); }
        MUST(do_unlink(t, S, A, SI, A, 1));
        int kind = pct(t, 40) ? 1 + below(t, 2) : 0;        // something else takes the name of the directory that is being evicted
        if (kind) { gfd = do_create(t, S, SI, A, A, kind == 2, &g); if (gfd < 0) kind = 0; }
        if (kind == 1) do_write(t, gfd, &g, 0, 5000, 5000);
        if (kind && pct(t, 70)) do_fsync(t, gfd);
        if (gfd >= 0) close(gfd);
        wait_partner(&w->p);
        if (n > 1 && pct(t, 40)) do_fsync(t, fd[1]);
        for (int i = 0; i < n; i++) close(fd[i]);
        int from = 0;
        if (pct(t, 30)) {                                   // a file leaves the moved directory, over an older one
            sprintf(c, "%s/f0", C); if (!do_rename(t, S, c, fb.ino, "f0", S, Q, SI, Q, f[0].ino)) from = 1;
            if (from && pct(t, 50) && (h = openat(S, Q, O_RDONLY)) >= 0) { do_fsync(t, h); close(h); }
        }
        if (pct(t, 20)) usleep(below(t, 5000));
        for (int i = from; i < n; i++) { char nm[8]; sprintf(nm, "f%d", i); sprintf(c, "%s/f%d", C, i); MUST(do_unlink(t, S, c, fb.ino, nm, 0)); }
        MUST(do_unlink(t, S, C, SI, C, 1));
        if (kind) MUST(do_unlink(t, S, A, SI, A, kind == 2));
        if (PAUSE) usleep(below(t, PAUSE));
    }
out:
    wait_partner(&w->p); fset(&w->p.cmd, 3); pthread_join(p, 0); return 0;
}
static void *early_main(void *x) {                          // two fsyncs of the same file at the same time
    struct dirw *w = x; struct th *t = &w->t; pthread_t p; hello(t); if (pthread_create(&p, 0, partner_main, &w->p)) die("thread");
    char n[20]; sprintf(n, "e%d", t->id); struct file f; int fd = do_create(t, dfd[0], dino[0], n, n, 0, &f); if (fd < 0) errx(3, "early"); do_write(t, fd, &f, 0, 8192, 8192); do_fsync(t, fd);
    while (!stop && !f.bad) { do_write(t, fd, &f, 0, 4096, 8192); hand(&w->p, 1, fd, below(t, 100000)); spin(below(t, 100000)); do_fsync(t, fd); wait_partner(&w->p); if (pct(t, 50)) usleep(below(t, 50000)); }
    fset(&w->p.cmd, 3); pthread_join(p, 0); return 0;
}
static struct worker *ws; static struct dirw *ds;
static void *syncer_main(void *x) {                         // fsyncs what it finds, keeps some files open, also after they are deleted
    struct th *t = x; hello(t); int ring[8]; memset(ring, -1, sizeof ring);
    while (!stop) {
        int *r = &ring[below(t, 8)], fd; if (*r >= 0 && pct(t, 30)) do_fsync(t, *r);
        if (pct(t, 75) || !DIRS) { struct slot *s = &ws[below(t, WORKERS)].s[below(t, NS)]; fd = openat(dfd[s->d], s->n, O_RDONLY); }
        else { struct dirw *d = &ds[below(t, DIRS)]; char p[60]; sprintf(p, "x%dc/f%d", d->t.id, below(t, 2)); fd = openat(dfd[d->d], p, O_RDONLY); }
        atomic_fetch_add(&t->ops, 1);
        if (fd < 0) { if (errno != ENOENT && errno != ENOTDIR && errno != ENOSPC) die("open"); }
        else { do_fsync(t, fd); if (pct(t, 40)) { if (*r >= 0) close(*r); *r = fd; } else close(fd); }
        usleep(below(t, 1500) + PAUSE);
    }
    for (int i = 0; i < 8; i++) if (ring[i] >= 0) close(ring[i]);
    return 0;
}
static void *big_main(void *x) {                            // small random writes, which reserve a lot of metadata space
    struct th *t = x; hello(t); int k = t->id % 3;
    while (!stop) { uint32_t b = below(t, bigblocks); fill(t->buf, bigino[k], b, rnd(t)); if (pwrite(bigfd[k], t->buf, 4096, b * 4096ull) < 0 && errno != ENOSPC) die("pwrite"); atomic_fetch_add(&t->ops, 1); }
    return 0;
}
static void do_sync(struct th *t) { uint64_t t0 = now(); int e = syncfs(root) ? errno : 0; struct rec *r = add(t, K_SYNC); r->t0 = t0; r->t1 = now(); r->err = e; if (!ok(e)) die("syncfs"); mark(t); }
static void *commit_main(void *x) { struct th *t = x; hello(t); while (!stop) { usleep(1000 * (COMMIT_MS / 2 + below(t, COMMIT_MS + 1))); do_sync(t); } return 0; }
static void *dropc_main(void *x) { struct th *t = x; hello(t); int fd = open("/proc/sys/vm/drop_caches", O_WRONLY); while (!stop) { usleep(1000 * (DROPC_MS / 2 + below(t, DROPC_MS + 1))); if (write(fd, pct(t, 50) ? "2" : "3", 1) != 1) die("drop_caches"); } return 0; }
static void *hog_main(void *x) { while (!stop) spin(100000); return x; }
static void *tick_main(void *x) { struct th *t = x; hello(t); while (!stop) { mark(t); usleep(1000); } return 0; }

static uint64_t total(void) { uint64_t s = 0; for (int i = 0; i < nall; i++) if (all[i]) s += all[i]->ops; return s; }
static struct th *nt(uint64_t seed) { struct th *t = calloc(1, sizeof *t); init(t, seed); return t; }
int main(int argc, char **argv) {
    M = argv[1]; DM = argv[2]; int secs = atoi(argv[3]); uint64_t seed = strtoull(argv[4], 0, 0);
    struct { const char *n; int *v; } o[] = { { "workers", &WORKERS }, { "dirs", &DIRS }, { "syncers", &SYNCERS }, { "writers", &WRITERS }, { "links", &LINKS }, { "race", &RACE }, { "xdir", &XDIR }, { "commit_ms", &COMMIT_MS }, { "dropc_ms", &DROPC_MS }, { "bigmb", &BIGMB }, { "margin", &MARGIN }, { "statics", &STATICS }, { "shared", &SHARED }, { "pause", &PAUSE }, { "presync", &PRESYNC }, { "dirsync", &DIRSYNC }, { "early", &EARLY }, { "hogs", &HOGS }, { "nice", &NICE } };
    for (int i = 6; i < argc; i++) { char *e = strchr(argv[i], '='); int f = 0; for (size_t j = 0; e && j < sizeof o / sizeof *o; j++) if (!strncmp(argv[i], o[j].n, e - argv[i]) && strlen(o[j].n) == (size_t)(e - argv[i])) { *o[j].v = atoi(e + 1); f = 1; } if (!f) errx(3, "option %s", argv[i]); }
    if (SHARED < 1 || SHARED > 16 || WORKERS < 1) errx(3, "shared must be 1 to 16, workers at least 1");
    if ((root = open(M, O_RDONLY | O_DIRECTORY)) < 0 || (ctl = open("/dev/mapper/control", O_RDWR)) < 0) err(3, "open");
    struct th *t = nt(seed); hello(t); struct stat st; fstat(root, &st); uint64_t ri = st.st_ino;
    for (int i = 0; i < SHARED; i++) { char n[20]; sprintf(n, "d%d", i); struct file f; if ((dfd[i] = do_create(t, root, ri, n, n, 1, &f)) < 0) errx(3, "mkdir"); dino[i] = f.ino; }
    for (int d = 0; d < SHARED; d++) for (int i = 0; i < STATICS; i++) { char n[20]; sprintf(n, "static%d", i); struct file f; int fd = do_create(t, dfd[d], dino[d], n, n, 0, &f); if (fd < 0 || new_contents(t, fd, &f)) errx(3, "static"); close(fd); }
    ws = calloc(WORKERS, sizeof *ws); ds = calloc(DIRS + 1, sizeof *ds);
    for (int i = 0; i < WORKERS; i++) {
        init(&ws[i].t, seed); init(&ws[i].p.t, seed); sprintf(ws[i].tmp, "w%dt", ws[i].t.id);
        for (int s = 0; s < NS; s++) { struct slot *q = &ws[i].s[s]; q->d = (s + i) % SHARED; sprintf(q->n, "w%ds%d", ws[i].t.id, s); if (s < NS - 2) { int fd = fresh(&ws[i], q); if (fd < 0) errx(3, "slot"); close(fd); } }
    }
    for (int i = 0; i < DIRS; i++) { init(&ds[i].t, seed); init(&ds[i].p.t, seed); ds[i].d = i % SHARED; }
    if (WRITERS) {
        bigblocks = BIGMB * 256;
        for (int k = 0; k < 3; k++) {
            char n[20]; sprintf(n, "big%d", k); struct file f; if ((bigfd[k] = do_create(t, root, ri, n, n, 0, &f)) < 0) errx(3, "big"); bigino[k] = f.ino;
            for (int b = 0; b < bigblocks; b += 256) { for (int i = 0; i < 256; i++) fill(t->buf + i * 4096, f.ino, b + i, 1); if (pwrite(bigfd[k], t->buf, 1 << 20, b * 4096ull) != 1 << 20) err(3, "big"); }
        }
        syncfs(root); struct file f; int fd = do_create(t, root, ri, "filler", "filler", 0, &f); struct statvfs v; fstatvfs(root, &v);
        for (long long want = (long long)v.f_bavail * v.f_bsize - ((long long)MARGIN << 20); want > 0; want -= 16 << 20) if (!posix_fallocate(fd, 0, want)) { printf("filler %lld MiB\n", want >> 20); break; }
        close(fd);
    }
    do_sync(t); mark(t); uint64_t start = now();
    pthread_t h[MAXT]; int n = 0;
#define GO(f, a) do { if (pthread_create(&h[n++], 0, f, a)) die("thread"); } while (0)
    for (int i = 0; i < WORKERS; i++) GO(worker_main, &ws[i]);
    for (int i = 0; i < DIRS; i++) GO(dir_main, &ds[i]);
    for (int i = 0; i < SYNCERS; i++) GO(syncer_main, nt(seed));
    for (int i = 0; i < WRITERS; i++) GO(big_main, nt(seed));
    for (int i = 0; i < EARLY; i++) { struct dirw *e = calloc(1, sizeof *e); init(&e->t, seed); init(&e->p.t, seed); GO(early_main, e); }
    if (COMMIT_MS) GO(commit_main, nt(seed));
    if (DROPC_MS) GO(dropc_main, nt(seed));
    for (int i = 0; i < HOGS; i++) GO(hog_main, NULL);
    GO(tick_main, nt(seed));
    uint64_t last = 0; int idle = 0, done = 0;
    for (uint64_t end = start + secs * 1000000000ull; !done;) {
        struct timespec ts; clock_gettime(CLOCK_REALTIME, &ts); ts.tv_sec += 1;
        if (now() >= end) stop = 1;
        if (stop) { for (; n > 0; n--) if (pthread_timedjoin_np(h[n - 1], 0, &ts)) break; done = n == 0; } else usleep(500000);
        uint64_t x = total(); x -= all[nall - 1]->ops; idle = x == last ? idle + 1 : 0; last = x;
        if (idle > 45) { printf("HUNG after %llu operations\n", (unsigned long long)x); fflush(stdout); system("echo w > /proc/sysrq-trigger"); break; }
    }
    FILE *j = fopen(argv[5], "w"); if (!j) err(3, "journal"); fwrite(&start, 8, 1, j);
    for (int i = 0; i < nall; i++) if (all[i] && all[i]->n) fwrite(all[i]->r, sizeof(struct rec), all[i]->n, j);
    if (fclose(j)) err(3, "journal");
    if (!done) { fflush(stdout); _exit(9); } return 0;
}
