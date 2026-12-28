# Linux 7.4 mm/filemap.c:filemap_read, after flush_dcache_folio.
2904c\
			/* The referenced folio is contiguous in the ARM64 direct map.\
			 * Keep lib/iov_iter.c:copy_page_to_iter for other iterators\
			 * and its retry behavior after a partial user copy.\
			 */\
			if (IS_ENABLED(CONFIG_ARM64) && !IS_ENABLED(CONFIG_HIGHMEM) &&\
			    iter_is_ubuf(iter) && bytes > PAGE_SIZE &&\
			    offset < fsize && bytes <= fsize - offset) {\
				copied = copy_to_iter(folio_address(folio) + offset,\
						      bytes, iter);\
				if (unlikely(copied && copied < bytes))\
					copied += copy_folio_to_iter(folio, offset + copied,\
								     bytes - copied, iter);\
			} else {\
				copied = copy_folio_to_iter(folio, offset, bytes, iter);\
			}
