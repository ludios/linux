How file data moves between user buffers, the page cache, ordered extents and disk in btrfs, and who must undo what when a step fails; read it before touching inode.c, file.c, extent_io.c, subpage.c, compression.c, ordered-data.c, extent_map.c, direct-io.c, reflink.c, defrag.c or bio.c.

"Block" below means `fs_info->sectorsize`, "OE" an ordered extent, "em" an extent map. Range ends are inclusive in the extent-io tree, `btrfs_run_delalloc_range()`, `btrfs_replace_file_extents()` and `btrfs_drop_extent_map_range()`, and exclusive in `btrfs_drop_extents()`.

## The state of one dirty block

Between the write and the commit, five places describe a block and must agree: the folio (dirty, writeback, block bitmaps), `inode->io_tree` (extent bits), `inode->ordered_tree`, `inode->extent_tree` (ems) and the reservations.

- A dirty block is covered by `EXTENT_DELALLOC` or by an OE that waits for that block's submission, never by both and never by neither: a dirty block with neither would be written with no space, no checksum and no file extent item. The one exception, a folio dirtied without a reservation, is what the COW fixup is for (see "Folio state").
- `btrfs_set_extent_delalloc()` needs block-aligned ranges, the extent range lock, and a data and metadata reservation. If the range has old delalloc, use `btrfs_reset_extent_delalloc()` (95ee2231896d): it looks for holes (`EXTENT_DELALLOC_NEW`), which can fail, before it clears anything.

| Bit | Meaning | Ends |
|---|---|---|
| `EXTENT_DELALLOC` | dirty, reserved, no OE yet | when the OE exists, or on invalidation |
| `EXTENT_DELALLOC_NEW` | writes over a hole or past EOF, so `i_blocks` must grow; `new_delalloc_bytes` shows it in stat until then | OE completion (`EXTENT_ADD_INODE_BYTES`), for buffered COW |
| `EXTENT_NORESERVE` | no data space reserved, because NOCOW was possible at write time | cleared along with DELALLOC, and by `fallback_to_cow()` |
| `EXTENT_QGROUP_RESERVED` | qgroup data reserved; released or freed only through the changeset of this bit, so a double free does nothing | OE creation, or `btrfs_qgroup_free_data()` |
| `EXTENT_DEFRAG` | forces COW in `should_nocow()` | OE completion; 7.3: not for a NOCOW OE (e0dfaebb8f4a) |

- Which counter moves when, and which function undoes which state, is in "Btrfs space, block groups and delayed refs.md" ("Life of a data byte", "Accounting through extent bits", "Per-inode delalloc reserve").
- Call `btrfs_delalloc_release_extents()` exactly once for each reservation, on success and on failure, with the length that is reserved at that moment (`btrfs_delalloc_shrink_extents()` changes it).
- `btrfs_alloc_ordered_extent()` moves the qgroup reservation of a COW write into `ordered->qgroup_rsv` (`btrfs_qgroup_release_data()`), and frees that of NOCOW and PREALLOC at once.

## Buffered write and page_mkwrite

`btrfs_buffered_write()` holds the inode lock exclusively and calls `copy_one_range()` for one folio at a time:

