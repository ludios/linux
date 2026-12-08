// SPDX-License-Identifier: GPL-2.0
/*
 * ramclaim: lets a task with CAP_SYS_ADMIN claim RAM by frame number and map
 * it, so that a program can test the RAM of a running machine.
 *
 * A claim is alloc_contig_range() on a run of pages inside one pageblock: the
 * kernel moves what the pages hold elsewhere, and fails if it can't. The
 * claimed pages belong to the open file. They are mapped without a reference
 * (VM_PFNMAP), so that nothing can get hold of a page through its mapping,
 * and they are freed when the file is released, which is after the last
 * reference to it has gone. A page that the claimer retired meanwhile, as
 * bad, isn't freed then: it stays poisoned.
 *
 * Memory in which an open file has claims can't be offlined (a memory
 * notifier refuses), so the claimed pages keep their struct pages.
 *
 * See Documentation/misc-devices/ramclaim.rst.
 */

#define pr_fmt(fmt) KBUILD_MODNAME ": " fmt

#include <linux/bitmap.h>
#include <linux/capability.h>
#include <linux/fs.h>
#include <linux/gfp.h>
#include <linux/list.h>
#include <linux/memory.h>
#include <linux/memory_hotplug.h>
#include <linux/miscdevice.h>
#include <linux/mm.h>
#include <linux/mmzone.h>
#include <linux/module.h>
#include <linux/mutex.h>
#include <linux/overflow.h>
#include <linux/page-isolation.h>
#include <linux/pageblock-flags.h>
#include <linux/sched.h>
#include <linux/slab.h>
#include <linux/swap.h>
#include <linux/uaccess.h>
#include <linux/xarray.h>
#include <uapi/linux/ramclaim.h>

/* What an open file has claimed: the file's private_data. */
struct ramclaim_file {
	/* In ramclaim_files. */
	struct list_head list;
	/* Held for the length of a claim, so that a file makes one at a time. */
	struct mutex claiming;
	/* Protects the bitmaps in @claimed. */
	struct mutex lock;
	/*
	 * For each pageblock in which the file has claimed pages, or is
	 * claiming some, at the pageblock's first PFN divided by
	 * pageblock_nr_pages: a bitmap of pageblock_nr_pages bits, in which
	 * the bits of the pages that the file has claimed are set. A bit
	 * stays set until the file is released.
	 *
	 * The file holds two references to each claimed page: the one that
	 * the page was allocated with, and a second one, with which
	 * unpoison_memory() refuses a page that got poisoned (retired through
	 * the file, or hit by a memory failure) while the file may map it.
	 */
	struct xarray claimed;
};

/* Every open file; ramclaim_files_lock protects the list. */
static LIST_HEAD(ramclaim_files);
static DEFINE_MUTEX(ramclaim_files_lock);

/*
 * Whether the pageblock at @pfn is all online memory within one zone's span,
 * which is what alloc_contig_range() requires of its caller (compare
 * pfn_range_valid_contig()). The caller must keep memory from going offline,
 * so that this stays true.
 */
static bool ramclaim_pageblock_valid(unsigned long pfn)
{
	struct zone *zone = NULL;
	unsigned long i;

	for (i = pfn; i < pfn + pageblock_nr_pages; i++) {
		struct page *page = pfn_to_online_page(i);

		if (!page)
			return false;
		if (!zone)
			zone = page_zone(page);
		/*
		 * A hole's struct page can name a zone that doesn't span it,
		 * as PFN 0 does on x86.
		 */
		if (page_zone(page) != zone || !zone_spans_pfn(zone, i))
			return false;
	}
	return true;
}

/*
 * Whether @rf's file has claimed every page from @pfn to @last, which must
 * not be below @pfn.
 */
