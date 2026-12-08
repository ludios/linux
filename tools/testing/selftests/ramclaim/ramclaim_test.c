// SPDX-License-Identifier: GPL-2.0
/*
 * Tests /dev/ramclaim (Documentation/misc-devices/ramclaim.rst). Run it as
 * root, on a machine with memory to spare, in a directory of a filesystem
 * that keeps its files on a disk and caches them in the page cache: the
 * tests of the page cache are skipped on tmpfs and ramfs.
 */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <linux/capability.h>
#include <linux/magic.h>
#include <linux/ramclaim.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <sys/prctl.h>
#include <sys/syscall.h>
#include <sys/vfs.h>
#include <sys/wait.h>

#include "../kselftest_harness.h"

#define DEVICE "/dev/ramclaim"
#define UNPOISON "/sys/kernel/debug/hwpoison/unpoison-pfn"

static long page_size;
/* Pages per pageblock. */
static uint64_t pageblock;

/*
 * The frame number of the page at @address; 0 if the page isn't present, or
 * its frame can't be told (as for a mapping of the device).
 */
static uint64_t frame_of(void *address)
{
	uint64_t entry = 0;
	int pagemap = open("/proc/self/pagemap", O_RDONLY);
	ssize_t got = pread(pagemap, &entry, sizeof(entry),
			    (uintptr_t)address / page_size * sizeof(entry));

	close(pagemap);
	if (got != sizeof(entry) || !(entry >> 63))
		return 0;
	return entry & ((1ULL << 55) - 1);
}

static uint64_t pageblock_of(uint64_t frame)
{
	return frame - frame % pageblock;
}

/* Claim @pages pages from @frame on. Returns 0, or the errno. */
static int claim_pages(int device, uint64_t frame, uint64_t pages)
{
	struct ramclaim_range range = { .pfn = frame, .nr_pages = pages };

	return ioctl(device, RAMCLAIM_IOC_CLAIM, &range) ? errno : 0;
}

/* Claim the pageblock that starts at @frame. Returns 0, or the errno. */
static int claim(int device, uint64_t frame)
{
	return claim_pages(device, frame, pageblock);
}

/*
 * Claim @pages pages from @frame on, which were free a moment ago: something
 * else may have taken one of them meanwhile, and be moved away in a later
 * try. Returns 0, or the errno of the last of 10 tries.
 */
static int claim_again(int device, uint64_t frame, uint64_t pages)
{
	int result = EBUSY;

	for (int tries = 0; tries < 10 && result; tries++)
		result = claim_pages(device, frame, pages);
	return result;
}

/* How many __u64 a bitmap with a bit for each page of a pageblock has. */
static size_t bitmap_words(void)
{
	return (pageblock + 63) / 64;
}

/*
 * Ask which pages of the pageblock that starts at @frame a claim can't have
 * now: bit i of @unmovable, which has bitmap_words() elements, is for the
 * page @frame + i. Returns 0, or the errno.
 */
static int unmovable_pages(int device, uint64_t frame, uint64_t *unmovable)
{
	struct ramclaim_unmovable arg = {
		.pfn = frame,
		.bitmap = (uintptr_t)unmovable,
		.bitmap_bytes = bitmap_words() * sizeof(*unmovable),
	};

	return ioctl(device, RAMCLAIM_IOC_UNMOVABLE, &arg) ? errno : 0;
}

static int bit(const uint64_t *bitmap, uint64_t i)
{
	return bitmap[i / 64] >> (i % 64) & 1;
}

/* How many of the first @bits bits of @bitmap are set. */
static uint64_t bits_set(const uint64_t *bitmap, uint64_t bits)
{
	uint64_t set = 0;

	for (uint64_t i = 0; i < bits; i++)
		set += bit(bitmap, i);
	return set;
}

/*
 * Whether @frame is in the span of a ZONE_MOVABLE, as /proc/zoneinfo tells
 * it. (Zones' spans can overlap, so the frame can still be of another zone.)
 */
static int in_movable_zone(uint64_t frame)
{
	FILE *zoneinfo = fopen("/proc/zoneinfo", "r");
	unsigned long long spanned = 0, start;
	char line[256], zone[32] = "";
	int found = 0;

	while (zoneinfo && fgets(line, sizeof(line), zoneinfo)) {
		if (sscanf(line, "Node %*d, zone %31s", zone) == 1 ||
		    sscanf(line, " spanned %llu", &spanned) == 1)
			continue;
		if (sscanf(line, " start_pfn: %llu", &start) == 1 &&
		    !strcmp(zone, "Movable") && frame >= start &&
		    frame < start + spanned)
			found = 1;
	}
	if (zoneinfo)
		fclose(zoneinfo);
	return found;
}

/* Map the pageblock that starts at @frame; MAP_FAILED if that fails. */
static unsigned char *map_pageblock(int device, uint64_t frame, int flags)
{
	return mmap(NULL, pageblock * page_size, PROT_READ | PROT_WRITE, flags,
		    device, frame * page_size);
}

/* What a test writes to the 64-bit word @i of a page that it tagged with @tag. */
static uint64_t pattern(uint64_t tag, size_t i)
{
	uint64_t x = tag * 0x9e3779b97f4a7c15ULL + i;

	x ^= x >> 31;
	x *= 0xbf58476d1ce4e5b9ULL;
	return x ^ x >> 29;
}

static void fill(unsigned char *page, uint64_t tag)
{
	uint64_t *words = (uint64_t *)page;

	for (size_t i = 0; i < page_size / sizeof(*words); i++)
		words[i] = pattern(tag, i);
}

static int filled(const unsigned char *page, uint64_t tag)
{
	const uint64_t *words = (const uint64_t *)page;

	for (size_t i = 0; i < page_size / sizeof(*words); i++)
		if (words[i] != pattern(tag, i))
			return 0;
	return 1;
}

static int all_zero(const unsigned char *bytes, size_t length)
{
	for (size_t i = 0; i < length; i++)
		if (bytes[i])
			return 0;
	return 1;
}

/*
 * Fill anonymous pages with pattern(@tag), and claim a pageblock that has the
 * frame of one of them, which moves that page: the first such pageblock that
 * can be claimed. (Just after boot, a new page's pageblock often has pages
 * that the kernel reserved at boot, so several are tried.) Returns that page
 * and sets *@frame to the first frame of the claimed pageblock; NULL if none
 * could be claimed.
 */
