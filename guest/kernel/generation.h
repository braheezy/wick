// Linux 7.4 fs/fuse/file.c. Private ABI with src/wick/host/Generation.zig.
// Only the paired Wisp guest may interpret these private flags on a buffered OPEN.
#include <linux/io.h>

#define WISP_TRACKED BIT(31)
#define WISP_MANAGED BIT(30)
#define WISP_BALANCED BIT(29)
#define WISP_ADAPTIVE BIT(28)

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

/* Linux 7.4 fuse_file_open stores the FUSE node ID in ff->nodeid.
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

/* Private request paired with src/wisp/virtio/fs.zig. Linux 7.4
 * fs/fuse/virtio_fs.c:sg_init_fuse_folios and dev.c:request_wait_answer.
 * Read-only guest buffers stay locked and referenced until completion. */
#define WISP_COMPARE 0x57530001
#define WISP_BATCH 128

static bool wisp_compare_batch(struct file *file, pgoff_t *index, pgoff_t end)
{
	struct fuse_file *ff = file->private_data;
	struct fuse_read_in in = { .fh = ff->fh, .offset = *index << PAGE_SHIFT };
	struct fuse_args_pages ap = {};
	struct fuse_args *args = &ap.args;
	u64 answer = 0;
	bool ok = false;
	int err;

	ap.folios = fuse_folios_alloc(WISP_BATCH, GFP_NOFS, &ap.descs);
	if (!ap.folios)
		return false;
	while (ap.num_folios < WISP_BATCH && *index < end) {
		struct folio *f = filemap_get_folio(file->f_mapping, *index);

		if (IS_ERR(f))
			goto out;
		if (!folio_trylock(f)) {
			folio_put(f);
			goto out;
		}
		ap.folios[ap.num_folios++] = f;
		if (folio_mapping(f) != file->f_mapping || f->index != *index ||
		    !folio_test_uptodate(f) || folio_test_dirty(f) ||
		    folio_test_writeback(f) || folio_size(f) > SZ_128K ||
		    folio_nr_pages(f) > end - *index)
			goto out;
		ap.descs[ap.num_folios - 1].offset = 0;
		ap.descs[ap.num_folios - 1].length = folio_size(f);
		in.size += folio_size(f);
		*index += folio_nr_pages(f);
	}
	args->opcode = WISP_COMPARE;
	args->nodeid = ff->nodeid;
	args->in_pages = true;
	args->in_numargs = 2;
	args->in_args[0].size = sizeof(in);
	args->in_args[0].value = &in;
	args->in_args[1].size = in.size;
	args->out_numargs = 1;
	args->out_args[0].size = sizeof(answer);
	args->out_args[0].value = &answer;
	err = fuse_simple_request(ff->fm, args);
	ok = !err && answer == 0x574953504f4bULL;
out:
	while (ap.num_folios) {
		struct folio *f = ap.folios[--ap.num_folios];

		folio_unlock(f);
		folio_put(f);
	}
	kfree(ap.folios);
	return ok;
}

/* A 64-bit mask covers 1 GiB in 16 MiB windows. Unknown layouts fail
 * closed. The inode deadline covers all windows regardless of access. */
static u64 wisp_window_mask(loff_t pos, size_t count)
{
	if (pos < 0 || pos >= SZ_1G || !count || count > SZ_1G - pos)
		return ~0ULL;
	return GENMASK_ULL((pos + count - 1) >> 24, pos >> 24);
}

/*
 * Linux 7.4 mm/filemap.c:filemap_read updates f_ra.prev_pos to the end
 * of the last transfer. This is only a hint. It may be stale or shared
 * across readers. It can add work, never omit a required comparison.
 * Only expand at a sequential boundary within the current deadline.
 */
static u64 wisp_expand(struct file *file, loff_t pos, u64 pending, u64 needed)
{
	unsigned int first, count = 4;

	if (!needed || pos <= 0 || pos >= SZ_1G ||
	    READ_ONCE(file->f_ra.prev_pos) != pos)
		return needed;
	first = __ffs64(needed);
	if (!first || (pending & BIT_ULL(first - 1)))
		return needed;
	if (first >= 4 && !(pending & GENMASK_ULL(first - 1, first - 4)))
		count = 16;
	return needed | (pending & GENMASK_ULL(min(first + count - 1, 63U), first));
}

