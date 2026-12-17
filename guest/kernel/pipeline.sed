1580a\
#include "pipeline.h"
1647c\
			if (fopen_direct_io && !cuse && !io->async &&\
			    is_sync_kiocb(io->iocb) && iter_is_ubuf(iter) &&\
			    fc->use_pages_for_kvec_io && nbytes &&\
			    nbytes == (size_t)max_pages * PAGE_SIZE &&\
			    count >= 2 * nbytes &&\
			    !(iov_iter_alignment(iter) & (PAGE_SIZE - 1)))\
				nres = wisp_pair(&ia, iter, pos, &nbytes, max_pages);\
			else\
				nres = fuse_send_read(ia, pos, nbytes, owner);
