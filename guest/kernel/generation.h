// Linux 6.12.121 fs/fuse/file.c. Private test ABI with src/hvf/Generation.zig.
// Only the paired Wisp guest may interpret bit 31 on a buffered OPEN.
#include <linux/io.h>

#define WISP_TRACKED BIT(31)

struct wisp_page {
	u64 generation;
	u64 lease;
	u64 max_age_ns;
};

static const struct wisp_page *wisp_page;

static int __init wisp_map(void)
{
	wisp_page = ioremap_cache(0x30000000, PAGE_SIZE);
	return 0;
}
late_initcall(wisp_map);

static u64 wisp_lease(void)
{
	return wisp_page ? smp_load_acquire(&wisp_page->lease) : 0;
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

	if (!(ff->wisp_lease & 1) || ff->wisp_lease != wisp_lease())
		return -EACCES;
	before = smp_load_acquire(&wisp_page->generation);
	/* Age from the start of validation. A hit never renews the interval. */
	now = ktime_get_ns();
	limit = READ_ONCE(wisp_page->max_age_ns);
	validate = !before || before != READ_ONCE(ff->wisp_generation) ||
		   now - READ_ONCE(ff->wisp_checked_ns) >= limit;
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
