24a\
#include "generation.h"
160a\
			if (ff->open_flags & WISP_TRACKED)\
				ff->wisp_lease = wisp_lease();
1063a\
	struct fuse_file *ff = iocb->ki_filp->private_data;\
\
	if (fc->auto_inval_data && wisp_page && (ff->open_flags \& WISP_TRACKED))\
		return wisp_read(iocb, to);