static unsigned char *claim_under_own_page(int device, uint64_t tag,
					   uint64_t *frame)
{
	enum { PAGES = 4096 };
	unsigned char *pages = mmap(NULL, PAGES * page_size,
				    PROT_READ | PROT_WRITE,
				    MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
	uint64_t tried = 0;

	if (pages == MAP_FAILED)
		return NULL;
	madvise(pages, PAGES * page_size, MADV_NOHUGEPAGE);
	for (int i = 0; i < PAGES; i++)
		fill(pages + i * page_size, tag);
	for (int i = 0; i < PAGES; i++) {
		*frame = pageblock_of(frame_of(pages + i * page_size));
		if (!*frame || *frame == tried)
			continue;
		tried = *frame;
		if (!claim(device, *frame))
			return pages + i * page_size;
	}
	return NULL;
}

FIXTURE(ramclaim)
{
	int device;
};

FIXTURE_SETUP(ramclaim)
{
	page_size = sysconf(_SC_PAGESIZE);
	self->device = open(DEVICE, O_RDWR | O_CLOEXEC);
	if (self->device < 0 && (errno == ENOENT || errno == ENODEV || errno == ENXIO))
		SKIP(return, DEVICE " is missing: is CONFIG_RAMCLAIM on?");
	if (self->device < 0 && (errno == EACCES || errno == EPERM))
		SKIP(return, DEVICE " needs root with CAP_SYS_ADMIN");
	ASSERT_LE(0, self->device);
	ASSERT_EQ(0, ioctl(self->device, RAMCLAIM_IOC_PAGEBLOCK_PAGES, &pageblock));
	ASSERT_LT(0ULL, pageblock);
	ASSERT_EQ(0ULL, pageblock & (pageblock - 1));
}

FIXTURE_TEARDOWN(ramclaim)
{
	close(self->device);
}

/* Free what the fixture's file has claimed, and open the device again. */
#define REOPEN(self) do {					\
	ASSERT_EQ(0, close((self)->device));			\
	(self)->device = open(DEVICE, O_RDWR | O_CLOEXEC);	\
	ASSERT_LE(0, (self)->device);				\
} while (0)

/* A task that opens the device without the capability is refused. */
TEST(open_needs_cap_sys_admin)
{
	struct __user_cap_header_struct header = {
		.version = _LINUX_CAPABILITY_VERSION_3,
	};
	struct __user_cap_data_struct data[2] = {};
	pid_t child;
	int status;

	if (access(DEVICE, F_OK))
		SKIP(return, DEVICE " is missing: is CONFIG_RAMCLAIM on?");
	if (geteuid())
		SKIP(return, "needs root");
	child = fork();
	ASSERT_LE(0, child);
	if (!child) {
		if (syscall(SYS_capget, &header, data))
			_exit(2);
		data[0].effective &= ~(1U << CAP_SYS_ADMIN);
		if (syscall(SYS_capset, &header, data))
			_exit(2);
		_exit(open(DEVICE, O_RDWR) < 0 && errno == EPERM ? 0 : 1);
	}
	ASSERT_EQ(child, waitpid(child, &status, 0));
	ASSERT_TRUE(WIFEXITED(status));
	ASSERT_EQ(0, WEXITSTATUS(status));
}

TEST_F(ramclaim, bad_frame_numbers_are_refused)
{
	uint64_t frame;

	/* Not inside one pageblock. */
	EXPECT_EQ(EINVAL, claim(self->device, pageblock + 1));
	EXPECT_EQ(EINVAL, claim_pages(self->device, pageblock, pageblock + 1));
	EXPECT_EQ(EINVAL, claim_pages(self->device, pageblock, 0));
	EXPECT_EQ(EINVAL, claim_pages(self->device, pageblock, -1ULL));
	/* The pageblock would end beyond the last frame number. */
	EXPECT_EQ(EINVAL, claim(self->device, -pageblock));
	EXPECT_EQ(EINVAL, claim_pages(self->device, -1ULL, 1));
	/* Far beyond any RAM. */
	EXPECT_EQ(ENXIO, claim(self->device, pageblock << 30));
	/* On x86, the first pageblock has frame 0, which the kernel doesn't use. */
	EXPECT_NE(0, claim(self->device, 0));
	EXPECT_EQ(-1, ioctl(self->device, RAMCLAIM_IOC_CLAIM, NULL));
	EXPECT_EQ(EFAULT, errno);
	EXPECT_EQ(-1, ioctl(self->device, _IOW(RAMCLAIM_IOC_MAGIC, 15, frame),
			    &frame));
	EXPECT_EQ(ENOTTY, errno);
}

TEST_F(ramclaim, a_claim_moves_a_page_and_gives_zeroed_frames)
{
	uint64_t frame;
	unsigned char *page = claim_under_own_page(self->device, 1, &frame);
	unsigned char *block;

	ASSERT_NE(NULL, page);
	/* The page kept its contents, and left the pageblock. */
	EXPECT_TRUE(filled(page, 1));
	EXPECT_NE(frame, pageblock_of(frame_of(page)));

	block = map_pageblock(self->device, frame, MAP_SHARED);
	ASSERT_NE(MAP_FAILED, block);
	EXPECT_TRUE(all_zero(block, pageblock * page_size));
	for (uint64_t i = 0; i < pageblock; i++)
		fill(block + i * page_size, frame + i);
	for (uint64_t i = 0; i < pageblock; i++)
		ASSERT_TRUE(filled(block + i * page_size, frame + i));
	/*
	 * A mapping of one frame shows what the mapping of the pageblock has
	 * there. (pagemap doesn't tell the frames of these mappings.)
	 */
	for (uint64_t i = 0; i < pageblock; i += 61) {
		unsigned char *one = mmap(NULL, page_size, PROT_READ,
					  MAP_SHARED, self->device,
					  (frame + i) * page_size);

		ASSERT_NE(MAP_FAILED, one);
		ASSERT_TRUE(filled(one, frame + i));
		ASSERT_EQ(0, munmap(one, page_size));
	}
	EXPECT_TRUE(filled(page, 1));
	ASSERT_EQ(0, munmap(block, pageblock * page_size));

	/* Once freed, the pageblock can be claimed again, and is zeroed again. */
	REOPEN(self);
	ASSERT_EQ(0, claim_again(self->device, frame, pageblock));
	block = map_pageblock(self->device, frame, MAP_SHARED);
	ASSERT_NE(MAP_FAILED, block);
	EXPECT_TRUE(all_zero(block, pageblock * page_size));
}

