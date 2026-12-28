// Linux 6.12.121 fs/fuse/file.c. Private test ABI with src/wick/host/Generation.zig.
// Only the paired Wisp guest may interpret these private flags on a buffered OPEN.
#include <linux/io.h>

#define WISP_TRACKED BIT(31)
#define WISP_MANAGED BIT(30)
#define WISP_BALANCED BIT(29)

static ssize_t fuse_direct_read_iter(struct kiocb *iocb, struct iov_iter *to);

struct wisp_page {
	u64 generation;
	u64 lease;
	u64 max_age_ns;
	u64 completed_polls;
	u64 demand;
	u64 buckets[1024];
	u64 mount_leases[256];
};

static_assert(offsetof(struct wisp_page, buckets) == 40);
static_assert(sizeof(struct wisp_page) <= SZ_16K);

static const struct wisp_page *wisp_page;
static void __iomem *wisp_validate;

static int __init wisp_map(void)
{
	wisp_page = ioremap_cache(0x30000000, sizeof(*wisp_page));
	/* Private Wisp ABI. An aligned 32-bit read requests one check. */
	wisp_validate = ioremap(0x30004000, PAGE_SIZE);
	return 0;
}
late_initcall(wisp_map);

static u64 wisp_lease(struct fuse_file *ff)
{
	/* Export.Table assigns node ID bits 54..61 to the mount slot.
	 * Demand mode 2 uses independently revocable mount leases. */
	if (wisp_page && READ_ONCE(wisp_page->demand) == 2)
		return smp_load_acquire(&wisp_page->mount_leases[(ff->fh >> 54) & 255]);
	return wisp_page ? smp_load_acquire(&wisp_page->lease) : 0;
}

// The first completion may belong to a poll already running at entry.
// Wait for another completed poll or fall back to synchronous GETATTR.
// Zero selects the original asynchronous control.
static bool wisp_observed(u64 start)
{
	u64 entry = smp_load_acquire(&wisp_page->completed_polls);
	unsigned int i;

	if (READ_ONCE(wisp_page->demand))
		return wisp_validate && readl(wisp_validate) == 1;
	if (!entry)
		return true;
	for (i = 0; i < 128; i++) {
		u64 current_poll = smp_load_acquire(&wisp_page->completed_polls);

		if (current_poll - entry >= 2)
			return true;
		if (ktime_get_ns() - start >= 3000)
			break;
		cpu_relax();
	}
	return false;
}

/*
 * Cooperative host writers publish after the last store, before signalling
 * completion. Overlapping reads may see either version. A later read must
 * discard even clean, same-size pages with unchanged host timestamps.
 * fuse_alloc_inode zeroes the private epoch. Serialize misses across opens
 * and wait for locked readahead folios before publishing the new epoch.
 */
static bool wisp_expired(struct fuse_inode *fi, u64 epoch, bool balanced)
{
	return smp_load_acquire(&fi->wisp_epoch) != epoch ||
	       (balanced && ktime_get_ns() >= smp_load_acquire(&fi->wisp_until_ns));
}

/* Linux 6.12.121 fuse_file_open stores the FUSE node ID in ff->nodeid.
 * Aliases in the fixed table invalidate together. Global zero still
 * disables all buckets. Managed publishers always cover the whole tree. */
static u64 wisp_epoch(struct fuse_file *ff)
{
	u64 generation = smp_load_acquire(&wisp_page->generation);
	unsigned int bucket = ff->nodeid % ARRAY_SIZE(wisp_page->buckets);

	if (!generation || !(ff->open_flags & WISP_BALANCED))
		return generation;
	return smp_load_acquire(&wisp_page->buckets[bucket]);
}

static ssize_t wisp_epoch_read(struct kiocb *iocb, struct iov_iter *to)
{
	struct file *file = iocb->ki_filp;
	struct fuse_file *ff = file->private_data;
	struct inode *inode = file_inode(file);
	struct fuse_inode *fi = get_fuse_inode(inode);
	bool balanced = ff->open_flags & WISP_BALANCED;
	u64 epoch, now = balanced ? ktime_get_ns() : 0;
	int err = 0;

	/* Small transfers and uncertain observations bypass all cached data.
	 * Large reads amortize the trap. Even an invisible mapped writer must
	 * eventually be observed, so hits never advance the inode deadline. */
	if (balanced && (iov_iter_count(to) <= SZ_64K ||
			 i_size_read(inode) <= SZ_64K || !wisp_observed(now)))
		return fuse_direct_read_iter(iocb, to);
	epoch = wisp_epoch(ff);
	if (!epoch)
		return balanced ? fuse_direct_read_iter(iocb, to) : -ESTALE;
	if (wisp_expired(fi, epoch, balanced)) {
		inode_lock(inode);
		epoch = wisp_epoch(ff);
		if (!epoch) {
			err = -ESTALE;
		} else if (wisp_expired(fi, epoch, balanced)) {
			fuse_invalidate_attr(inode);
			err = fuse_update_attributes(inode, file, STATX_SIZE);
			if (!err)
				err = invalidate_inode_pages2(inode->i_mapping);
			if (!err) {
				if (balanced) {
					WRITE_ONCE(ff->wisp_checked_ns, now);
					smp_store_release(&fi->wisp_until_ns, now + NSEC_PER_SEC);
				}
				smp_store_release(&fi->wisp_epoch, epoch);
			}
		}
		inode_unlock(inode);
		if (ff->wisp_lease != wisp_lease(ff))
			return -EACCES;
		if (err)
			return balanced ? fuse_direct_read_iter(iocb, to) : err;
	}
	if (balanced && now - READ_ONCE(ff->wisp_checked_ns) >= NSEC_PER_MSEC) {
		err = fuse_update_attributes(inode, file, STATX_SIZE);
		if (err)
			return err;
		WRITE_ONCE(ff->wisp_checked_ns, now);
	}
	return generic_file_read_iter(iocb, to);
}

// An open file starts unvalidated. A racing change leaves the next
// read on the normal attribute path. Do not replay a completed read.
static ssize_t wisp_read(struct kiocb *iocb, struct iov_iter *to)
{
	struct fuse_file *ff = iocb->ki_filp->private_data;
	struct inode *inode = file_inode(iocb->ki_filp);
	u64 before, now, limit;
	bool validate;
	ssize_t n;

	if (!(ff->wisp_lease & 1) || ff->wisp_lease != wisp_lease(ff))
		return -EACCES;
	if (ff->open_flags & (WISP_MANAGED | WISP_BALANCED))
		return wisp_epoch_read(iocb, to);
	/* Age from the start of validation. A hit never renews the interval. */
	now = ktime_get_ns();
	limit = READ_ONCE(wisp_page->max_age_ns);
	validate = now - READ_ONCE(ff->wisp_checked_ns) >= limit ||
		   !wisp_observed(now);
	before = smp_load_acquire(&wisp_page->generation);
	validate = validate || !before || before != READ_ONCE(ff->wisp_generation);
	if (validate) {
		int err = fuse_update_attributes(inode, iocb->ki_filp, STATX_SIZE);

		if (err)
			return err;
	}
	n = generic_file_read_iter(iocb, to);
	if (validate && n >= 0 &&
	    before == smp_load_acquire(&wisp_page->generation)) {
		WRITE_ONCE(ff->wisp_checked_ns, now);
		WRITE_ONCE(ff->wisp_generation, before);
	}
	return n;
}