static bool wisp_windows(struct file *file, u64 epoch, u64 mask)
{
	struct inode *inode = file_inode(file);
	struct fuse_file *ff = file->private_data;
	loff_t size = i_size_read(inode);
	unsigned int batches = 0;

	if (size < SZ_1M || size > SZ_1G || !IS_ALIGNED(size, PAGE_SIZE) ||
	    READ_ONCE(file->f_mapping->nrpages) != (size >> PAGE_SHIFT))
		return false;
	while (mask) {
		int bit = __ffs64(mask);
		pgoff_t index = (pgoff_t)bit * (SZ_16M >> PAGE_SHIFT);
		pgoff_t end = min_t(pgoff_t, size >> PAGE_SHIFT,
				     index + (SZ_16M >> PAGE_SHIFT));

		mask &= mask - 1;
		if (index >= end)
			return false;
		while (index < end) {
			if (++batches > 2048 || fatal_signal_pending(current) ||
			    wisp_lease(ff) != ff->wisp_lease ||
			    !wisp_compare_batch(file, &index, end))
				return false;
			cond_resched();
		}
	}
	return i_size_read(inode) == size &&
	       READ_ONCE(file->f_mapping->nrpages) == (size >> PAGE_SHIFT) &&
	       wisp_epoch(ff) == epoch && wisp_lease(ff) == ff->wisp_lease;
}

/* Called under inode_lock. A generation change always invalidates the
 * entire mapping. Only a timeout on an unchanged generation can retain
 * pages. Publish the remaining mask before allowing any hits on a new
 * deadline. Checking more windows never renews that deadline. */
static int wisp_refresh(struct kiocb *iocb, u64 request, u64 now)
{
	struct file *file = iocb->ki_filp;
	struct fuse_file *ff = file->private_data;
	struct inode *inode = file_inode(file);
	struct fuse_inode *fi = get_fuse_inode(inode);
	bool balanced = ff->open_flags & WISP_BALANCED;
	u64 epoch = wisp_epoch(ff);
	bool expired = wisp_expired(fi, epoch, balanced);
	u64 pending = READ_ONCE(fi->wisp_pending);
	int err;

	if (!epoch)
		return -ESTALE;
	if (ff->wisp_lease != wisp_lease(ff))
		return -EACCES;
	if (expired) {
		loff_t size;

		fuse_invalidate_attr(inode);
		err = fuse_update_attributes(inode, file, STATX_SIZE);
		if (err)
			return err;
		size = i_size_read(inode);
		if (!balanced || !(ff->open_flags & WISP_ADAPTIVE) ||
		    READ_ONCE(fi->wisp_epoch) != epoch || size < SZ_1M ||
		    size > SZ_1G || !IS_ALIGNED(size, PAGE_SIZE))
			goto refill;
		pending = GENMASK_ULL((size - 1) >> 24, 0);
	}
	if (pending & request) {
		u64 needed = pending & request;

		if (!expired)
			needed = wisp_expand(file, iocb->ki_pos, pending, needed);
		if (!wisp_windows(file, epoch, needed))
			goto refill;
		pending &= ~needed;
	}
	goto publish;

refill:
	err = invalidate_inode_pages2(inode->i_mapping);
	if (err)
		return err;
	pending = 0;
publish:
	if (ff->wisp_lease != wisp_lease(ff))
		return -EACCES;
	smp_store_release(&fi->wisp_pending, pending);
	if (balanced && expired) {
		WRITE_ONCE(ff->wisp_checked_ns, now);
		smp_store_release(&fi->wisp_until_ns, now + NSEC_PER_SEC);
	}
	smp_store_release(&fi->wisp_epoch, epoch);
	return 0;
}

static ssize_t wisp_epoch_read(struct kiocb *iocb, struct iov_iter *to)
{
	struct file *file = iocb->ki_filp;
	struct fuse_file *ff = file->private_data;
	struct inode *inode = file_inode(file);
	struct fuse_inode *fi = get_fuse_inode(inode);
	u64 request = wisp_window_mask(iocb->ki_pos, iov_iter_count(to));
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
	if (wisp_expired(fi, epoch, balanced) ||
	    (balanced && (smp_load_acquire(&fi->wisp_pending) & request))) {
		inode_lock(inode);
		err = wisp_refresh(iocb, request, now);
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
	if (ff->wisp_lease != wisp_lease(ff))
		return -EACCES;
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