TEST_F(ramclaim, pages_have_one_owner)
{
	uint64_t frame;
	int other = open(DEVICE, O_RDWR | O_CLOEXEC);

	ASSERT_LE(0, other);
	ASSERT_NE(NULL, claim_under_own_page(self->device, 2, &frame));
	EXPECT_EQ(EBUSY, claim(self->device, frame));
	EXPECT_EQ(EBUSY, claim(other, frame));
	EXPECT_EQ(MAP_FAILED, map_pageblock(other, frame, MAP_SHARED));
	EXPECT_EQ(ENXIO, errno);
	EXPECT_EQ(-1, ioctl(other, RAMCLAIM_IOC_RETIRE, &frame));
	EXPECT_EQ(ENXIO, errno);
	EXPECT_NE(MAP_FAILED, map_pageblock(self->device, frame, MAP_SHARED));
	close(other);
}

/* A claim can be of a part of a pageblock. */
TEST_F(ramclaim, a_part_of_a_pageblock_can_be_claimed)
{
	uint64_t frame, half;
	unsigned char *page, *mapped;

	/* A pageblock that can be claimed as a whole, given back for the test. */
	page = claim_under_own_page(self->device, 13, &frame);
	ASSERT_NE(NULL, page);
	REOPEN(self);
	half = pageblock / 2;

	ASSERT_EQ(0, claim_again(self->device, frame + 3, half - 3));
	/* What isn't claimed can't be mapped. */
	EXPECT_EQ(MAP_FAILED, mmap(NULL, half * page_size, PROT_READ, MAP_SHARED,
				   self->device, frame * page_size));
	EXPECT_EQ(ENXIO, errno);
	EXPECT_EQ(MAP_FAILED, mmap(NULL, (half - 2) * page_size, PROT_READ,
				   MAP_SHARED, self->device,
				   (frame + 3) * page_size));
	EXPECT_EQ(ENXIO, errno);
	mapped = mmap(NULL, (half - 3) * page_size, PROT_READ | PROT_WRITE,
		      MAP_SHARED, self->device, (frame + 3) * page_size);
	ASSERT_NE(MAP_FAILED, mapped);
	EXPECT_TRUE(all_zero(mapped, (half - 3) * page_size));
	memset(mapped, 0xee, (half - 3) * page_size);
	/* A page of the run can't be claimed again, alone or with others. */
	EXPECT_EQ(EBUSY, claim_pages(self->device, frame + half - 1, 1));
	EXPECT_EQ(EBUSY, claim_pages(self->device, frame, 4));
	EXPECT_EQ(EBUSY, claim(self->device, frame));
	/*
	 * The claimed pages, which can't be moved, don't keep the rest of
	 * their pageblock from being claimed. One mapping can then cover the
	 * whole pageblock.
	 */
	ASSERT_EQ(0, claim_again(self->device, frame, 3));
	ASSERT_EQ(0, claim_again(self->device, frame + half, half));
	mapped = map_pageblock(self->device, frame, MAP_SHARED);
	ASSERT_NE(MAP_FAILED, mapped);
	EXPECT_TRUE(all_zero(mapped, 3 * page_size));
	EXPECT_EQ(0xee, mapped[3 * page_size]);
	EXPECT_EQ(0xee, mapped[half * page_size - 1]);
	EXPECT_TRUE(all_zero(mapped + half * page_size, half * page_size));
	EXPECT_TRUE(filled(page, 13));
}

/*
 * A page that another file has claimed, which the kernel can't move, fails
 * only the claims of the runs that have it, and RAMCLAIM_IOC_UNMOVABLE finds
 * it, except in ZONE_MOVABLE, where the kernel takes every page that is in
 * use for movable until it has tried to move it.
 */
TEST_F(ramclaim, a_claim_goes_around_a_page_that_cant_be_moved)
{
	uint64_t *unmovable = calloc(bitmap_words(), sizeof(*unmovable));
	int other = open(DEVICE, O_RDWR | O_CLOEXEC);
	int reader = open(DEVICE, O_RDONLY | O_CLOEXEC);
	uint64_t frame, at, after;
	unsigned char *page, *theirs, *low, *high;
	int found;

	ASSERT_NE(NULL, unmovable);
	ASSERT_LE(0, other);
	ASSERT_LE(0, reader);
	/* A pageblock that can be claimed as a whole, given back for the test. */
	page = claim_under_own_page(self->device, 17, &frame);
	ASSERT_NE(NULL, page);
	REOPEN(self);
	at = pageblock / 2 + 5;
	after = pageblock - at - 1;

	/* A page that another file has claimed is one that can't be moved. */
	ASSERT_EQ(0, claim_again(other, frame + at, 1));
	theirs = mmap(NULL, page_size, PROT_READ | PROT_WRITE, MAP_SHARED,
		      other, (frame + at) * page_size);
	ASSERT_NE(MAP_FAILED, theirs);
	fill(theirs, 18);

	EXPECT_EQ(EBUSY, claim(self->device, frame));
	/* The answer tells where the kernel's pages are: not for a reader. */
	EXPECT_EQ(EBADF, unmovable_pages(reader, frame, unmovable));
	ASSERT_EQ(0, unmovable_pages(self->device, frame, unmovable));
	found = bit(unmovable, at);
	if (!found)
		EXPECT_TRUE(in_movable_zone(frame));
	EXPECT_LT(bits_set(unmovable, pageblock), pageblock);
	EXPECT_EQ(EBUSY, claim_pages(self->device, frame + at - 1, 3));
	EXPECT_EQ(EBUSY, claim_pages(self->device, frame + at, 1));

	ASSERT_EQ(0, claim_again(self->device, frame, at));
	ASSERT_EQ(0, claim_again(self->device, frame + at + 1, after));
	low = mmap(NULL, at * page_size, PROT_READ | PROT_WRITE, MAP_SHARED,
		   self->device, frame * page_size);
	ASSERT_NE(MAP_FAILED, low);
	high = mmap(NULL, after * page_size, PROT_READ | PROT_WRITE, MAP_SHARED,
		    self->device, (frame + at + 1) * page_size);
	ASSERT_NE(MAP_FAILED, high);
	EXPECT_TRUE(all_zero(low, at * page_size));
	EXPECT_TRUE(all_zero(high, after * page_size));
	memset(low, 0xdd, at * page_size);
	memset(high, 0xdd, after * page_size);
	/* The other file's page isn't this file's to map. */
	EXPECT_EQ(MAP_FAILED, map_pageblock(self->device, frame, MAP_SHARED));
	EXPECT_EQ(ENXIO, errno);
	EXPECT_TRUE(filled(theirs, 18));
	EXPECT_TRUE(filled(page, 17));

	/* Now every page of the pageblock is one that can't be moved. */
	ASSERT_EQ(0, unmovable_pages(self->device, frame, unmovable));
	EXPECT_EQ(found ? pageblock : 0, bits_set(unmovable, pageblock));
	close(reader);
	close(other);
	free(unmovable);
}

