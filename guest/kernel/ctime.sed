354s/old_mtime;/old_mtime, old_ctime;/
381a\
	old_ctime = inode_get_ctime(inode);
412,416c\
			/* A host writer can restore mtime after a same-size edit. */\
			if (!timespec64_equal(\&old_mtime, \&new_mtime) ||\
			    old_ctime.tv_sec != attr->ctime ||\
			    old_ctime.tv_nsec != attr->ctimensec)
