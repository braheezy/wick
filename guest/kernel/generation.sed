24a\
#include "generation.h"
169a\
			if (ff->open_flags & WISP_TRACKED)\
				ff->wisp_lease = wisp_lease(ff);
1168a\
	struct fuse_file *ff = iocb->ki_filp->private_data;\
\
	if ((ff->open_flags \& (WISP_MANAGED | WISP_BALANCED)) && (!fc->auto_inval_data || !wisp_page))\
		return -EIO;\
	if (fc->auto_inval_data && wisp_page && (ff->open_flags \& WISP_TRACKED))\
		return wisp_read(iocb, to);
1934s/ff->open_flags \& FOPEN_DIRECT_IO/(ff->open_flags \& FOPEN_DIRECT_IO) || ff->fm->fc->auto_inval_data/
2454a\
\
	/* A resident PTE bypasses read validation and grant checks. */\
	if (fc->auto_inval_data && !(ff->open_flags \& FOPEN_DIRECT_IO))\
		return -ENODEV;