/* RAMCLAIM_IOC_UNMOVABLE checks what it is asked. */
TEST_F(ramclaim, unmovable_pages_of_a_bad_pageblock_are_refused)
{
	uint64_t *unmovable = calloc(bitmap_words() + 1, sizeof(*unmovable));
	struct ramclaim_unmovable arg;
	uint64_t frame;

	ASSERT_NE(NULL, unmovable);
	ASSERT_NE(NULL, claim_under_own_page(self->device, 19, &frame));
	REOPEN(self);
	arg = (struct ramclaim_unmovable) {
		.pfn = frame,
		.bitmap = (uintptr_t)unmovable,
		.bitmap_bytes = bitmap_words() * sizeof(*unmovable),
	};
	/* The kernel writes the array that it was told of, and nothing after. */
	unmovable[bitmap_words()] = 0x5a5a5a5a5a5a5a5aULL;
	ASSERT_EQ(0, ioctl(self->device, RAMCLAIM_IOC_UNMOVABLE, &arg));
	EXPECT_EQ(0x5a5a5a5a5a5a5a5aULL, unmovable[bitmap_words()]);

	arg.pfn = frame + 1;
	EXPECT_EQ(-1, ioctl(self->device, RAMCLAIM_IOC_UNMOVABLE, &arg));
	EXPECT_EQ(EINVAL, errno);
	arg.pfn = -pageblock;
	EXPECT_EQ(-1, ioctl(self->device, RAMCLAIM_IOC_UNMOVABLE, &arg));
	EXPECT_EQ(EINVAL, errno);
	/* A pageblock far above any RAM, and the one with frame 0. */
	arg.pfn = 1ULL << 40;
	EXPECT_EQ(-1, ioctl(self->device, RAMCLAIM_IOC_UNMOVABLE, &arg));
	EXPECT_EQ(ENXIO, errno);
	arg.pfn = 0;
	EXPECT_EQ(-1, ioctl(self->device, RAMCLAIM_IOC_UNMOVABLE, &arg));
	EXPECT_EQ(ENXIO, errno);

	arg.pfn = frame;
	arg.bitmap_bytes -= sizeof(*unmovable);
	EXPECT_EQ(-1, ioctl(self->device, RAMCLAIM_IOC_UNMOVABLE, &arg));
	EXPECT_EQ(EINVAL, errno);
	arg.bitmap_bytes += 2 * sizeof(*unmovable);
	EXPECT_EQ(-1, ioctl(self->device, RAMCLAIM_IOC_UNMOVABLE, &arg));
	EXPECT_EQ(EINVAL, errno);
	arg.bitmap_bytes -= sizeof(*unmovable);
	arg.bitmap = 0;
	EXPECT_EQ(-1, ioctl(self->device, RAMCLAIM_IOC_UNMOVABLE, &arg));
	EXPECT_EQ(EFAULT, errno);
	EXPECT_EQ(-1, ioctl(self->device, RAMCLAIM_IOC_UNMOVABLE, NULL));
	EXPECT_EQ(EFAULT, errno);
	free(unmovable);
}

TEST_F(ramclaim, only_claimed_frames_can_be_mapped_and_only_shared)
{
	uint64_t frame;
	void *mapped;
	int reader;

	ASSERT_NE(NULL, claim_under_own_page(self->device, 3, &frame));
	/* A private mapping would copy a page when it is written to. */
	EXPECT_EQ(MAP_FAILED, map_pageblock(self->device, frame, MAP_PRIVATE));
	EXPECT_EQ(EINVAL, errno);
	/* Two pages across either end of the pageblock. */
	mapped = mmap(NULL, 2 * page_size, PROT_READ, MAP_SHARED, self->device,
		      (frame + pageblock - 1) * page_size);
	EXPECT_EQ(MAP_FAILED, mapped);
	EXPECT_EQ(ENXIO, errno);
	mapped = mmap(NULL, 2 * page_size, PROT_READ, MAP_SHARED, self->device,
		      (frame - 1) * page_size);
	EXPECT_EQ(MAP_FAILED, mapped);
	EXPECT_EQ(ENXIO, errno);
	/* A part of the pageblock is fine. */
	mapped = mmap(NULL, page_size, PROT_READ | PROT_WRITE, MAP_SHARED,
		      self->device, (frame + pageblock - 1) * page_size);
	ASSERT_NE(MAP_FAILED, mapped);
	ASSERT_EQ(0, munmap(mapped, page_size));

	/* A file that is open for reading only can't claim or retire anything. */
	reader = open(DEVICE, O_RDONLY | O_CLOEXEC);
	ASSERT_LE(0, reader);
	REOPEN(self);
	EXPECT_EQ(EBADF, claim(reader, frame));
	EXPECT_EQ(-1, ioctl(reader, RAMCLAIM_IOC_RETIRE, &frame));
	EXPECT_EQ(EBADF, errno);
	EXPECT_EQ(MAP_FAILED, mmap(NULL, page_size, PROT_READ, MAP_SHARED,
				   reader, frame * page_size));
	EXPECT_EQ(ENXIO, errno);
	close(reader);
}

