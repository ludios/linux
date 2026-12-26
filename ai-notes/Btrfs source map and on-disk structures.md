Which file owns what in fs/btrfs, how the main in-memory objects refer to each other, and what every on-disk tree, key and flag means; read it first, and again whenever you meet a key type, a refcount or a feature bit you don't know.

Unmarked statements hold for 6.18 and 7.3. "Experimental" means `CONFIG_BTRFS_EXPERIMENTAL`. "Transid" is the id of a transaction, which is also what every "generation" field holds.

## Source map

The .c files are the same in both versions, but for two new selftests in 7.3. Built only with an option: acl.c, zoned.c, verity.c, ref-verify.c (`CONFIG_BTRFS_DEBUG`).

| Job | Where |
|---|---|
| Mount, superblock write, reading and checksumming tree blocks, root lookup | disk-io.c (`open_ctree()`, `write_all_supers()`, `btrfs_validate_extent_buffer()`, `btree_csum_one_bio()`, `btrfs_get_fs_root()`); mount options in super.c; feature masks, block size and checksum helpers in fs.c, fs.h |
| B-tree search, COW, split, merge | ctree.c; locks in locking.c; old versions of nodes for backref walks in tree-mod-log.c |
| Extent buffers, data and metadata writeback, buffered reads | extent_io.c; state of blocks inside a folio in subpage.c; range bits in extent-io-tree.c |
| Delalloc, NOCOW, finishing ordered extents, inode operations, encoded I/O | inode.c (`btrfs_run_delalloc_range()`, `btrfs_finish_one_ordered()`, `btrfs_get_extent()`); ordered-data.c |
| Buffered write, fsync, hole punching, dropping and replacing file extents | file.c (`btrfs_drop_extents()`, `btrfs_replace_file_extents()`, `btrfs_sync_file()`); direct I/O in direct-io.c |
| Checksum items, bio checksums, file extent item to extent map | file-item.c. 7.3 renamed `btrfs_csum_file_blocks()` to `btrfs_insert_data_csums()` |
| Bio submission: split, checksum, mirror, repair on read | bio.c (`btrfs_submit_bbio()`, `btrfs_submit_chunk()`); compressed bios in compression.c; RAID5/6 in raid56.c |
| Logical to physical mapping, devices, chunks, balance | volumes.c (`btrfs_map_block()`); dev-replace.c; raid-stripe-tree.c |
| Extent items, backrefs, allocator, freeing, snapshot deletion | extent-tree.c; queued changes in delayed-ref.c; walking backrefs in backref.c |
| Block groups, chunk allocation decision, reclaim | block-group.c; reservations and flushing in space-info.c, block-rsv.c, delalloc-space.c; free space in free-space-cache.c (memory, and v1 cache) and free-space-tree.c |
| Transactions, snapshots | transaction.c; root items in root-tree.c; fsync log and its replay in tree-log.c |
| Relocation, and the remap tree in 7.3 | relocation.c |
| Items with names | dir-item.c, inode-item.c; batching of dir index and inode items in delayed-inode.c; uuid-tree.c |

7.3 changes that move code or change a contract:

