.. SPDX-License-Identifier: GPL-2.0

========================================
ramclaim: claim RAM by page frame number
========================================

``/dev/ramclaim`` lets a program take chosen page frames of a running machine
out of use, map them, and give them back, or retire the ones that it found to
be bad. It is meant for programs that test RAM: a tester must write to every
frame it tests, so it needs frames that nothing else uses, and it wants to
choose them, so that it gets through all of RAM.

Without this device, a program can choose frames only a memory block at a time
(128 MiB or more on x86-64), by offlining the block, and the kernel refuses to
offline a block that holds a single page it can't move. A claim through this
device is of a run of pages inside one pageblock (2 MiB on most machines), and
a page that the kernel can't move fails only the claims of the runs that have
it, so the tester can claim the runs of pages around such a page.

Opening the device takes ``CAP_SYS_ADMIN`` (in the initial user namespace);
the device node is made with mode 0600. Whoever holds the open file
descriptor afterwards can use it; claiming and retiring need a descriptor
that is open for writing.

Interface
=========

The ioctls and their structures are defined in ``<linux/ramclaim.h>``.

``RAMCLAIM_IOC_PAGEBLOCK_PAGES``
    Takes a pointer to a ``__u64``, and stores the number of pages in a
    pageblock there.

``RAMCLAIM_IOC_CLAIM``
    Takes a pointer to a ``struct ramclaim_range``: the page frame number of
    the first page of a run of pages, and the number of pages. The run must
    lie inside one pageblock. The kernel moves what the pages hold to other
    pages, fills the pages with zeroes, and records that the open file owns
    them. It moves clean pages of files like all others, where other users of
    ``alloc_contig_range()`` drop them from the page cache. (While memory is
    short, finding room for the moved pages can still push pages out of the
    page cache.)

    Errors:

    ``EBADF``
        The file isn't open for writing.
    ``EINVAL``
        The run is empty, isn't inside one pageblock, or has a frame number
        that the kernel can't hold.
    ``ENXIO``
        The pageblock isn't all online memory of one zone. (A pageblock with
        a hole in it can give ``EBUSY`` instead.)
    ``EBUSY``
        The kernel can't empty the run now: a page of it can't be moved (it
        is the kernel's own, pinned, or claimed already); the pageblock is
        part of a CMA area or of the reserve for atomic allocations, or has,
        anywhere in it, a reserved page or a huge page of a hugetlb pool,
        free or in use; something else is isolating the pageblock; or memory
        is being hot-plugged or offlined. Other pages of the pageblock that
        can't be moved don't fail the claim if they are outside the run.
    ``ENOMEM``
        Memory is too short: to move the contents to, or to record the
        claim.
    ``EINTR``
        A fatal signal is pending. (A claim that waits for a page that is
        locked or under writeback doesn't notice the signal until then.)
    ``EFAULT``
        The pointer is bad.

    A claim that fails may have moved some of the run's pages already. A
    claim takes all of its run or nothing: one page that can't be moved fails
    it, so a claimer that wants the rest of the run claims the pages before
    and after that page.

``RAMCLAIM_IOC_UNMOVABLE``
    Takes a pointer to a ``struct ramclaim_unmovable``: the page frame number
    of a pageblock's first page, and the address and size in bytes of an
    array of ``__u64`` with a bit for each page of the pageblock (the size is
    the pageblock's pages / 8, rounded up to a multiple of 8). The kernel
    sets bit ``i % 64`` of element ``i / 64`` if a claim of a run that has
    page ``pfn + i`` fails because of that page (the kernel takes the page
    for unmovable), and clears the bit otherwise. It sets every bit if no
    part of the pageblock can be claimed: for the reasons that are about the
    whole pageblock under ``EBUSY`` above.

    This is for picking the runs to claim in a pageblock whose claim as a
    whole failed with ``EBUSY``. The answer is a look at pages that nothing
    holds still, with the test that a claim itself starts with: a claim of
    a run whose bits are all clear can still fail (a page is pinned, or was
    allocated since), and a page whose bit is set can be free a moment later.
    In ``ZONE_MOVABLE``, that test takes every page for movable unless it is
    reserved or a huge page of a hugetlb pool, so the answer there doesn't
    show a page that is claimed or the kernel's own.

    Errors: ``EINVAL`` if the frame number isn't a pageblock's first or the
    size is wrong; ``ENXIO`` if the pageblock isn't all online memory of one
    zone; ``EBUSY`` while memory is being hot-plugged or offlined;
    ``ENOMEM``; ``EFAULT`` for a bad pointer.

``RAMCLAIM_IOC_RETIRE``
    Takes a pointer to a ``__u64`` that holds the page frame number of one
    page that this open file has claimed: a page whose memory the claimer
    found to be bad. The kernel marks the page as poisoned, as it does when
    it soft-offlines a page (the page counts in ``HardwareCorrupted`` of
    ``/proc/meminfo``; ``vm.enable_soft_offline`` doesn't apply), and doesn't
    free it with the file's other pages. The page never goes back to the page
    allocator, so nothing can take it before it is retired. A mapping of the
    page stays as it is. Retiring a page again changes nothing.

    Once the file is released, the page is in the state of a soft-offlined
    page, and stays out of use until the next boot, unless it is unpoisoned
    (``unpoison-pfn`` of ``CONFIG_HWPOISON_INJECT``, see
    Documentation/mm/hwpoison.rst) or its memory is hot-removed and added
    again. While the file is open, the kernel refuses to unpoison any of its
    pages.

    Errors: ``EBADF`` if the file isn't open for writing; ``ENXIO`` if this
    open file hasn't claimed the page; ``EFAULT`` for a bad pointer.

``mmap()``
    Maps pages that this open file has claimed. The file offset is the
    physical address of the first page. The mapping must be shared
    (``MAP_SHARED``); it may cover pages of several claims that follow one
    another. Fails with ``ENXIO`` if it would cover a page that this open file
    hasn't claimed, and with ``EINVAL`` if it is private.

    The mapping is ``VM_PFNMAP``: the pages can't be pinned through it, so
    they can't be the buffer of direct I/O that pins its buffer, nor be read
    with ``ptrace()`` or through ``/proc/PID/mem``; their contents aren't
    part of a core dump; and a child of ``fork()`` doesn't inherit the
    mapping.

The claimed pages are freed, except for the poisoned ones (those that were
retired, and any that a memory failure hit meanwhile), when the open file is
released: once the last reference to it is gone, which means every file
descriptor for it (also one that is in transit over a socket) and every
mapping. The death of every process that has one of them does that. There
isn't a way to free some of the pages earlier; open the device once for each
set of pages that is to be freed together.

Notes
=====

- Claimed pages don't show up in any process's memory use, and ``MemFree``
  and ``MemAvailable`` go down as pages are claimed. Nothing but the
  claimer's own restraint limits how much it claims.
- Memory in which an open file has claims can't be offlined: the attempt
  fails with ``EBUSY``.
- A claim may split a transparent huge page for which the kernel can't find a
  free huge page to move to. Claims leave the huge pages of hugetlb pools
  alone: while the kernel empties a pageblock, a free huge page in it can't be
  handed out, which could fail a page fault of the pool's user.
- Each claim that gets as far as moving pages makes every CPU flush its
  batches of pages (``lru_cache_disable()``, with an expedited RCU grace
  period), whatever the size of the run. A claimer that claims many short
  runs pays that for each.
- While the kernel empties a run, its whole pageblock is isolated: the
  pageblock's free pages can't be allocated, and (with ``CONFIG_CMA``) a
  long-term pin of a page in it migrates the page first.
- A claim waits for pages that are locked or under writeback, so it can take
  as long as the I/O it waits for, and can't be killed meanwhile.
- The kernel moves a claimed page's contents to a page of the same node if it
  can, but not always of the same zone: a page from ``ZONE_DMA32`` can end
  up above 4 GiB, as it can when memory is offlined.
- The pages go back to the kernel holding whatever the claimer left in them,
  unless the kernel is set to wipe pages when they are freed
  (``init_on_free``).