/* One mapping can cover pageblocks that were claimed one by one. */
TEST_F(ramclaim, a_mapping_can_cover_claims_that_follow_one_another)
{
	uint64_t frame, first;
	unsigned char *page = claim_under_own_page(self->device, 14, &frame);
	unsigned char *mapped;

	ASSERT_NE(NULL, page);
	/* A neighbour of the claimed pageblock that can be claimed too. */
	if (!claim(self->device, frame + pageblock))
		first = frame;
	else if (!claim(self->device, frame - pageblock))
		first = frame - pageblock;
	else
		SKIP(return, "neither neighbour of a claimed pageblock could be claimed");
	mapped = mmap(NULL, 2 * pageblock * page_size, PROT_READ | PROT_WRITE,
		      MAP_SHARED, self->device, first * page_size);
	ASSERT_NE(MAP_FAILED, mapped);
	EXPECT_TRUE(all_zero(mapped, 2 * pageblock * page_size));
	/* The two pages at the boundary. */
	fill(mapped + (pageblock - 1) * page_size, 15);
	fill(mapped + pageblock * page_size, 16);
	EXPECT_TRUE(filled(mapped + (pageblock - 1) * page_size, 15));
	EXPECT_TRUE(filled(mapped + pageblock * page_size, 16));
	ASSERT_EQ(0, munmap(mapped, 2 * pageblock * page_size));
	mapped = mmap(NULL, page_size, PROT_READ, MAP_SHARED, self->device,
		      (first + pageblock) * page_size);
	ASSERT_NE(MAP_FAILED, mapped);
	EXPECT_TRUE(filled(mapped, 16));
}

TEST_F(ramclaim, nothing_else_reaches_the_frames_through_the_mapping)
{
	uint64_t frame;
	unsigned char *block;
	unsigned char byte;
	int memory, status;
	pid_t child;

	ASSERT_NE(NULL, claim_under_own_page(self->device, 4, &frame));
	block = map_pageblock(self->device, frame, MAP_SHARED);
	ASSERT_NE(MAP_FAILED, block);
	block[0] = 0x5a;

	/* /proc/PID/mem and ptrace go through GUP, which refuses the mapping. */
	memory = open("/proc/self/mem", O_RDWR);
	ASSERT_LE(0, memory);
	EXPECT_EQ(-1, pread(memory, &byte, 1, (uintptr_t)block));
	EXPECT_EQ(-1, pwrite(memory, &byte, 1, (uintptr_t)block));
	close(memory);
	EXPECT_EQ(0x5a, block[0]);

	/* A child doesn't inherit the mapping. */
	child = fork();
	ASSERT_LE(0, child);
	if (!child) {
		/* Don't dump core for the expected fault. */
		prctl(PR_SET_DUMPABLE, 0);
		_exit(block[0]);
	}
	ASSERT_EQ(child, waitpid(child, &status, 0));
	EXPECT_TRUE(WIFSIGNALED(status));
	EXPECT_EQ(SIGSEGV, WTERMSIG(status));
}

/* The pages are the file's for as long as a mapping of them is left. */
TEST_F(ramclaim, a_mapping_keeps_the_claim_after_the_descriptor_is_closed)
{
	uint64_t frame;
	unsigned char *block;

	ASSERT_NE(NULL, claim_under_own_page(self->device, 17, &frame));
	block = map_pageblock(self->device, frame, MAP_SHARED);
	ASSERT_NE(MAP_FAILED, block);
	fill(block, 18);
	REOPEN(self);
	EXPECT_EQ(EBUSY, claim(self->device, frame));
	EXPECT_TRUE(filled(block, 18));
	fill(block + page_size, 19);
	EXPECT_TRUE(filled(block + page_size, 19));
	ASSERT_EQ(0, munmap(block, pageblock * page_size));
	EXPECT_EQ(0, claim_again(self->device, frame, pageblock));
}

TEST_F(ramclaim, a_killed_owner_frees_its_pages)
{
	uint64_t frame = 0;
	int pipes[2], status, result;
	pid_t child;

	ASSERT_EQ(0, pipe(pipes));
	child = fork();
	ASSERT_LE(0, child);
	if (!child) {
		int device = open(DEVICE, O_RDWR);
		unsigned char *block;

		if (!claim_under_own_page(device, 5, &frame))
			_exit(1);
		block = map_pageblock(device, frame, MAP_SHARED);
		if (block == MAP_FAILED)
			_exit(1);
		memset(block, 0xa5, pageblock * page_size);
		if (write(pipes[1], &frame, sizeof(frame)) != sizeof(frame))
			_exit(1);
		pause();
		_exit(1);
	}
	close(pipes[1]);
	ASSERT_EQ((ssize_t)sizeof(frame), read(pipes[0], &frame, sizeof(frame)));
	EXPECT_EQ(EBUSY, claim(self->device, frame));
	ASSERT_EQ(0, kill(child, SIGKILL));
	ASSERT_EQ(child, waitpid(child, &status, 0));
	result = claim_again(self->device, frame, pageblock);
	EXPECT_EQ(0, result);
	if (!result) {
		unsigned char *block = map_pageblock(self->device, frame,
						     MAP_SHARED);

		ASSERT_NE(MAP_FAILED, block);
		EXPECT_TRUE(all_zero(block, pageblock * page_size));
	}
}

/*
 * A claim leaves a huge page of a hugetlb pool where it is: while the kernel
 * empties a pageblock, a free huge page in it can't be handed out.
 */
TEST_F(ramclaim, a_claim_leaves_hugetlb_pages_alone)
{
	enum { HUGE = 2 << 20, PAGES = 4 };
	char before[32] = "", wanted[32];
	int pool = open("/proc/sys/vm/nr_hugepages", O_RDWR);
	uint64_t *unmovable = calloc(bitmap_words(), sizeof(*unmovable));
	unsigned char *pages = MAP_FAILED;
	int length;

	ASSERT_NE(NULL, unmovable);
	if (pool < 0 || pread(pool, before, sizeof(before) - 1, 0) <= 0)
		SKIP(return, "can't read /proc/sys/vm/nr_hugepages");
	length = snprintf(wanted, sizeof(wanted), "%ld", atol(before) + PAGES);
	if (pwrite(pool, wanted, length, 0) == length)
		pages = mmap(NULL, PAGES * HUGE, PROT_READ | PROT_WRITE,
			     MAP_PRIVATE | MAP_ANONYMOUS | MAP_HUGETLB, -1, 0);
	if (pages != MAP_FAILED) {
		for (int i = 0; i < PAGES; i++) {
			uint64_t frame;

			fill(pages + i * HUGE, 200 + i);
			frame = frame_of(pages + i * HUGE);
			EXPECT_NE(0ULL, frame);
			EXPECT_EQ(EBUSY, claim(self->device, pageblock_of(frame)));
			/* No part of a pageblock with a huge page can be claimed. */
			EXPECT_EQ(EBUSY, claim_pages(self->device, pageblock_of(frame), 1));
			EXPECT_EQ(0, unmovable_pages(self->device, pageblock_of(frame),
						     unmovable));
			EXPECT_EQ(pageblock, bits_set(unmovable, pageblock));
			/* The huge page didn't move. */
			EXPECT_EQ(frame, frame_of(pages + i * HUGE));
			EXPECT_TRUE(filled(pages + i * HUGE, 200 + i));
		}
		munmap(pages, PAGES * HUGE);
	}
	/* The pool as it was. */
	pwrite(pool, before, strlen(before), 0);
	close(pool);
	free(unmovable);
	if (pages == MAP_FAILED)
		SKIP(return, "can't get huge pages of 2 MiB from a hugetlb pool");
}

