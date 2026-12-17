324s/old_mtime;/old_mtime, old_ctime;/
351a\
	old_ctime = inode_get_ctime(inode);
378,382c\
			/* A host writer can restore mtime after a same-size edit. */\
			if (!timespec64_equal(\&old_mtime, \&new_mtime) ||\
			    old_ctime.tv_sec != attr->ctime ||\
			    old_ctime.tv_nsec != attr->ctimensec)