static bool ramclaim_owns(struct ramclaim_file *rf, unsigned long pfn,
			  unsigned long last)
{
	unsigned long block;
	bool owns = true;

	mutex_lock(&rf->lock);
	for (block = pfn / pageblock_nr_pages;
	     owns && block <= last / pageblock_nr_pages; block++) {
		const unsigned long *bitmap = xa_load(&rf->claimed, block);
		/* The range's part of this pageblock, as bits of its bitmap. */
		unsigned long first = 0;
		unsigned long end = pageblock_nr_pages;

		if (block == pfn / pageblock_nr_pages)
			first = pfn % pageblock_nr_pages;
		if (block == last / pageblock_nr_pages)
			end = last % pageblock_nr_pages + 1;
		owns = bitmap && find_next_zero_bit(bitmap, end, first) == end;
	}
	mutex_unlock(&rf->lock);
	return owns;
}

/*
 * Memory for the driver's own records. A request that can't be met fails,
 * rather than set the OOM killer on something.
 */
#define RAMCLAIM_GFP	(GFP_KERNEL_ACCOUNT | __GFP_RETRY_MAYFAIL | __GFP_NOWARN)

/*
 * The bitmap of the pageblock with index @block in @rf->claimed, which gets
 * an empty one if it doesn't have one; an ERR_PTR if memory is short. The
 * caller must hold @rf->claiming.
 */
static unsigned long *ramclaim_bitmap(struct ramclaim_file *rf,
				      unsigned long block)
{
	unsigned long *bitmap = xa_load(&rf->claimed, block);
	int ret;

	if (bitmap)
		return bitmap;
	bitmap = bitmap_zalloc(pageblock_nr_pages, RAMCLAIM_GFP);
	if (!bitmap)
		return ERR_PTR(-ENOMEM);
	ret = xa_insert(&rf->claimed, block, bitmap, RAMCLAIM_GFP);
	if (ret) {
		bitmap_free(bitmap);
		return ERR_PTR(ret);
	}
	return bitmap;
}

/* Claim @range for @rf's file. */
static long ramclaim_claim(struct ramclaim_file *rf,
			   const struct ramclaim_range *range)
{
	unsigned long start = range->pfn;
	unsigned long nr_pages = range->nr_pages;
	/* The first page as a bit of its pageblock's bitmap. */
	unsigned long first = start % pageblock_nr_pages;
	unsigned long block = start / pageblock_nr_pages;
	unsigned long *bitmap = ERR_PTR(-ENXIO);
	unsigned long i;
	int ret;

	/*
	 * A run of pages inside one pageblock, whose numbers (and the number
	 * after the pageblock's last) fit in an unsigned long.
	 */
	if (start != range->pfn || !range->nr_pages ||
	    range->nr_pages > pageblock_nr_pages - first ||
	    start - first + pageblock_nr_pages < start)
		return -EINVAL;

	if (mutex_lock_killable(&rf->claiming))
		return -EINTR;
	/*
	 * A page that waits in a CPU's batch to be put on an LRU list looks
	 * unmovable to alloc_contig_range(), which empties the batches only
	 * after it has looked. This empties them before; a page that gets
	 * into a batch in between still fails the claim.
	 */
	lru_add_drain_all();

	/*
	 * Memory that goes offline may lose its struct pages. The
	 * pageblock's bitmap keeps its memory from going offline (see
	 * ramclaim_memory_notify()), from here until the claim has failed or
	 * the file is released; the lock is only for putting the bitmap
	 * there while none is on its way. An offlining can take forever, and
	 * a task that waits for it can't be killed, hence only a try.
	 */
	if (!try_get_online_mems()) {
		ret = -EBUSY;
		goto out;
	}
	/* alloc_contig_range() isolates the whole pageblock to get its part. */
	if (ramclaim_pageblock_valid(start - first))
		bitmap = ramclaim_bitmap(rf, block);
	put_online_mems();
	if (IS_ERR(bitmap)) {
		ret = PTR_ERR(bitmap);
		goto out;
	}

	/*
	 * The pages' old contents may be anyone's, so nobody gets to see
	 * them. __GFP_RETRY_MAYFAIL, which alloc_contig_range() adds for the
	 * pages that it moves the contents to, keeps the OOM killer out of
	 * that.
	 *
	 * Hugetlb pages stay where they are. While a pageblock is isolated, a
	 * free hugetlb page in it can't be handed out, and a fault on a
	 * mapping that has the page reserved then gets SIGBUS if its pool
	 * doesn't have another. Claims would do that to every pageblock of a
	 * pool in turn.
	 */
	ret = alloc_contig_range(start, start + nr_pages,
				 ACR_FLAGS_MIGRATE_CLEAN | ACR_FLAGS_CLAIM,
				 GFP_KERNEL | __GFP_ZERO | __GFP_NOWARN);
	mutex_lock(&rf->lock);
	if (!ret) {
		for (i = start; i < start + nr_pages; i++)
			get_page(pfn_to_page(i));
		/* Pages that we had claimed were in use, so that claim failed. */
		WARN_ON_ONCE(find_next_bit(bitmap, first + nr_pages, first) <
			     first + nr_pages);
		bitmap_set(bitmap, first, nr_pages);
	} else if (bitmap_empty(bitmap, pageblock_nr_pages)) {
		xa_erase(&rf->claimed, block);
		bitmap_free(bitmap);
	}
	mutex_unlock(&rf->lock);
out:
	mutex_unlock(&rf->claiming);
	return ret;
}