/* The /proc/kpageflags entry of @frame; 0 if it can't be read. */
static uint64_t flags_of(uint64_t frame)
{
	uint64_t flags = 0;
	int kpageflags = open("/proc/kpageflags", O_RDONLY);

	if (pread(kpageflags, &flags, sizeof(flags), frame * sizeof(flags)) !=
	    sizeof(flags))
		flags = 0;
	close(kpageflags);
	return flags;
}

/* HardwareCorrupted of /proc/meminfo, in kB; -1 if it isn't there. */
static long hardware_corrupted(void)
{
	FILE *meminfo = fopen("/proc/meminfo", "r");
	char line[128];
	long kb = -1;

	while (meminfo && fgets(line, sizeof(line), meminfo))
		if (sscanf(line, "HardwareCorrupted: %ld kB", &kb) == 1)
			break;
	if (meminfo)
		fclose(meminfo);
	return kb;
}

/* Ask the kernel to unpoison @frame. Returns 0, or the errno. */
static int unpoison(uint64_t frame)
{
	char number[32];
	int length = snprintf(number, sizeof(number), "%#llx",
			      (unsigned long long)frame);
	int file = open(UNPOISON, O_WRONLY);
	int result;

	if (file < 0)
		return errno;
	result = write(file, number, length) == length ? 0 : errno;
	close(file);
	return result;
}

/*
 * A retired page is poisoned, stays the file's while the file is open, and
 * stays out of use when the file's other pages are freed. The test puts the
 * page back into use at its end, by unpoisoning it; without a way to do that,
 * it would cost the machine a page until the next boot, so it is skipped.
 */
TEST_F(ramclaim, a_retired_page_stays_out_of_use)
{
	enum { KPF_HWPOISON = 19 };
	uint64_t frame, bad, other;
	unsigned char *block;
	long before = hardware_corrupted();

	if (access(UNPOISON, W_OK))
		SKIP(return, UNPOISON " is missing: is CONFIG_HWPOISON_INJECT on, and debugfs mounted?");
	ASSERT_LE(0, before);
	ASSERT_NE(NULL, claim_under_own_page(self->device, 11, &frame));
	bad = frame + pageblock / 2;
	/* Only a page that this file has claimed can be retired. */
	other = frame + pageblock;
	EXPECT_EQ(-1, ioctl(self->device, RAMCLAIM_IOC_RETIRE, &other));
	EXPECT_EQ(ENXIO, errno);
	EXPECT_EQ(before, hardware_corrupted());

	block = map_pageblock(self->device, frame, MAP_SHARED);
	ASSERT_NE(MAP_FAILED, block);
	fill(block + pageblock / 2 * page_size, 12);
	ASSERT_EQ(0, ioctl(self->device, RAMCLAIM_IOC_RETIRE, &bad));
	EXPECT_NE(0ULL, flags_of(bad) >> KPF_HWPOISON & 1);
	EXPECT_EQ(0ULL, flags_of(bad + 1) >> KPF_HWPOISON & 1);
	EXPECT_EQ(before + page_size / 1024, hardware_corrupted());
	/* The mapping still works, and a second retiring changes nothing. */
	EXPECT_TRUE(filled(block + pageblock / 2 * page_size, 12));
	ASSERT_EQ(0, ioctl(self->device, RAMCLAIM_IOC_RETIRE, &bad));
	EXPECT_EQ(before + page_size / 1024, hardware_corrupted());
	/* The file still has the page, so the kernel doesn't unpoison it. */
	EXPECT_NE(0, unpoison(bad));
	EXPECT_NE(0ULL, flags_of(bad) >> KPF_HWPOISON & 1);
	EXPECT_TRUE(filled(block + pageblock / 2 * page_size, 12));

	/*
	 * Once the file's pages are freed, the page is still poisoned, and in
	 * nobody's hands: it keeps its pageblock from being claimed, but not
	 * the pages before it (which this frees again).
	 */
	ASSERT_EQ(0, munmap(block, pageblock * page_size));
	REOPEN(self);
	EXPECT_NE(0ULL, flags_of(bad) >> KPF_HWPOISON & 1);
	EXPECT_EQ(EBUSY, claim(self->device, frame));

	/* Unpoisoned, it is an ordinary free page again. */
	ASSERT_EQ(0, unpoison(bad));
	EXPECT_EQ(before, hardware_corrupted());
	EXPECT_EQ(0ULL, flags_of(bad) >> KPF_HWPOISON & 1);
	EXPECT_EQ(0, claim_again(self->device, frame, pageblock));
}

/*
 * Make a file of @pages pages in the current directory, page i filled with
 * pattern(@tag + i), and written to the disk, so that its pages in the page
 * cache are clean. Returns the file, open and already unlinked; -1 if the
 * directory isn't on a disk, or the file can't be made.
 */
static int clean_file(uint64_t tag, int pages)
{
	char name[] = "ramclaim-test-XXXXXX";
	unsigned char page[page_size];
	struct statfs fs;
	int file;

	if (statfs(".", &fs) || fs.f_type == TMPFS_MAGIC ||
	    fs.f_type == RAMFS_MAGIC)
		return -1;
	file = mkstemp(name);
	if (file < 0)
		return -1;
	unlink(name);
	for (int i = 0; i < pages; i++) {
		fill(page, tag + i);
		if (write(file, page, page_size) != page_size) {
			close(file);
			return -1;
		}
	}
	if (fsync(file)) {
		close(file);
		return -1;
	}
	return file;
}