- The Ordered and Checked folio bits and the old COW fixup are gone (4927b141877c, b2a9f217ad3f). A "fixup" bitmap marks blocks that were dirtied without a reservation (0680cbbf39ca). See "Btrfs file data and the page cache.md".
- A transaction handle holds off background writeback of the tree blocks that it COWs, and `btrfs_buffer_uptodate()` returns negative errnos in other cases: see "Btrfs trees, paths and extent buffers.md".
- `btrfs_chunk_map` has two types: `type`, which the mapping code uses, and `on_disk_type`. They differ for RAID5 and RAID6 with a single data stripe (49ba3a3c0d67, in 7.3 and in this fork's 6.18). What is written to disk or compared with a block group's flags must be `on_disk_type`.
- Checksums come from the crypto library (`btrfs_csum()` in fs.c), not from a shash in `fs_info`.

## In-memory objects and who holds references

- `btrfs_fs_info`: one per mounted filesystem. `super_copy` is the live superblock, `super_for_commit` the copy that gets written.
- `btrfs_root`: refcounted (`btrfs_grab_root()`, `btrfs_put_root()`). `btrfs_get_fs_root()` and `btrfs_get_new_fs_root()` return a reference; `fs_roots_radix` holds one, and so does every inode in memory. `btrfs_extent_root()`, `btrfs_csum_root()` and `btrfs_global_root()` return a borrowed pointer, which can be NULL with a damaged filesystem and rescue options (many callers check it only in 7.3). `root->node` and `root->commit_root` each hold a reference to an extent buffer. `BTRFS_ROOT_SHAREABLE` is set on subvolume trees and their relocation trees: only their blocks can be shared between trees. Log trees and the data relocation tree don't have it.
- `btrfs_inode` embeds the VFS inode. `root->inodes` maps inode numbers to inodes without a reference, so `igrab()` before use. Inode numbers repeat between subvolumes, so identify a file by (root, ino).
- `extent_buffer`: one tree block in memory, on folios of the btree inode, indexed by `fs_info->buffer_tree`. References and freeing: "Btrfs trees, paths and extent buffers.md".
- `btrfs_transaction` starts with two references: the first handle's, and one until the commit is done. Every `btrfs_trans_handle` holds one. To use `fs_info->running_transaction` without a handle, take a reference under `trans_lock`.
- `btrfs_block_group`: one reference for the rbtree, one for each list that it is on (but none for the list of its `btrfs_space_info`), one for each `btrfs_lookup_block_group()`. The list head `bg_list` serves several lists, one at a time. These rules, and those of the counters in `btrfs_space_info` (one per type of block group), are in "Btrfs space, block groups and delayed refs.md".
- `btrfs_chunk_map`: a chunk's stripes, in `fs_info->mapping_tree`. The tree holds one reference, and `btrfs_get_chunk_map()` returns another.
- `extent_map`: cached translation of a file range. The inode's tree holds one reference, a lookup returns another. `disk_bytenr` can be `EXTENT_MAP_HOLE` or `EXTENT_MAP_INLINE`, so check before doing arithmetic. Adjacent maps get merged (`EXTENT_FLAG_MERGED`), and then match no file extent item: don't derive a backref or an extent's size from one.
- `btrfs_ordered_extent`: data being written, from allocation until its file extent item is in the tree. It pins the inode with `igrab()`, and drops it through a delayed iput. One reference for the inode's rbtree, one for the creator, and one for the completion work, taken when the last byte is written; `btrfs_finish_one_ordered()` drops the first and the last of these.
- `extent_io_tree` of `extent_state`: bits over ranges; `end` is inclusive. The device allocation tree uses `EXTENT_DIRTY` as `CHUNK_ALLOCATED` and `EXTENT_DEFRAG` as `CHUNK_TRIMMED`.
- `btrfs_bio`: a bio with inode, file offset and checksum state; its unions hold different members for data reads, data writes and metadata reads, so check the kind before using one. `btrfs_io_context`: the stripes of a mapped I/O that a single `btrfs_io_stripe` can't describe, refcounted (`btrfs_get_bioc()`, `btrfs_put_bioc()`). With the raid stripe tree, the ordered extent keeps a reference until it has inserted the stripe items.
- `btrfs_delayed_ref_head`: queued changes to one extent's references. The extent tree alone is therefore stale: whoever asks for a reference count or an owner must also look at the head, while the extent tree leaf is still locked, or a running ref can be missed on both sides (`btrfs_lookup_extent_info()`, `check_delayed_ref()`).
- `btrfs_delayed_node`: an inode's pending inode item and dir index changes. The inode caches one reference, the global list another. The subvolume tree alone is therefore stale: readdir merges the pending items, and snapshot creation runs them first (`btrfs_run_delayed_items()`).

## Superblock

- 4096 bytes at 64K, with mirrors at 64M and 256G where the device is big enough (`btrfs_sb_offset()`); zoned filesystems use a two-zone log per copy. The checksum covers everything after itself. `bytenr` names the copy's own place.
- Mount reads only the primary copy of each device. A commit writes all copies, fsync only the primary. Every device has its own `dev_item` in its copy. Order of the writes and backup roots (`super_roots`): "Btrfs transactions and the commit.md".
- It holds the root tree, chunk tree and log tree addresses with their levels, `generation`, sizes and counts, feature flags, checksum type, and `sys_chunk_array`: the chunk items of SYSTEM chunks, without which the chunk tree can't be found. The log root's expected generation is `generation + 1`. 7.3 adds the remap tree's address, generation and level, because the remap tree must be readable before any other relocated block.
- `fsid` is what users see. Tree blocks carry `metadata_uuid`, which differs from it if `METADATA_UUID` is set.

## Feature flags

`btrfs_check_features()` runs at mount and at remount.

| Set | Unknown bit means | Bits |
|---|---|---|
| compat | nothing, never checked | none defined |
| compat_ro | no writable mount; also no read-only mount if a log needs replay, unless `rescue=nologreplay` | FREE_SPACE_TREE, FREE_SPACE_TREE_VALID, VERITY, BLOCK_GROUP_TREE |
| incompat | no mount | MIXED_BACKREF, DEFAULT_SUBVOL, MIXED_GROUPS, COMPRESS_LZO, COMPRESS_ZSTD, BIG_METADATA, EXTENDED_IREF, RAID56, SKINNY_METADATA, NO_HOLES, METADATA_UUID, RAID1C34, ZONED, SIMPLE_QUOTA; experimental: EXTENT_TREE_V2, RAID_STRIPE_TREE, 7.3: REMAP_TREE |

- A new on-disk item or field needs a bit whose "unknown" behaviour is safe: compat_ro if an old kernel may read but not write, incompat if it would misread.
- FREE_SPACE_TREE_VALID clear means that the free space tree can't be trusted; a writable mount rebuilds it. BLOCK_GROUP_TREE needs it, and NO_HOLES: with that feature, a super block without FREE_SPACE_TREE_VALID is refused at mount, before any rebuild. REMAP_TREE needs all three, and excludes mixed groups, zoned, and block size above page size.
- `CONFIG_BTRFS_EXPERIMENTAL` also covers things without a bit. Both: block size above page size, asynchronous checksums, extra read policies, send protocol 3. 6.18 only: large data folios, and an error in place of the COW fixup. 7.3 only: 2 MiB folios. 7.3 has a shutdown ioctl (6b1ac78dd0f29), which isn't experimental.

## Block sizes

- `sectorsize` is the unit of data allocation, checksums and file extents; `nodesize` (`sectorsize` to 64K) is that of tree blocks. In mixed groups they must be equal.
- 6.18 supports 4K and PAGE_SIZE, and all from 4K to 64K with experimental and no HIGHMEM. 7.3 supports every power of two from 4K to PAGE_SIZE (097cdc84620e), and up to 64K with experimental, transparent huge pages and no HIGHMEM. CONFIG_BTRFS_DEBUG adds 2K.
- A folio can hold many blocks, and with block size above page size a block spans several pages. So neither `PAGE_SIZE` nor `folio_size()` is a block size: use the `btrfs_folio_*()` helpers for state, and never `folio_mark_dirty()` alone on data folios.

## Trees

| Id | Tree | Content |
|---|---|---|
| 1 | root | ROOT_ITEM of every tree but the root, chunk, log and 7.3 remap trees; ROOT_REF, ROOT_BACKREF; orphans (deleted subvolumes); v1 space cache inodes; balance state |
| 2 | extent | EXTENT_ITEM, METADATA_ITEM, keyed backrefs, block group items unless BLOCK_GROUP_TREE |
| 3 | chunk | DEV_ITEM, CHUNK_ITEM; its blocks are in SYSTEM chunks |
| 4 | device | DEV_EXTENT, device statistics, replace state |
| 5, 256 and up | subvolumes | inodes, names, xattrs, file extents, orphans |
| 7 | checksum | CSUM |
| 8 | quota | QGROUP_* |
| 9 | uuid | subvolume UUID to id |
| 10 | free space | FREE_SPACE_* |
| 11 | block group | BLOCK_GROUP_ITEM |
| 12 | raid stripe | RAID_STRIPE |
| 13 | remap (7.3) | IDENTITY_REMAP, REMAP, REMAP_BACKREF |
| -6, -8, -9 | log, relocation, data relocation | copies of subvolume items; relocated tree blocks; the inode that data relocation writes through (none with REMAP_TREE) |

All log trees share one objectid, and so do all relocation trees: their owning subvolume is in `root_key.offset`. Blocks that a relocation tree copied keep the subvolume as header owner and have `BTRFS_HEADER_FLAG_RELOC`, so the owner field alone doesn't say which tree a block is in.

## Keys

A key is (objectid, type, offset), compared in that order, all unsigned. The table leaves the type out of the key, as the first column has it. "Start" means a logical address.

| Item | Key | Meaning |
|---|---|---|
| INODE_ITEM 1 | (ino, , 0) | |
| INODE_REF 12 | (ino, , parent ino) | one or more {dir index, name} |
| INODE_EXTREF 13 | (ino, , hash of parent and name) | used when the INODE_REF is full; may hold several |
| XATTR_ITEM 24, DIR_ITEM 84 | (ino, , `btrfs_name_hash()`) | one item holds all names with the same hash |
| VERITY_DESC 36, VERITY_MERKLE 37 | (ino, , offset) | fs-verity descriptor and Merkle tree |
| ORPHAN_ITEM 48 | (-5, , ino or root id) | an unlinked inode or a deleted subvolume that is still to be cleaned up, or an inode with half-written verity items; `btrfs_orphan_cleanup()` runs at mount, at the first lookup of a subvolume and at snapshot creation |
| DIR_LOG_INDEX 72 | (dir ino, , first index) | log tree only. The body is the last index: for this range the log is complete, so replay deletes entries that the log lacks |
| DIR_INDEX 96 | (dir ino, , index) | readdir order; indexes aren't reused while the directory is in memory |
| EXTENT_DATA 108 | (ino, , file offset) | see below |
| CSUM 128 | (-10, , start) | an array of checksums for consecutive blocks; the item's size gives the range |
| ROOT_ITEM 132 | (root id, , offset) | offset is 0, or the creation transid for a snapshot, or the subvolume for a relocation or log tree |
| ROOT_REF 156, ROOT_BACKREF 144 | (parent, , child), (child, , parent) | dir ino, dir index and name; they must agree with the DIR_ITEM |
| EXTENT_ITEM 168 | (start, , length) | reference count, transid, flags, inline refs |
| METADATA_ITEM 169 | (start, , level) | same for a tree block with SKINNY_METADATA; the length is `nodesize` |
| TREE_BLOCK_REF 176 | (start, , root id) | |
| EXTENT_DATA_REF 178 | (start, , hash) | root, ino, offset, count; on a collision the next free offset is taken, so the hash can't be verified |
| SHARED_BLOCK_REF 182, SHARED_DATA_REF 184 | (start, , parent block's start) | |
| EXTENT_OWNER_REF 172 | inline only, always first | simple quotas; not counted in the reference count |
| BLOCK_GROUP_ITEM 192 | (start, , length) | used bytes, flags. With REMAP_TREE all of them have the longer `btrfs_block_group_item_v2` |
| FREE_SPACE_INFO 198 | (group start, , group length) | extent count, and whether the group uses bitmaps |
| FREE_SPACE_EXTENT 199, FREE_SPACE_BITMAP 200 | (start, , length) | no body; or a little-endian bitmap in which 1 is free |
| DEV_EXTENT 204 | (devid, , physical offset) | allocated space (the header's comment says free), with the chunk's start |
| DEV_ITEM 216 | (1, , devid) | |
| CHUNK_ITEM 228 | (256, , start) | length, type, stripes as {devid, physical offset}; each stripe has one DEV_EXTENT |
| RAID_STRIPE 230 | (start, , length) | {devid, physical} per copy, for data written with the stripe tree |
| IDENTITY_REMAP 234 | (start, , length) | 7.3: in a remapped group, but not moved yet |
| REMAP 235, REMAP_BACKREF 236 | (old start, , length), (new start, , length) | 7.3: the body is the other address |
| QGROUP_STATUS 240, INFO 242, LIMIT 244, RELATION 246 | (0, , 0), (0, , qgroup), (0, , qgroup), (qgroup, , qgroup) | relations are stored in both directions |
| BALANCE 248, DEV_STATS 249, DEV_REPLACE 250 | (-4, , 0), (0, , devid), (0, , 0) | the first in the root tree, the others in the device tree |
| UUID 251, 252 | (first half, , second half of the UUID) | ids of subvolumes with that UUID, or received from it |
| v1 cache header | (-11, 0, group start) | |

Points that aren't visible in a single function:

- For items that cover ranges, search for the highest key of the start address and step back one item, then check its objectid, type and end: it can belong to another object, type or block group.
- With SKINNY_METADATA, old tree blocks can still have an EXTENT_ITEM (key offset `nodesize`, with a `btrfs_tree_block_info` in the body). Every lookup must try both, as `lookup_inline_extent_backref()` does.
- Inline refs are sorted by ascending type, and by descending offset (or hash) inside a type. While an extent has any keyed ref, no inline ref is added. The reference count must equal the sum of all inline and keyed counts, but for the owner ref.
- An EXTENT_DATA_REF's offset is the file extent item's key offset minus its `offset` field, as an unsigned number that can wrap below zero. So all pieces of one write in one file share a ref with a count above one. Every `btrfs_inc_extent_ref()` or `btrfs_free_extent()` for data must do the same subtraction, or the ref to drop isn't found and the transaction aborts.
- `BTRFS_BLOCK_FLAG_FULL_BACKREF` on a tree block says that what it points to is referenced by the block's address (SHARED_*), not by the root id. The long comment on backrefs in extent-tree.c says that the "implicit" data ref's key offset is the first byte of the leaf; it means the full one.

## File extent items

- `disk_bytenr` and `disk_num_bytes` name the whole extent, exactly as in its EXTENT_ITEM key. `offset` and `num_bytes` select the part that this item uses, measured in uncompressed bytes. `ram_bytes` is the uncompressed size of the whole extent.
- Overwriting part of an extent leaves all of it allocated until the last item that names it goes: `btrfs_drop_extents()` shrinks or splits the items, and adds a ref when a split leaves two. Splits change `offset` and `num_bytes`, never the disk fields.
- Uncompressed data is at `disk_bytenr + offset`. A compressed extent must be read and decompressed from its start, and its checksums cover the compressed bytes.
- For an uncompressed extent `ram_bytes` should equal `disk_num_bytes`, but old kernels wrote other values: use `disk_num_bytes`, as `btrfs_extent_item_to_extent_map()` does.
- REG with `disk_bytenr` 0 is a hole. PREALLOC is allocated, reads as zeros and has no checksums; `btrfs_mark_extent_written()` turns the written part into REG. INLINE has its data in place of the disk fields, only at file offset 0, and its `ram_bytes` is a byte count, not aligned: round up for the end of its range.
- With NO_HOLES a gap between items is a hole; explicit hole items can still be there. Without it, every range up to the block-aligned `i_size` needs an item, and `disk_i_size` must not pass a gap that isn't filled yet.
- Checksums exist or don't for each range that is written, not for each file: a NOCOW write must be refused where checksums exist (`can_nocow_file_extent()`), or stale ones would remain.

## Generations

- A tree block's header generation is the transid that wrote it. The parent's pointer stores the same number, and a mismatch on read is how lost and misdirected writes are found, since the checksum of a stale block is right.
- The generation also decides whether a block may be changed in place, and whether it can be shared: see "Btrfs trees, paths and extent buffers.md". (The comment above `should_cow_block()` has the first condition backwards.)
- For file extents, a generation at or below the root's `last_snapshot` means "treat as shared", but a newer one can still be shared through reflink, so `btrfs_cross_ref_exist()` must follow.
- `generation_v2` in a root item differs from `generation` if a kernel that didn't know the newer fields wrote the item; `btrfs_read_root_item()` then clears those fields and makes up a new UUID.

## What the checksums cover

- Tree blocks: everything after the checksum field, verified on every read from disk (`rescue=ignoremetacsums` accepts a mismatch). Data: one checksum per block of on-disk bytes, in the checksum tree, unless the inode has NODATASUM. A missing item for data that should have one reads as an I/O error. A v1 space cache file has checksums of its own.

## Remap tree (7.3, experimental)

- Relocation of data and metadata chunks no longer rewrites references: extent items, backrefs, checksums and file extents keep the old address, and only `btrfs_map_block()` and `btrfs_map_discard()` translate it, for chunks with the REMAPPED flag. So the block group that an address belongs to need not be the one that holds the bytes. SYSTEM chunks are still relocated the old way. METADATA_REMAP chunks are emptied by COWing the whole remap tree (`balance_remap_chunks()`).
- An address is translated only once: what others remapped into a group must move away before the group itself gets the flag (`move_existing_remaps()`).
- The other rules are in "Btrfs relocation, backrefs, snapshots and send.md".

## Tree-checker

- `btrfs_check_leaf()` and `btrfs_check_node()` run on every tree block read from disk, and again before each is written, where a failure aborts the transaction, or for a log tree makes fsync fall back to a full commit. Chunk items in `sys_chunk_array` go through `btrfs_check_chunk_valid()`.
- They see one block at a time. So code that follows a pointer, or takes the neighbour across a leaf boundary, must still handle a missing or wrong target without `BUG()`.
- A leaf is also written in the middle of an operation, whenever no one holds its lock. So a multi-step change must leave each leaf valid each time that it unlocks it.
- A check must accept everything that any released kernel or btrfs-progs wrote, or the filesystem becomes unreadable: find out which versions wrote what before you add one. Known oddities that it allows: short root items from old kernels, `ram_bytes` mismatches, and free space items for block groups that no longer exist (mkfs.btrfs before 6.16.1 left them; 7.3 deletes them at a writable mount). Bounds on generations use the superblock's generation plus one, for the log tree and the running transaction.
- Checked only in 7.3, compared with 6.18.71: the parent's range in INODE_REF and INODE_EXTREF, name length in INODE_EXTREF, all FREE_SPACE_* items, the remap items and flags, and encoding fields in the data relocation tree. 6.18 code must validate these itself.
- Not checked in either: ORPHAN_ITEM, DIR_LOG_INDEX, QGROUP_*, UUID, verity, device statistics, balance and replace items. Whoever reads one must check its size first.