/*
 * Tell user space which pages of the pageblock that @arg names a claim can't
 * have now.
 */
static long ramclaim_unmovable(const struct ramclaim_unmovable *arg)
{
	unsigned long pfn = arg->pfn;
	size_t words = BITS_TO_U64(pageblock_nr_pages);
	unsigned long *unmovable;
	u64 *answer;
	long ret = 0;

	/* A pageblock whose page frame numbers fit in an unsigned long. */
	if (pfn != arg->pfn || !pageblock_aligned(pfn) ||
	    pfn + pageblock_nr_pages < pfn ||
	    arg->bitmap_bytes != words * sizeof(u64))
		return -EINVAL;
	unmovable = bitmap_alloc(pageblock_nr_pages, RAMCLAIM_GFP);
	answer = kmalloc_array(words, sizeof(u64), RAMCLAIM_GFP);
	if (!unmovable || !answer) {
		ret = -ENOMEM;
		goto out;
	}

	/* As before a claim: a page in a CPU's LRU batch looks unmovable. */
	lru_add_drain_all();
	/*
	 * The struct pages are only looked at here, so the lock is enough to
	 * keep them; see ramclaim_claim() for why it is only tried.
	 */
	if (!try_get_online_mems()) {
		ret = -EBUSY;
		goto out;
	}
	if (ramclaim_pageblock_valid(pfn))
		pageblock_unmovable_pages(pfn, unmovable);
	else
		ret = -ENXIO;
	put_online_mems();
	if (ret)
		goto out;

	bitmap_to_arr64(answer, unmovable, pageblock_nr_pages);
	if (copy_to_user(u64_to_user_ptr(arg->bitmap), answer,
			 words * sizeof(u64)))
		ret = -EFAULT;
out:
	kfree(answer);
	bitmap_free(unmovable);
	return ret;
}

/* Retire the page at @pfn, which @rf's file must have claimed. */
static long ramclaim_retire(struct ramclaim_file *rf, u64 pfn)
{
	unsigned long frame = pfn;

	if (frame != pfn || !ramclaim_owns(rf, frame, frame))
		return -ENXIO;
	/* ramclaim_free_pages() leaves a poisoned page allocated. */
	if (hwpoison_retire_page(pfn_to_page(frame)))
		pr_info("retired page frame %#lx for %s (pid %d)\n", frame,
			current->comm, task_pid_nr(current));
	return 0;
}

