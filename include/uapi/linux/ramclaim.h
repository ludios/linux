/* SPDX-License-Identifier: GPL-2.0 WITH Linux-syscall-note */
/*
 * ramclaim: claim RAM by frame number, and map it.
 * See Documentation/misc-devices/ramclaim.rst.
 */
#ifndef _UAPI_LINUX_RAMCLAIM_H
#define _UAPI_LINUX_RAMCLAIM_H

#include <linux/ioctl.h>
#include <linux/types.h>

#define RAMCLAIM_IOC_MAGIC	0xC1

/* A run of pages, by page frame number. */
struct ramclaim_range {
	__u64 pfn;	/* the first page */
	__u64 nr_pages;
};

/*
 * Stores, where the argument points, how many pages a pageblock has (512 on
 * most machines with 4 KiB pages).
 */
#define RAMCLAIM_IOC_PAGEBLOCK_PAGES	_IOR(RAMCLAIM_IOC_MAGIC, 0, __u64)

/*
 * Claims the run of pages that the argument points to, which must lie inside
 * one pageblock. The kernel moves whatever the pages hold elsewhere and fills
 * them with zeroes. The pages then belong to the open file until it is
 * released (when its last descriptor is closed and its last mapping is gone),
 * and the file can mmap() them.
 *
 * Fails with EBADF if the file isn't open for writing; with
 * EINVAL if the run is empty or isn't inside one pageblock; with
 * ENXIO if the pageblock isn't all online memory of one zone; with EBUSY if
 * the kernel can't empty the run now, or if the run starts partway into a
 * large folio (see the documentation for all the reasons); with ENOMEM if
 * memory is too short; with EINTR if a fatal signal arrived.
 * A claim that fails may have moved some of the run's pages already.
 */
#define RAMCLAIM_IOC_CLAIM	_IOW(RAMCLAIM_IOC_MAGIC, 1, struct ramclaim_range)

/*
 * Retires the page whose frame number the argument points to, which the open
 * file must have claimed: for a page whose memory the claimer found to be
 * bad. The kernel marks the page as poisoned (it counts in HardwareCorrupted
 * of /proc/meminfo), and doesn't free it when the file is released, so that
 * nothing uses the page again. A mapping of the page stays as it is. Retiring
 * a page again changes nothing.
 *
 * Fails with EBADF if the file isn't open for writing, and with ENXIO if the
 * open file hasn't claimed the page.
 */
#define RAMCLAIM_IOC_RETIRE	_IOW(RAMCLAIM_IOC_MAGIC, 2, __u64)

/* Where to put the answer of RAMCLAIM_IOC_UNMOVABLE for a pageblock. */
struct ramclaim_unmovable {
	__u64 pfn;		/* the pageblock's first page */
	__u64 bitmap;		/* the address of an array of __u64 */
	__u64 bitmap_bytes;	/* the array's size */
};

/*
 * Finds the pages of a pageblock that a claim can't have now, for the
 * pageblock that the argument points to. The array has a bit for each page of
 * the pageblock: its size must be the pageblock's pages / 8, rounded up to a
 * multiple of 8. The kernel sets bit (i % 64) of element (i / 64) if it takes
 * page pfn + i for one that it can't move, which fails every claim of a run
 * with that page, and clears the bit if it doesn't. Every bit is set if a
 * claim of any part of the pageblock fails for a reason that is about the
 * whole pageblock (see RAMCLAIM_IOC_CLAIM in the documentation).
 *
 * This is for picking the runs to claim in a pageblock, right after a claim
 * of the whole pageblock failed with EBUSY (that claim has made the CPUs
 * flush their batches of pages, in which a page looks unmovable). It is a
 * look at pages that nothing holds still, and it is the look that a claim
 * starts with, not its outcome: a claim of a run whose bits are all clear
 * still fails, as a whole, if a page of it turns out not to be movable (a
 * pinned page, or in ZONE_MOVABLE any page that is in use and can't be
 * moved), or has changed hands since, or if the run starts partway into a
 * large folio (see RAMCLAIM_IOC_CLAIM in the documentation).
 *
 * Fails with EBADF if the file isn't open for writing; with EINVAL if pfn
 * isn't a pageblock's first page, the pageblock has a frame number that the
 * kernel can't hold, or bitmap_bytes is wrong; with ENXIO if the pageblock
 * isn't all online memory of one zone; with EBUSY while memory is being
 * hot-plugged or offlined; with EFAULT if the argument can't be read or the
 * array can't be written.
 */
#define RAMCLAIM_IOC_UNMOVABLE	_IOW(RAMCLAIM_IOC_MAGIC, 3, struct ramclaim_unmovable)

#endif /* _UAPI_LINUX_RAMCLAIM_H */