/* Whether page @index of @file is in the page cache. */
static int cached(int file, int index)
{
	unsigned char vector = 0;
	void *mapped = mmap(NULL, page_size, PROT_READ, MAP_SHARED, file,
			    (off_t)index * page_size);

	if (mapped == MAP_FAILED)
		return 0;
	/* mincore() doesn't read the page in. */
	mincore(mapped, page_size, &vector);
	munmap(mapped, page_size);
	return vector & 1;
}

/*
 * A claim moves a clean page of a file, mapped or not, instead of dropping it
 * from the page cache.
 */
TEST_F(ramclaim, a_claim_keeps_clean_file_pages_in_the_page_cache)
{
	/* Enough pages to be in tens of pageblocks, some of which can be claimed. */
	enum { PAGES = 16384, TAG = 100 };

	for (int mapped = 0; mapped <= 1; mapped++) {
		uint64_t frame = 0, tried = 0;
		int moved = -1;
		int file = clean_file(TAG, PAGES);
		unsigned char *page = MAP_FAILED;

		if (file < 0)
			SKIP(return, "can't make a file on a disk in the current directory");
		/* The first of the file's pages whose pageblock can be claimed. */
		for (int i = 0; i < PAGES && moved < 0; i++) {
			page = mmap(NULL, page_size, PROT_READ, MAP_SHARED,
				    file, (off_t)i * page_size);
			ASSERT_NE(MAP_FAILED, page);
			ASSERT_TRUE(filled(page, TAG + i));
			/* Where the page is now: an earlier try may have moved it. */
			frame = frame_of(page);
			ASSERT_NE(0ULL, frame);
			if (!mapped || pageblock_of(frame) == tried)
				ASSERT_EQ(0, munmap(page, page_size));
			if (pageblock_of(frame) == tried)
				continue;
			tried = pageblock_of(frame);
			ASSERT_TRUE(cached(file, i));
			if (!claim(self->device, tried))
				moved = i;
			else if (mapped)
				ASSERT_EQ(0, munmap(page, page_size));
		}
		ASSERT_LE(0, moved);
		EXPECT_TRUE(cached(file, moved));
		if (!mapped)
			page = mmap(NULL, page_size, PROT_READ, MAP_SHARED,
				    file, (off_t)moved * page_size);
		ASSERT_NE(MAP_FAILED, page);
		EXPECT_TRUE(filled(page, TAG + moved));
		EXPECT_NE(0ULL, frame_of(page));
		EXPECT_NE(tried, pageblock_of(frame_of(page)));
		munmap(page, page_size);
		close(file);
		REOPEN(self);
	}
}

/*
 * Direct I/O that pins the pages of its buffer, as ext4's and XFS's does for
 * a file on a disk, can't use the mapping. (Some filesystems read into the
 * buffer through the page cache instead, which works.)
 */
TEST_F(ramclaim, direct_io_can_not_pin_the_mapping)
{
	uint64_t frame;
	unsigned char *block;
	/* With data on the disk: a read of a hole would only write zeroes. */
	int file = clean_file(8, 1);

	if (file < 0)
		SKIP(return, "can't make a file on a disk in the current directory");
	if (fcntl(file, F_SETFL, O_DIRECT))
		SKIP(return, "can't turn on O_DIRECT for the file");
	ASSERT_NE(NULL, claim_under_own_page(self->device, 8, &frame));
	block = map_pageblock(self->device, frame, MAP_SHARED);
	ASSERT_NE(MAP_FAILED, block);
	if (pread(file, block, page_size, 0) == page_size) {
		struct statfs fs;

		EXPECT_TRUE(filled(block, 8));
		ASSERT_EQ(0, fstatfs(file, &fs));
		/* ext4 and XFS pin the buffer of a read from a disk. */
		EXPECT_NE(EXT4_SUPER_MAGIC, fs.f_type);
		EXPECT_NE(XFS_SUPER_MAGIC, fs.f_type);
		SKIP(return, "the filesystem's direct I/O doesn't pin its buffer");
	}
	EXPECT_EQ(EFAULT, errno);
	EXPECT_TRUE(all_zero(block, page_size));
	close(file);
}

/*
 * The top-level "System RAM" ranges of /proc/iomem as [first frame, end
 * frame) pairs, @max of them at most; returns their number.
 */
static int ram_ranges(uint64_t ranges[][2], int max)
{
	FILE *iomem = fopen("/proc/iomem", "r");
	char line[256];
	int count = 0;

	if (!iomem)
		return 0;
	while (count < max && fgets(line, sizeof(line), iomem)) {
		unsigned long long first, last;

		/* Lines of nested resources start with spaces. */
		if (line[0] == ' ' || !strstr(line, " : System RAM"))
			continue;
		if (sscanf(line, "%llx-%llx", &first, &last) != 2)
			continue;
		ranges[count][0] = (first + page_size - 1) / page_size;
		ranges[count][1] = (last + 1) / page_size;
		count++;
	}
	fclose(iomem);
	return count;
}

/* A run of pages that a test claimed, mapped at @at. */
struct mapped_run {
	unsigned char *at;
	uint64_t frame;
	uint64_t pages;
};

/*
 * Claim the run of @pages pages from @frame on, map it, check that it is
 * zeroed, and write a pattern that tells each page's frame. Returns 0 and
 * fills *@run, or returns the claim's errno; -1 if the mapping failed or the
 * pages weren't zeroed.
 */
static int claim_and_fill(int device, uint64_t frame, uint64_t pages,
			  struct mapped_run *run)
{
	int result = claim_pages(device, frame, pages);

	if (result)
		return result;
	run->at = mmap(NULL, pages * page_size, PROT_READ | PROT_WRITE,
		       MAP_SHARED, device, frame * page_size);
	run->frame = frame;
	run->pages = pages;
	if (run->at == MAP_FAILED || !all_zero(run->at, pages * page_size))
		return -1;
	for (uint64_t page = 0; page < pages; page++)
		fill(run->at + page * page_size, frame + page);
	return 0;
}