static long ramclaim_ioctl(struct file *file, unsigned int cmd,
			   unsigned long arg)
{
	struct ramclaim_file *rf = file->private_data;
	struct ramclaim_range range;
	struct ramclaim_unmovable unmovable;
	u64 pfn;

	switch (cmd) {
	case RAMCLAIM_IOC_PAGEBLOCK_PAGES:
		return put_user((u64)pageblock_nr_pages, (u64 __user *)arg);
	case RAMCLAIM_IOC_CLAIM:
		if (!(file->f_mode & FMODE_WRITE))
			return -EBADF;
		if (copy_from_user(&range, (void __user *)arg, sizeof(range)))
			return -EFAULT;
		return ramclaim_claim(rf, &range);
	case RAMCLAIM_IOC_RETIRE:
		if (!(file->f_mode & FMODE_WRITE))
			return -EBADF;
		if (get_user(pfn, (u64 __user *)arg))
			return -EFAULT;
		return ramclaim_retire(rf, pfn);
	case RAMCLAIM_IOC_UNMOVABLE:
		if (copy_from_user(&unmovable, (void __user *)arg,
				   sizeof(unmovable)))
			return -EFAULT;
		return ramclaim_unmovable(&unmovable);
	default:
		return -ENOTTY;
	}
}

/*
 * Map pages that the file has claimed; the offset into the file is the pages'
 * physical address.
 */
static int ramclaim_mmap(struct file *file, struct vm_area_struct *vma)
{
	unsigned long pfn = vma->vm_pgoff;
	unsigned long nr_pages = vma_pages(vma);
	unsigned long last;

	/*
	 * Writes to a private mapping would go to copies of the pages. (A
	 * shared mapping of a file that isn't open for writing has only
	 * VM_MAYSHARE.)
	 */
	if (!(vma->vm_flags & VM_MAYSHARE))
		return -EINVAL;
	if (check_add_overflow(pfn, nr_pages - 1, &last))
		return -EINVAL;
	if (!ramclaim_owns(file->private_data, pfn, last))
		return -ENXIO;

	/*
	 * remap_pfn_range() makes the mapping VM_PFNMAP and VM_IO, which keeps
	 * GUP away from the pages, and so whatever pins its buffer's pages or
	 * reads another task's memory (direct I/O, ptrace, /proc/PID/mem). A
	 * child of fork() doesn't get the mapping either.
	 */
	vm_flags_set(vma, VM_DONTCOPY);
	return remap_pfn_range(vma, vma->vm_start, pfn, nr_pages << PAGE_SHIFT,
			       vma->vm_page_prot);
}

static int ramclaim_open(struct inode *inode, struct file *file)
{
	struct ramclaim_file *rf;

	if (!capable(CAP_SYS_ADMIN))
		return -EPERM;
	rf = kmalloc(sizeof(*rf), RAMCLAIM_GFP);
	if (!rf)
		return -ENOMEM;
	mutex_init(&rf->claiming);
	mutex_init(&rf->lock);
	xa_init_flags(&rf->claimed, XA_FLAGS_ACCOUNT);
	mutex_lock(&ramclaim_files_lock);
	list_add(&rf->list, &ramclaim_files);
	mutex_unlock(&ramclaim_files_lock);
	file->private_data = rf;
	return nonseekable_open(inode, file);
}

/*
 * Free the pages that a file claimed in the pageblock that starts at @pfn:
 * those whose bits are set in @bitmap. A poisoned page isn't freed: one that
 * the file retired, or that a memory failure hit meanwhile. It keeps the
 * reference it was allocated with, as a soft-offlined page does, so nothing
 * gets it again.
 */
