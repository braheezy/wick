/* Linux 6.12.121 fs/fuse/file.c, included immediately before fuse_direct_io.
 * Test only. One synchronous caller owns at most two pinned chunks, with
 * exactly one request outstanding. No lookahead data enters the guest.
 */
static void wisp_read_done(struct fuse_mount *fm, struct fuse_args *args, int err)
{
	struct fuse_io_args *ia = container_of(args, struct fuse_io_args, ap.args);
	struct fuse_io_priv *io = ia->io;

	io->err = err;
	complete(io->done);
}

static int wisp_submit(struct fuse_io_args *ia, loff_t pos, size_t len)
{
	struct file *file = ia->io->iocb->ki_filp;
	struct fuse_file *ff = file->private_data;

	fuse_read_args_fill(ia, file, pos, len, FUSE_READ);
	ia->read.in.read_flags |= FUSE_READ_LOCKOWNER;
	ia->read.in.lock_owner = fuse_lock_owner_id(ff->fm->fc, current->files);
	ia->ap.args.end = wisp_read_done;
	return fuse_simple_background(ff->fm, &ia->ap.args, GFP_KERNEL);
}

/* As in fuse_async_req_send, a submission error has no pending callback.
 * Always drain accepted work before returning the stack completion.
 */
static ssize_t wisp_finish(struct fuse_io_args *ia, int err)
{
	struct fuse_io_priv *io = ia->io;
	size_t size;

	if (!err) {
		wait_for_completion(io->done);
		err = io->err;
	}
	io->done = NULL;
	if (err)
		return err;
	size = ia->ap.args.out_args[0].size;
	if (size > ia->read.in.size)
		return -EIO;
	return size;
}

/* Use a private iterator. Only commit the second advance after a full
 * first read. FOLL_NOFAULT avoids faulting in unused destinations
 * (lib/iov_iter.c:iov_iter_extract_user_pages).
 */
static struct fuse_io_args *wisp_prepare(struct fuse_io_priv *io,
					struct iov_iter *iter, size_t len,
					unsigned int pages)
{
	struct iov_iter copy = *iter;
	struct fuse_io_args *next = fuse_io_alloc(io, pages);
	size_t bytes = len;

	if (!next)
		return NULL;
	copy.nofault = true;
	if (fuse_get_user_pages(&next->ap, &copy, &bytes, 0, pages, true) ||
	    bytes != len) {
		fuse_release_user_pages(&next->ap, 0, false);
		fuse_io_free(next);
		return NULL;
	}
	return next;
}

/* Return the final slot to fuse_direct_io for normal release. Its usual
 * revert consumes only the successful prefix, even on second-half error.
 */
static ssize_t wisp_pair(struct fuse_io_args **slot, struct iov_iter *iter,
			 loff_t pos, size_t *bytes, unsigned int pages)
{
	DECLARE_COMPLETION_ONSTACK(done);
	struct fuse_io_args *first = *slot, *next;
	struct fuse_io_priv *io = first->io;
	ssize_t len = *bytes, result;
	int err;

	io->done = &done;
	err = wisp_submit(first, pos, len);
	next = err ? NULL : wisp_prepare(io, iter, len, pages);
	result = wisp_finish(first, err);
	if (!next)
		return result;
	if (result != len) {
		fuse_release_user_pages(&next->ap, 0, false);
		fuse_io_free(next);
		return result;
	}

	iov_iter_advance(iter, len);
	*bytes += len;
	*slot = next;
	reinit_completion(&done);
	io->done = &done;
	err = fatal_signal_pending(current) ? -EINTR : wisp_submit(next, pos + len, len);
	fuse_release_user_pages(&first->ap, len, true);
	fuse_io_free(first);
	result = wisp_finish(next, err);
	if (result == len)
		pr_info_once("wisp: paired direct read %zd\n", len);
	return result < 0 ? len : len + result;
}