- Order: fault in the source, reserve, get and lock the folio (reading it if the write isn't block-aligned), lock the extent range, copy with page faults off, `btrfs_dirty_folio()`, unlock the range, `btrfs_delalloc_release_extents()`. Reserve before locking the folio, because making space can write back that same folio.
- After `btrfs_read_folio()` the folio was unlocked: check `folio->mapping` and the private data again.
- When `lock_and_cleanup_extent()` finds an OE: drop the range lock, folio lock and folio reference, wait, start over; with nowait, return -EAGAIN.
- After a short copy into a folio that isn't uptodate, nothing counts as copied and the caller retries. Otherwise keep the blocks that were touched and shrink the reservation to them.
- `reserve_space()`: if data space or quota is missing, `btrfs_check_nocow_lock()` may allow a write with only metadata reserved, marked `EXTENT_NORESERVE`. It holds the write side of `root->snapshot_lock`: call `btrfs_check_nocow_unlock()` after the delalloc bits are set, and on every other exit.
- A nowait write gets -EAGAIN unless the inode has NODATACOW or PREALLOC (`btrfs_write_check()`). A buffered one makes the NOCOW check only if data space or quota is missing, a direct one always. `copy_one_range()` calls `prepare_one_folio()` without nowait in both versions, so it can block (fixed upstream by 31ac0b8de66b).
- `btrfs_page_mkwrite()` has the same steps for a whole folio, under `sb_start_pagefault()` and shared `i_mmap_lock`. It waits for writeback under the folio lock, dirties only the blocks up to EOF, gives back the reservation for the others, and zeroes them. Without the inode lock it must check mapping and `i_size` after locking the folio.
- It must prepare every block of the folio up to EOF, not only the page that faulted: `finish_fault()` in mm/memory.c can map the whole folio writable (19773df031bcc), so nothing would tell btrfs of writes to the other pages. The price in 7.3, whose data folios are large: one write uses up the preallocated space of the whole folio. With `fallocate()`, a full filesystem and writeback in between, later writes to other pages of the folio get SIGBUS, which can't happen in 6.18 (unfixed upstream as of 2026-12-25; a fix needs a change in mm as well).
- `btrfs_truncate_block()`, `defrag_one_range()` and `copy_inline_to_page()` (reflink) repeat the pattern. A fix to one of these five functions often applies to the others.

## Folio state

`struct btrfs_folio_state` hangs on `folio->private` if `btrfs_is_subpage()`: block size below folio size, so for every large folio on x86. Otherwise the folio's own flags are the state, and private is only a mark. `set_folio_extent_mapped()` attaches it, under the folio lock. A clean folio can lose it and stay in the cache, because reclaim, partial invalidation and folio splits call `btrfs_release_folio()`: whoever dirties a cached folio must put it back. 7.3's `btrfs_data_dirty_folio()` doesn't: a large folio oopses, a small one is never written (unfixed upstream as of 2026-12-25).

- Bitmaps in 6.18: uptodate, dirty, writeback, ordered, checked, locked. In 7.3: uptodate, dirty, writeback, fixup (0e7fff6ecaea, 115421e29b84 and 4927b141877c removed the others).
- `btrfs_folio_*()` helpers take a range that must lie in the folio; the `clamp` versions cut it. A test on a range is true only if all its blocks have the bit.
- `nr_locked` counts blocks that writeback has locked. `btrfs_folio_end_lock()` and `btrfs_folio_end_lock_bitmap()` subtract, and unlock the folio at zero; if the count is already zero they just unlock. Never call `folio_unlock()` on a folio whose blocks async compression may hold, and never touch a folio after giving up your last blocks.
- The writeback flag is set with the first block and cleared with the last. A folio can be partly under writeback and partly dirty, so `extent_write_cache_pages()` waits for writeback of subpage folios even with `WB_SYNC_NONE`.
- Large folios: 6.18 only with `CONFIG_BTRFS_EXPERIMENTAL`; 7.3 always (9bce95edb1b4), up to `BTRFS_MAX_BLOCKS_PER_FOLIO` blocks, which is `BITS_PER_LONG`, or 512 with that option (0eded739d812). So use that constant and the bitmap API, not an `unsigned long` (ea1ab09df95c).

Dirty flags, 6.18:

- `extent_write_cache_pages()` calls `folio_clear_dirty_for_io()`, which also write-protects mappings, before `extent_writepage()`; the dirty bitmap stays until submission.
- `.dirty_folio` is `filemap_dirty_folio()`. `btrfs_writepage_cow_fixup()`, called from `extent_writepage_io()`, recognises a folio dirtied behind btrfs's back by its missing Ordered flag. Normal builds queue a worker that reserves space and sets delalloc; experimental builds return -EUCLEAN.
- So each creator of an OE for folios must set the ordered bits (`PAGE_SET_ORDERED`), and each path that finishes or cancels it must clear them.

Dirty flags, 7.3:

- The folio stays dirty until its last dirty block is cleared in `submit_one_sector()` or by `PAGE_START_WRITEBACK` (095be159f3eb). The folio is dirty if and only if a block is.
- Nothing calls `folio_clear_dirty_for_io()` before submission any more, so `folio_mkclean()` must be called before the data is read for checksum, compression or inline copy. `extent_write_cache_pages()` and `lock_delalloc_folios()` do it (5376c9db4536). A new way into writeback must too, or mmap writes change data under I/O.
- `btrfs_subpage_set_writeback()` keeps the TOWRITE tag, and clears the DIRTY and TOWRITE tags only if the folio is no longer dirty (9b73625a4f24). Clearing dirty without starting writeback leaves a stale tag unless `btrfs_clear_folio_dirty_tag()` follows.
- b2a9f217ad3f removed the old COW fixup, and 0680cbbf39ca brought back a block-based one, for direct I/O that reads *into* a mapping of a btrfs file: it pins the folios, writeback cleans them meanwhile, and the bio completion dirties them again with `folio_mark_dirty()`, with nothing reserved.
- `btrfs_data_dirty_folio()` (`.dirty_folio`) marks the clean blocks dirty and fixup. Code that has a reservation calls `btrfs_folio_set_dirty()`, which clears the fixup bits. Whoever sets `EXTENT_DELALLOC` must do this before it unlocks the folio, and must never use `folio_mark_dirty()` on a btrfs data folio.
- `writepage_fixup()` takes fixup blocks out of `bio_ctrl->submit_bitmap` and queues `btrfs_writepage_fixup_worker()`; `close_ctree()` must flush the queue (ae2567b11c3d).
- Stale comments: `submit_one_sector()` says that the dirty flag is cleared before entry, and `cow_file_range()` speaks of an Ordered bit.

`btrfs_invalidate_folio()` waits for writeback, and for a partial range does little more than `btrfs_release_folio()`. For a whole folio it must decide, per OE, whether the blocks were submitted: if so, end I/O accounts for them; if not, it truncates the OE and accounts for them with `btrfs_dec_test_ordered_pending()`. 6.18 decides by the ordered bit, 7.3 by the dirty bit (7d97bdca4bcb). Thus in 7.3, clearing dirty without finishing the OE hangs the OE, and finishing the OE without clearing dirty counts the block twice. `writepage_delalloc()` makes the second mistake when a later delalloc range fails (fixed by adc89e8e0e96, in neither release, but in this fork's 7.3).

## Writeback: who has cleaned up what

`btrfs_writepages()` -> `extent_write_cache_pages()` -> `extent_writepage()` -> `writepage_delalloc()`, then `extent_writepage_io()` -> `submit_one_sector()`.

| Function | Result | State of the range |
|---|---|---|
| `find_lock_delalloc_range()` | true | folios of the range locked, **extent range not locked** |
| `writepage_delalloc()` | 0 | OEs exist for all of `submit_bitmap`; the caller submits |
| | 1 | nothing left to submit; the folio is, or will be, unlocked by others: don't touch it |
| | < 0 | the folio is locked, and OEs made for it are finished with an error |
| `btrfs_run_delalloc_range()` | 0 | OEs exist, folios are unlocked except `locked_folio`; the caller submits |
| | 1 | done or taken over (inline, async compression, zoned); folios are not the caller's |
| | < 0 | everything in the range is cleaned up, folios unlocked except `locked_folio` |
| `extent_writepage()` | any | the folio is unlocked, or its remaining blocks belong to a worker |

- Every submitter clears the block's dirty bit, sets writeback, and adds it to a bio whose `bbio->ordered` covers it. If no OE covers the block, 7.3's `alloc_new_bio()` returns -EUCLEAN; 6.18 leaves `bbio->ordered` NULL, and end I/O would dereference it.
- When a block with an OE can't be submitted, clear dirty, cycle writeback (this clears the tags), and finish the block in its OE with an error. Submit the pending bio first, because someone may wait for its folios.
- Blocks at or past `i_size`: `extent_writepage_io()` marks the OE truncated and finishes the block without error (18de34daa7c6, e9e3b22ddfa7). `extent_writepage()` zeroes the tail of the folio that contains `i_size`.
- `extent_write_locked_range()` submits and unlocks a range whose folios are all locked (zoned COW, fallback of async compression).

`cow_file_range()` reserves and creates extents in a loop. On failure there are three regions, and mixing them up is a frequent bug; the table in "Accounting through extent bits" of "Btrfs space, block groups and delayed refs.md" says what to clear and free for each. Before the failed extent, OEs exist and own everything, so clearing with `EXTENT_DO_ACCOUNTING` returns the metadata of the same bytes twice. For the failed extent (7.3: `cow_one_range()`) `bytes_may_use` was already converted, so no `EXTENT_CLEAR_DATA_RESV`. After it, nothing was allocated and everything is released.

- Clear `EXTENT_DELALLOC` before you finish the failed OE: completion releases metadata according to `outstanding_extents`, and an OE with an I/O error doesn't take the range lock that would order the two. Both versions do it the other way round in `cow_file_range()`, `nocow_one_range()` and 7.3's `cow_one_range()` (the last two are fixed upstream by a36ef88035bc and 8260573179813).
- `btrfs_reserve_extent()` returns -EAGAIN only on zoned, when active zones run out. `cow_file_range()` then waits for `BTRFS_FS_NEED_ZONE_FINISH`, or reports partial progress through `done_offset`; `run_delalloc_cow()` submits that part and goes on.
- The data reloc inode needs each extent whole (`min_alloc_size` is the full range), since relocation maps old to new by offset.
- `run_delalloc_nocow()` keeps all folios locked until the entire range has succeeded (737852c060fb), because an error must clean all of it. A NOCOW success clears with `EXTENT_CLEAR_DATA_RESV`, as the reservation wasn't used.

## NOCOW

`can_nocow_file_extent()` decides whether a write may go into the existing extent. Without `BTRFS_INODE_NODATACOW` only PREALLOC extents qualify. The generation check against `last_snapshot`, the reference check (`btrfs_cross_ref_exist()`) and the search for checksums protect data that a snapshot or reflink shares.

- The answer is stale unless something holds it: the extent range lock or the folio locks against changes to this file, `btrfs_inc_nocow_writers()` against the block group turning read-only, and `snapshot_lock` or `snapshot_force_cow` against snapshots.
- Drop the `btrfs_inc_nocow_writers()` count only after the OE exists. Relocation and scrub set the group read-only, wait for `nocow_writers` and `reservations`, and then for OEs; a gap lets a write land in a group that was already copied. For COW, the same holds for the block group reservation that `btrfs_reserve_extent()` takes (`btrfs_dec_block_group_reservations()`).
- Snapshot creation (`btrfs_mksnapshot()`): the read side of `snapshot_lock` stops new NORESERVE writes; delalloc is started in NOCOW mode; `snapshot_force_cow` then makes later writeback use COW; the OEs are waited for. A NORESERVE range that has to use COW anyway takes data space in `fallback_to_cow()` without a check, which can overcommit.
- Reflink has no such counter: `btrfs_remap_file_range_prep()` writes out the entire source inode with both inodes locked, so that no NOCOW write is pending when the extent becomes shared.
- Swapfiles (`btrfs_swap_activate()`) are written with no check at all, so everything else must keep away: `root->nr_swapfiles` blocks snapshots, `IS_SWAPFILE()` blocks `write()`, reflink and defrag, and `block_group->swap_extents` stops the group from turning read-only.

## Compression and inline extents

- A compressed extent has at most 128K of file data and at most 128K on disk (`BTRFS_MAX_UNCOMPRESSED`, `BTRFS_MAX_COMPRESSED`); read buffers and workspaces depend on both limits.
- `run_delalloc_compressed()` splits delalloc into 512K chunks. `compress_file_range()` runs on any CPU; `submit_compressed_extents()` runs in submission order, reserves the smaller extent, and makes the em and OE. Until then the range has delalloc and locked folios but no OE, so code that only waits for OEs misses it. For this reason `btrfs_wait_ordered_range()` starts writeback, waits for it, and then looks for OEs, and the folio must not look clean in between: 7.3 no longer clears dirty early in `compress_file_range()` (3b112e854286); 6.18 does, which is wrong when other blocks of the folio are written meanwhile.
- If no compressed extent can be had, `submit_uncompressed_range()` writes the range uncompressed. Compression that saves less than one block sets `BTRFS_INODE_NOCOMPRESS`, unless a mount option or property forces compression.
- `end_bbio_compressed_write()` finishes the OE and then ends writeback; `end_bbio_data_write()` does it the other way round. In both cases, "no writeback" doesn't mean "OE complete".
- 7.3 builds the compressed data in a `compressed_bio` with its own folios (`btrfs_compress_bio()`, 6f706f34fc4c), which `cleanup_compressed_bio()` frees. In 6.18 the `async_extent` owns an array of folios.
- LZO (format at the top of lzo.c): each segment holds one block of plain data, so the reader's block size must be the writer's; a segment header never crosses a block boundary; an inline extent has exactly one segment. All lengths come from disk: check each against the compressed length and the workspace buffer.
- `btrfs_decompress_buf2page()` copies into the folios of the original bio, which can cover any part of the extent, and returns 0 when that bio is full, which is success, not a short stream.
- Inline extents (`can_cow_file_range_inline()`) have no OE: `insert_inline_extent()` sets `disk_i_size`, and the inode needs a full fsync. `__cow_file_range_inline()` returning 1 means no room, with the reservations untouched; both 0 and an error have freed the qgroup data. 7.3 doesn't keep a compressed inline extent that saves nothing (cc337324cc6b), and `btrfs_run_delalloc_range()` tries inline first (3eaf5f082c4c), so a small NODATACOW or preallocated file loses its allocated first block (unfixed upstream as of 2026-12-25). 6.18 tries NOCOW first, and inline inside compression and COW.

## Ordered extents

An OE is the promise that a range's new file extent will be inserted after its data is on disk. Only waiting for it tells you that metadata describes the data.

- `btrfs_alloc_ordered_extent()` returns one reference and the tree has another. It must not overlap an existing OE (`btrfs_panic()`). For COW and prealloc the em exists first, pinned.
- `bytes_left` counts the bytes not yet accounted. Each block is counted exactly once, by end I/O (`btrfs_finish_ordered_extent()`), by an error path (`btrfs_mark_ordered_io_finished()`) or by invalidation (`btrfs_dec_test_ordered_pending()`). Too few hang every waiter, and the commit if `PENDING` is set. Too many run the completion twice: `can_finish_ordered_extent()` only warns and clamps.
- `BTRFS_ORDERED_IO_DONE` means that all bytes are counted, `BTRFS_ORDERED_COMPLETE` that the metadata is in the trees (or the OE failed). Waiters need the second one.
- `BTRFS_ORDERED_IOERR` makes `btrfs_finish_one_ordered()` insert nothing, free the extent and drop the ems. `BTRFS_ORDERED_TRUNCATED` makes it insert only the first `truncated_len` bytes.
- Checksums join `csum_list` (6.18: `list`) at submission in `btrfs_csum_one_bio()`, or are cloned for relocation. A NOCOW OE must have none.

`btrfs_finish_one_ordered()`, in order: lock the range with `EXTENT_FINISHING_ORDERED` (not for NOCOW, and not after an I/O error), join a transaction, insert the item or `btrfs_mark_extent_written()`, unpin the em, add checksums, clear `EXTENT_DELALLOC_NEW` (updates `i_blocks`), advance `disk_i_size`, update the inode. On error it frees the extent only if this is COW and no file extent item was inserted. An error after the insertion aborts the transaction.

- `disk_i_size` moves only here, in inline creation, and in the paths that change `i_size` with no data to write. A size that is on disk before its data shows zeros or stale data after a crash.
- Without NO_HOLES, `inode->file_extent_tree` records which ranges have items, and `btrfs_inode_safe_disk_i_size_write()` stops at the first gap. Whoever inserts an item (data, prealloc, hole) must call `btrfs_inode_set_file_extent_range()`, or the file is shorter after a remount. 6.18 forgets this for written prealloc and for KEEP_SIZE prealloc that `i_size` later grows over (7.3: 080ecbd05432, c562ba61fc5e; this fork's 6.18 has both).
- `btrfs_start_ordered_extent()` also writes back dirty folios of the range, since the OE may not have been submitted. A caller that holds folio locks deadlocks there and needs `btrfs_start_ordered_extent_nowriteback()`.
- `btrfs_split_ordered_extent()` (direct I/O and zone append) splits off the front of an uncompressed OE that has either no byte accounted yet, or all of them (zone append).

## Extent maps

- `disk_bytenr` and `disk_num_bytes` describe the extent on disk and `offset` the position in its *uncompressed* data. Compute the start with `btrfs_extent_map_block_start()`, which adds `offset` only for uncompressed extents. Holes and inline extents have special values in `disk_bytenr` (`EXTENT_MAP_LAST_BYTE` and above): test them before any arithmetic.
- Change ems only with the extent range locked and the OEs waited for. Readers insert ems at any time, so `btrfs_replace_extent_map_range()` loops on -EEXIST.
- An em for new I/O is `EXTENT_FLAG_PINNED` and on `modified_extents` until the OE completes; then `btrfs_unpin_extent_cache()` sets its generation, and fails the completion if no em has exactly that start. Until then nothing else may merge, drop or shrink it (direct I/O splits it together with the OE: `btrfs_split_extent_map()`).
- `try_merge_map()` merges neighbours unless they are pinned, compressed, being logged or on the modified list. The disk fields and generation of a merged em (`EXTENT_FLAG_MERGED`) don't identify an extent. Code that needs the exact extent (reflink, defrag by generation, encoded read, extent references) must read the item or check that the flag is off.
- A cached em is valid only while `btrfs_extent_map_in_tree()`: others remove it from the tree at any time.
- Fast fsync logs only ems of `modified_extents`. If you drop a modified em of the current transaction and put no new one in its place, call `btrfs_set_inode_full_sync()`, or the log misses the extent. `btrfs_drop_extent_map_range()` does it only for an em that reaches beyond the range and couldn't be split. The shrinker (`btrfs_scan_inode()`) does it under `i_mmap_lock`, to stay clear of fsync; `try_release_extent_mapping()` keeps such ems.

## Reading

- `lock_extents_for_read()` holds the folio locks and waits for OEs, except those where the block is already uptodate or dirty (the writer may need this folio lock). A read that skips the wait finds no checksum yet: the data looks corrupt.
- `btrfs_do_readpage()` puts two pieces of a compressed extent into one bio only if they come from the same em start (`last_em_start`), because decompression runs once for the bio and zeroes what it doesn't cover. It must skip blocks that are uptodate: they may be dirty and newer than disk.
- A read of a compressed extent always reads all of it. `add_ra_bio_folios()` (6.18: `add_ra_bio_pages()`) adds uncached folios of that extent, and must check with their extent range locked that the em still maps them to it.
- The bio of a buffered read is submitted after the range lock was dropped (only the lookup of the ems needs it; then the locked folios keep the range from being changed). So whatever the submission needs from the em must be kept in the `btrfs_bio_ctrl`: a second lookup can find none, or another one (4de7195f8096, in this fork).
- `btrfs_readahead_expand()` adds folios beyond the range that `btrfs_readahead()` locked. Upstream doesn't lock them, and a hole punch that already emptied the page cache gets the old data back. This fork try-locks the added range and leaves it out if that fails or it has an OE.
- 7.3 `btrfs_readahead()` unlocks the extent range folio by folio (030d3514c6bb); 6.18 does it at the end.
- A missing checksum is treated as checksum zero, so the read fails with -EIO, except in the data reloc inode, where the lookup marks the range `EXTENT_NODATASUM`. If all ems are older than the running transaction, checksums come from the commit root (`csum_search_commit_root`), and a miss there falls back to the current root.
- A failed block is zeroed or left not uptodate, never shown. `btrfs_check_read_bio()` repairs block by block: each mirror is read until one matches, then `btrfs_end_repair_bio()` rewrites the bad ones.
- `btrfs_submit_bbio()` consumes the bbio whatever happens: errors come through `bbio->end_io`, in task context. A split bio completes once and must report the first error of its parts; both versions lose the error if the split-off part fails last (fixed by d89863c0e315, in neither release, but in this fork).

## Direct I/O

- Writes take the inode lock shared only if they stay within `i_size`, aren't dsync, need no privilege removal and the inode isn't `BTRFS_INODE_REFLINK_SRC`. The first three are read before the lock is taken, and all must be checked with it held.
- `lock_extent_direct()` takes `EXTENT_DIO_LOCKED` and then `EXTENT_LOCKED`. The second is dropped at the end of `btrfs_dio_iomap_begin()`. Reads keep the first until end I/O; writes are protected by their OE. Whoever ends a read short must unlock the part that wasn't submitted (`btrfs_dio_iomap_end()`). `try_release_extent_state()` wrongly clears `EXTENT_DIO_LOCKED` of others (fixed by 2095bed19b78, in neither release, but in this fork).
- -ENOTBLK means "use buffered I/O": compressed or inline extents, page cache that can't be invalidated, or a read that meets a buffered OE. With `IOCB_NOWAIT` it must become -EAGAIN.
- The user buffer can be a mapping of the same file. Faulting it in while an OE is unsubmitted deadlocks, so `nofault` is set, and the caller faults pages in and retries; without progress it goes to buffered I/O.
- `btrfs_direct_write()` calls `iomap_dio_complete()` with `current->journal_info = BTRFS_TRANS_DIO_WRITE_STUB`, so that `btrfs_sync_file()` doesn't take the inode lock again. Any code reached from there that reads `journal_info` as a handle must know the stub.
- Each bio gets its own OE (`btrfs_extract_ordered_extent()`). After a short write, the OE that remains covers exactly what wasn't submitted; it is truncated to 0 and finished without error, and `i_size` goes back. But if a later `btrfs_dio_iomap_begin()` of the same call fails, the call returns the error although the first part was written and `i_size` has grown, so a caller that retries an append writes it twice (unfixed upstream as of 2026-12-25; in this fork, iomap returns the short count).
- User memory can change during I/O. For inodes with checksums and for data profiles other than single and RAID0, 6.18 uses buffered I/O, and 7.3 copies through `IOMAP_DIO_BOUNCE` (e9b7b9d9e78e), where NOWAIT gives -EAGAIN.
- 7.3 trusts iomap's `written` instead of counting submitted bytes (9366afd43023), and faults in and retries also after a write that returned 0 (acf9ed3a6c00).

## Changing the extents of a file

Hole punch, zero range, fallocate and reflink (see "Btrfs relocation, backrefs, snapshots and send.md") share one sequence, in which each step protects the next:

1. Take the inode lock and `i_mmap_lock` exclusively (`BTRFS_ILOCK_MMAP`), which stops writes, direct writes that are still being submitted, and new mmap faults for writing.
2. `btrfs_wait_ordered_range()` for the whole range. After that, only step 3 can make new delalloc or OEs in it.
3. Zero unaligned edges with `btrfs_truncate_block()`. This makes new delalloc, so the range handled from here on must be whole blocks without the edges. Fallocate does it for the block at the old EOF before step 2 instead.
4. Lock the extent range. Hole punch and zero range first drop the page cache, and then check under the range lock that readers brought no folio back (`btrfs_punch_hole_lock_range()`). Reflink drops the destination's page cache at the end, dedupe never.
5. Change ems, items, sizes and times. If items were dropped and the replacement fails, abort the transaction.

Three functions with similar names:

| Function | Changes | The caller must |
|---|---|---|
| `btrfs_drop_extents()` | items in one transaction, and references unless in a log tree | subtract `bytes_found` from the inode, fill the gap, handle -EOPNOTSUPP for a partly covered inline extent, drop ems (or set `drop_cache`) |
| `btrfs_replace_file_extents()` | the same over several transactions, with holes or the new extent inserted, `i_blocks` updated, ems dropped | hold the range lock; end `*trans_out` on success |
| `btrfs_drop_extent_map_range()` | only the em cache, splitting at the edges | know that the items are changed separately |

- Truncate differs: `btrfs_setsize()` holds only the inode lock, sets the new `i_size` and truncates the page cache first (`btrfs_page_mkwrite()` checks `i_size` under the folio lock), calls `inode_dio_wait()`, and then `btrfs_truncate()` waits for OEs and drops items. `disk_i_size` follows the items that were really dropped; on failure `i_size` goes back to it, unless the file is unlinked.
- Growing the file (`btrfs_cont_expand()`) must zero the tail of the old last block and, without NO_HOLES, insert hole items.
- `btrfs_prealloc_file_range()` uses up or frees the data reservation in all cases, also on error; the caller frees only what it didn't pass.
- `btrfs_replace_file_extents()` works in several transactions if the range is fragmented, and can fail (ENOSPC) after the first one has put the new extent into the tree. From then on (`extent_info->insertions > 0`), the extent and its qgroup reservation belong to a delayed ref, and freeing them gives the space to a second file. Both releases do that; fixed in `for-next` by fcbe85e9bae6, and in this fork.
- Defrag marks old extents delalloc with `EXTENT_DEFRAG`, as a write does. It has to collect the targets again under the range lock.

## Encoded I/O, io_uring and fsverity

- `btrfs_encoded_read()` returning -EIOCBQUEUED means that the inode lock and the extent range are still **held**. The ioctl or the io_uring completion reads the data and unlocks. Every error path after it must do both.
- `btrfs_do_encoded_write()` doesn't validate the compressed stream; bad data gives an error on read. LZO data must have the filesystem's block size. Data space and checksum metadata are reserved for `disk_num_bytes`, qgroups for `num_bytes`, so completion must look at `BTRFS_ORDERED_ENCODED`. No folios are under writeback (`cb->writeback` false), so only the OE shows the I/O.
- fsverity: Merkle tree blocks are cached in the inode's mapping from the first 64K boundary past `i_size`, without btrfs private data, so code that walks the mapping must expect these folios. The items are written over several transactions under an orphan item; `BTRFS_INODE_RO_VERITY` and `S_VERITY` are set last. Direct reads fall back to buffered.