static void ramclaim_free_pages(unsigned long pfn, const unsigned long *bitmap)
{
	unsigned long bit;

	for_each_set_bit(bit, bitmap, pageblock_nr_pages) {
		struct page *page = pfn_to_page(pfn + bit);
		/*
		 * Looked at while the file's second reference still keeps
		 * unpoison_memory() from changing it.
		 */
		bool poisoned = PageHWPoison(page);

		put_page(page);
		/*
		 * Whatever looks at pages by PFN (compaction, DAMON) may hold
		 * a reference for a moment; the page is then freed with that
		 * reference.
		 */
		if (!poisoned)
			__free_page(page);
	}
}

/*
 * Each mapping holds a reference to the file, so by now nothing maps the
 * pages.
 */
static int ramclaim_release(struct inode *inode, struct file *file)
{
	struct ramclaim_file *rf = file->private_data;
	unsigned long block;
	unsigned long *bitmap;

	xa_for_each(&rf->claimed, block, bitmap) {
		ramclaim_free_pages(block * pageblock_nr_pages, bitmap);
		/*
		 * Only now may the pageblock's memory go offline: its struct
		 * pages aren't looked at any more.
		 */
		xa_erase(&rf->claimed, block);
		bitmap_free(bitmap);
		cond_resched();
	}
	mutex_lock(&ramclaim_files_lock);
	list_del(&rf->list);
	mutex_unlock(&ramclaim_files_lock);
	xa_destroy(&rf->claimed);
	mutex_destroy(&rf->claiming);
	mutex_destroy(&rf->lock);
	kfree(rf);
	return 0;
}

static const struct file_operations ramclaim_fops = {
	.owner		= THIS_MODULE,
	.open		= ramclaim_open,
	.release	= ramclaim_release,
	.unlocked_ioctl	= ramclaim_ioctl,
	.compat_ioctl	= compat_ptr_ioctl,
	.mmap		= ramclaim_mmap,
};

static struct miscdevice ramclaim_device = {
	.minor	= MISC_DYNAMIC_MINOR,
	.name	= "ramclaim",
	.fops	= &ramclaim_fops,
	.mode	= 0600,
};

/*
 * Refuse the offlining of memory in which an open file has claimed pages, or
 * is claiming some: offlining passes over a poisoned page, and in
 * ZONE_MOVABLE it waits for the others for as long as they are claimed. The
 * driver counts on this to look at the struct pages of what it has claimed.
 */
static int ramclaim_memory_notify(struct notifier_block *nb,
				  unsigned long action, void *arg)
{
	const struct memory_notify *mn = arg;
	struct ramclaim_file *rf;
	unsigned long last;
	bool claimed = false;

	if (action != MEM_GOING_OFFLINE)
		return NOTIFY_OK;
	last = (mn->start_pfn + mn->nr_pages - 1) / pageblock_nr_pages;
	mutex_lock(&ramclaim_files_lock);
	list_for_each_entry(rf, &ramclaim_files, list) {
		unsigned long index = mn->start_pfn / pageblock_nr_pages;

		/* A bitmap is there from before a claim is tried. */
		if (xa_find(&rf->claimed, &index, last, XA_PRESENT)) {
			claimed = true;
			break;
		}
	}
	mutex_unlock(&ramclaim_files_lock);
	return claimed ? notifier_from_errno(-EBUSY) : NOTIFY_OK;
}

static struct notifier_block ramclaim_memory_nb = {
	.notifier_call = ramclaim_memory_notify,
};

static int __init ramclaim_init(void)
{
	int ret = register_memory_notifier(&ramclaim_memory_nb);

	if (ret)
		return ret;
	ret = misc_register(&ramclaim_device);
	if (ret)
		unregister_memory_notifier(&ramclaim_memory_nb);
	return ret;
}
module_init(ramclaim_init);

static void __exit ramclaim_exit(void)
{
	misc_deregister(&ramclaim_device);
	unregister_memory_notifier(&ramclaim_memory_nb);
}
module_exit(ramclaim_exit);

MODULE_DESCRIPTION("Claim RAM by frame number");
MODULE_LICENSE("GPL");