/*
 * Claim every pageblock of RAM that can be claimed (of the first 16 GiB of
 * pageblocks, so that the test's time has a bound), and try, in the
 * pageblocks that fail with EBUSY, the runs of pages between the pages that
 * RAMCLAIM_IOC_UNMOVABLE shows (the first 20000 such runs: each try costs
 * the same, however short the run); write to what was claimed and read it
 * back, 16 pageblocks at a time. Pages of our own (anonymous ones, and a
 * file's) are among what is moved out of the way, and must keep their
 * contents.
 */
TEST_F_TIMEOUT(ramclaim, a_sweep_of_ram_moves_pages_intact, 900)
{
	enum { CANARIES = 4096, WINDOW = 16, FILE_PAGES = 256, FILE_TAG = 5000, RANGES = 256 };
	const unsigned long most = (16ULL << 30) / page_size / pageblock;
	const unsigned long most_runs = 20000;
	/* A pageblock has at most half as many runs as pages. */
	const size_t room = WINDOW * (pageblock / 2 + 1);
	struct mapped_run *held = calloc(room, sizeof(*held));
	uint64_t *unmovable = calloc(bitmap_words(), sizeof(*unmovable));
	static uint64_t ranges[RANGES][2];
	static uint64_t canary_frames[CANARIES];
	int count = ram_ranges(ranges, RANGES);
	unsigned char *canaries, *file_pages = MAP_FAILED;
	unsigned long tried = 0, claimed = 0, moved = 0;
	unsigned long busy = 0, short_of_memory = 0, invalid = 0, odd = 0;
	unsigned long runs = 0, runs_claimed = 0, run_pages = 0, runs_odd = 0;
	unsigned long unanswered = 0;
	size_t holding = 0;
	int in_window = 0;
	int file = clean_file(FILE_TAG, FILE_PAGES);

	ASSERT_NE(NULL, held);
	ASSERT_NE(NULL, unmovable);
	ASSERT_LT(0, count);
	if (count == RANGES)
		TH_LOG("only the first %d ranges of RAM are swept", RANGES);
	canaries = mmap(NULL, CANARIES * page_size, PROT_READ | PROT_WRITE,
			MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
	ASSERT_NE(MAP_FAILED, canaries);
	madvise(canaries, CANARIES * page_size, MADV_NOHUGEPAGE);
	for (int i = 0; i < CANARIES; i++) {
		fill(canaries + i * page_size, 1000 + i);
		canary_frames[i] = frame_of(canaries + i * page_size);
	}
	if (file >= 0) {
		file_pages = mmap(NULL, FILE_PAGES * page_size, PROT_READ,
				  MAP_SHARED, file, 0);
		ASSERT_NE(MAP_FAILED, file_pages);
		for (int i = 0; i < FILE_PAGES; i++)
			ASSERT_TRUE(filled(file_pages + i * page_size, FILE_TAG + i));
	}

	/* Read the window's runs back, and free them. */
#define END_WINDOW() do {							\
	for (size_t i = 0; i < holding; i++) {					\
		for (uint64_t page = 0; page < held[i].pages; page++)		\
			ASSERT_TRUE(filled(held[i].at + page * page_size,	\
					   held[i].frame + page));		\
		ASSERT_EQ(0, munmap(held[i].at, held[i].pages * page_size));	\
	}									\
	REOPEN(self);								\
	holding = 0;								\
	in_window = 0;								\
} while (0)

	for (int range = 0; range < count; range++) {
		uint64_t end = ranges[range][1];
		uint64_t frame = (ranges[range][0] + pageblock - 1) /
				 pageblock * pageblock;

		for (; frame + pageblock <= end && tried < most; frame += pageblock) {
			int result = claim_and_fill(self->device, frame, pageblock,
						    &held[holding]);

			tried++;
			ASSERT_NE(-1, result);
			if (result == EBUSY)
				busy++;
			else if (result == ENOMEM)
				short_of_memory++;
			else if (result == ENXIO)
				invalid++;
			else if (result)
				odd++;
			if (!result) {
				claimed++;
				holding++;
			}
			/* The runs between the pages that can't be moved. */
			if (result == EBUSY && runs < most_runs &&
			    unmovable_pages(self->device, frame, unmovable)) {
				unanswered++;
			} else if (result == EBUSY && runs < most_runs) {
				for (uint64_t first = 0; first < pageblock; first++) {
					uint64_t length = 0;

					while (first + length < pageblock &&
					       !bit(unmovable, first + length))
						length++;
					/* The whole pageblock has just failed. */
					if (length == pageblock)
						break;
					if (!length)
						continue;
					result = claim_and_fill(self->device,
								frame + first, length,
								&held[holding]);
					ASSERT_NE(-1, result);
					runs++;
					if (!result) {
						runs_claimed++;
						run_pages += length;
						holding++;
					} else if (result != EBUSY && result != ENOMEM) {
						runs_odd++;
					}
					first += length;
				}
			}
			if (++in_window == WINDOW)
				END_WINDOW();
		}
	}
	END_WINDOW();
#undef END_WINDOW

	for (int i = 0; i < CANARIES; i++) {
		ASSERT_TRUE(filled(canaries + i * page_size, 1000 + i));
		moved += frame_of(canaries + i * page_size) != canary_frames[i];
	}
	for (int i = 0; file >= 0 && i < FILE_PAGES; i++)
		ASSERT_TRUE(filled(file_pages + i * page_size, FILE_TAG + i));
	TH_LOG("claimed %lu of %lu pageblocks (%lu EBUSY, %lu ENOMEM, %lu ENXIO, %lu other)",
	       claimed, tried, busy, short_of_memory, invalid, odd);
	TH_LOG("in the EBUSY ones, claimed %lu of %lu runs, with %lu pages (%lu runs failed oddly, %lu pageblocks' pages that can't be moved weren't told)",
	       runs_claimed, runs, run_pages, runs_odd, unanswered);
	TH_LOG("%lu of %d anonymous pages of ours moved", moved, CANARIES);
	EXPECT_EQ(0UL, odd);
	EXPECT_EQ(0UL, runs_odd);
	EXPECT_LT(0UL, claimed);
	/* A machine may lack a pageblock that is claimable only in part. */
	if (runs)
		EXPECT_LT(0UL, runs_claimed);
	free(unmovable);
	free(held);
}

TEST_HARNESS_MAIN
