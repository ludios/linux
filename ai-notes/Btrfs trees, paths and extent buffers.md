This note covers the b-tree code (`ctree.c`, `locking.c`, `tree-mod-log.c`, `accessors.c`) and tree blocks in memory (`struct extent_buffer`, "eb", in `extent_io.c` and `disk-io.c`); read it before you change or review any code that searches, modifies, COWs, reads or frees tree blocks.

## Layout and size arithmetic

- `struct btrfs_header` is 101 bytes, `struct btrfs_item` 25 (key 17, offset 4, size 4), `struct btrfs_key_ptr` 33 (key 17, blockptr 8, generation 8). `BTRFS_LEAF_DATA_SIZE` is nodesize minus the header, `BTRFS_MAX_ITEM_SIZE` is that minus one item header, and `BTRFS_NODEPTRS_PER_BLOCK` is that divided by 33: 16283, 16258 and 493 for a 16K nodesize.
- An item's `offset` counts from the end of the header, not from the start of the block. Item 0's data ends at `BTRFS_LEAF_DATA_SIZE`, and each later item's data ends exactly where the previous item's data begins. The tree-checker rejects gaps, so whatever resizes or removes an item must move the data of all later items.
- What `btrfs_item_ptr()` returns is an offset into the eb cast to a struct pointer. Never dereference it: use the `btrfs_*()` accessors, or `read_extent_buffer()`, `write_extent_buffer()` and `memcmp_extent_buffer()` with `btrfs_item_ptr_offset()`. An out-of-range accessor warns and then returns 0 or writes nothing, so a wrong slot or size can turn into zeros instead of a crash. Setters neither check the lock nor mark the block dirty.

## What btrfs_search_slot() returns

| Return | Meaning | Path |
| --- | --- | --- |
| 0 | The key exists. | `slots[0]` is its slot. |
| 1 | The key doesn't exist. | `slots[0]` is where it would be inserted, and may equal `btrfs_header_nritems()`: then there is no item at that slot, and the next key, if any, is in the next leaf. The previous key is at `slots[0] - 1` only if `slots[0] > 0`. |
| < 0 | Error. | Released, unless `skip_release_on_error` is set (xattr.c, inode-item.c and tree-log.c look at the leaf after -EOVERFLOW). |

- The path must be empty on entry. Passing on a returned 1 as if it were an errno is a common bug.
- `ins_len > 0` is the number of bytes to make room for: data plus `sizeof(struct btrfs_item)`, or only the added data when `search_for_extension` is set and the item exists.
- An insert-style search (`ins_len > 0`) for a key that already exists returns -EOVERFLOW rather than 0 when the existing item plus the new one couldn't fit in one leaf (`split_leaf()` with `extend`). Code that expects -EEXIST must handle both.
- `ins_len < 0` announces a deletion: nodes that are less than half full go to `balance_level()` on the way down (which merges only below a quarter), and level 1 stays write locked. `ins_len == 0` with `cow == 1` modifies in place. A nonzero `ins_len` with `cow == 0` hits a `BUG_ON`.
- **Changing the key in slot 0 needs the parents.** `fixup_low_keys()` rewrites the parents' keys through the path; only a kernel with CONFIG_BTRFS_DEBUG and lockdep notices that they aren't locked. With `ins_len == 0` and no `keep_locks`, they are already unlocked. So before `btrfs_set_item_key_safe()`, `btrfs_truncate_item()` from the front or `btrfs_del_items()` can touch slot 0, search with `ins_len < 0`, which keeps the upper locks while the slot is 0, or with `keep_locks`. `ins_len > 0` keeps them only for a key that isn't there yet: if the leaf has room and the key is its first one, the parents are unlocked.
- A search restarts internally whenever it had to read a block, get write locks higher up, or split or balance: nothing that you read from a node before the call is still valid after it.

### Path flags

- `lowest_level`: stop at this level. When the key isn't found there, `slots[lowest_level]` is the insertion position, so the child that covers the key is at the slot before it (or at slot 0 if that is the position). If the tree is lower than that, the search ends at the leaf and `nodes[lowest_level]` is NULL: check it. `cow` with `lowest_level` or `keep_locks` takes write locks from the root down.
- `keep_locks`: don't unlock a parent as soon as its child is locked. `unlock_up()` still unlocks high levels that no key change and no step to the next leaf can need. `btrfs_find_next_key()` needs `keep_locks` or `skip_locking`.
- `skip_locking`: take only references. Safe only for blocks that can't change: commit roots, or trees that no one else can reach.
- `search_commit_root`: start at `root->commit_root`; requires `skip_locking`. See "Commit roots".
- `need_commit_sem`: `btrfs_search_slot()` takes `commit_root_sem` itself and returns only a private clone of the lowest node; the other levels are released, so code can't walk up such a path. `btrfs_next_leaf()` handles it.
- `nowait`: return -EAGAIN instead of blocking or reading. Only with `cow == 0`, and not with `btrfs_search_old_slot()`, `btrfs_search_forward()` or a time sequence.
- `reada`: `READA_BACK` and `READA_FORWARD` read ahead only when the block itself has to be read; `READA_FORWARD_ALWAYS` does so on cached blocks too, for full walks.

## Variants and iteration

- `btrfs_next_leaf()` returns 0 (at the next item), 1 (no more items) or an error. It releases the path and searches again for the leaf's last key **with `cow == 0`**. Therefore: every `leaf`, slot and item pointer from before the call is stale; the result is read locked and not COWed even if the first search had `cow == 1`, so search again before modifying; and it can land in the same leaf, at an item that was added meanwhile. When it returns 1, the path is still held and `slots[0]` usually is the last item, not the slot past it.
- `btrfs_for_each_slot(root, key, found_key, path, iter_ret)`: `iter_ret` is 0 after a `break`, 1 at the end of the tree, negative on error. Give it a variable of its own: with `ret`, the body overwrites it, and the 1 leaks out of the function. The body must not release the path and then `continue`, because the macro then reads `path->nodes[0]`.
- `btrfs_previous_item()` returns 0 for found, 1 for none. `btrfs_search_backwards()` updates `*key` only when it returns 0.
- `btrfs_search_slot_for_read()` returns 0 for an exact match or the neighbour in the direction of `find_higher`, and 1 if there is none; `return_any` tries the other direction once.
- `btrfs_search_forward(root, min_key, path, min_trans)` skips subtrees by the generation in the parent's pointer. The leaf that it returns can still hold items that are older than `min_trans`.

## Locks and references that a path holds

- After a read search: the leaf is read locked, there is a reference on every level's node, and the upper nodes are unlocked, so their contents and slots may be outdated. After an insert search that lands in slot 0, upper nodes are still write locked.
- `btrfs_release_path()` drops locks and references and clears `nodes`, `slots` and `locks`, but **keeps the flags** (`keep_locks`, `lowest_level`, `search_commit_root`, `skip_locking`, `nowait`, `reada` and so on): reset them before you reuse the path.
- `BTRFS_PATH_AUTO_FREE(path)` frees at scope end. 7.3: `BTRFS_PATH_AUTO_RELEASE(path)` does the same for a path on the stack (fab0c0f03cfd0). Both run after everything else in the scope, so a function that starts, ends or commits a transaction, takes a mutex that ranks above tree locks, or searches the same tree with another path must still call `btrfs_release_path()` first.
- "Btrfs locking and waiting rules.md" has the lock order and what is forbidden with a tree lock held.
- Read `path->nodes[0]` again after any call that takes the path and may split, push, COW or search: `btrfs_duplicate_item()`, `btrfs_split_item()`, `btrfs_next_leaf()`, `btrfs_del_items()`. Item pointers into the same leaf also go stale after `btrfs_extend_item()`, `btrfs_truncate_item()`, and any insertion or deletion.

## COW rules

- `should_cow_block()` decides. A block is modified in place only if its header generation is the running transaction, `BTRFS_HEADER_FLAG_WRITTEN` is clear, the root isn't `BTRFS_ROOT_FORCE_COW`, and the block doesn't have `BTRFS_HEADER_FLAG_RELOC` (unless the root is itself a reloc root).
- `WRITTEN` is set by `lock_extent_buffer_for_io()` under the tree lock; the checksum and the write then run without the lock. That is safe only because everyone who wants to change the block later sees `WRITTEN` and COWs. Any code that changes a block without `btrfs_cow_block()` breaks it.
- `create_pending_snapshot()` sets `FORCE_COW`, because from then on blocks of the running generation are shared with the snapshot; `commit_fs_roots()` clears it.
- `btrfs_block_can_be_shared()` is false for a root that isn't `SHAREABLE`, for `root->node`, for the old commit root (unless it was created in this transaction), and for a block newer than `last_snapshot` without the RELOC flag. When it is false, no reference count is looked up and 1 is assumed. So `last_snapshot` must be updated before anything else can share the root's blocks, or backrefs go wrong.
- `update_ref_for_cow()`, by reference count of the old block:
  - More than 1, and the root owns the block (or is a reloc root), and the block has no `FULL_BACKREF` yet: the old block's children get full backrefs (its owner is leaving), `FULL_BACKREF` is set on it, and a reloc root also drops the old non-full refs and adds full refs for the new block.
  - More than 1 otherwise: only refs for the new block are added.
  - Exactly 1: with `FULL_BACKREF`, refs are added for the new block and the old one's full refs dropped; without it, the new block simply takes the refs over. The old block is cleaned with `btrfs_clear_buffer_dirty()` and freed.
- `btrfs_force_cow_block()` returns the new block locked, referenced and dirty, and drops the caller's reference to the old block. It unlocks the old block only if `*cow_ret` was the old block at entry. On error the caller still has the old block, locked and referenced.
- **Errors after a COW**: a failure of `btrfs_alloc_tree_block()` (for example -ENOSPC or -ENOMEM) doesn't abort, and every later failure in `btrfs_force_cow_block()` does. Each level's COW is complete before the next level starts. So when `btrfs_search_slot()` with `cow == 1` fails, the tree is consistent, and the caller must abort only if it has already changed something that this step was to match (an item in another tree, a reference count, an earlier part of the same operation).
- For SHAREABLE roots, `btrfs_reloc_cow_block()` runs for every COW: it keeps relocation's backref cache in step, and rewrites file extent pointers when a leaf of a reloc root is first COWed in the `UPDATE_DATA_PTRS` stage.

## Tree mod log

- It lets a backref walk see a tree as it was at sequence `time_seq`. Take a sequence with `btrfs_get_tree_mod_seq()` (the element's `seq` must be 0) and drop it with `btrfs_put_tree_mod_seq()` on every path. The holder must keep a transaction handle for the whole time, because the sequence counter restarts with a new transaction.
- Logged: changes to nodes (level > 0) of the extent tree and the fs trees, and root replacements. Leaves are never logged: an old search ends in the leaf's current contents.
- Code that changes a node must call `btrfs_tree_mod_log_insert_key()` or the matching helper **before** the change, because the log copies the old key and pointer from the eb. These helpers fail only with -ENOMEM; if the operation is then half done, the caller must abort.
- While there are users, `btrfs_free_tree_block()` pins freed blocks instead of making their space reusable, so that a logged address can't belong to a new block. Delayed refs with a sequence at or above the lowest held one are neither merged nor run.
- `btrfs_tree_mod_log_rewind()` returns the input or a read-locked private clone. When out of memory it returns NULL and has already unlocked and released the input. `BTRFS_SEQ_LAST` means the current tree without delayed refs, for qgroup accounting in the commit.

## Commit roots

- `switch_commit_roots()` replaces every `commit_root` under `down_write(commit_root_sem)` once no other handle is left (`TRANS_STATE_COMMIT_DOING`). It also runs from `qgroup_account_snapshot()`.
- A reader of a commit root must be protected by one of: `commit_root_sem` held for read; a transaction handle, which keeps the commit from getting that far (not the one with which the committer itself runs); the pause that the commit imposes on scrub (`btrfs_scrub_pause()`); or `need_commit_sem`. Without one, the old root's blocks can be freed and reused for other data under the reader, which shows up as transid errors or wrong results. After you drop `commit_root_sem`, release the path and search again by key.

## Insertion and deletion helpers

- `btrfs_insert_empty_items(batch)` searches only for the first key. The caller guarantees that the keys are sorted, that no existing key lies between them, and that the batch fits in an empty leaf. On -EEXIST the path is held at the existing item. On success `slots[0]` is the first new item, the leaf is already dirty, the upper levels are unlocked, and the **item data is uninitialised**: write every byte, padding and reserved fields included, or stale block contents go to disk (`prepare_eb_write()` zeroes only the free space of a block).
- `btrfs_split_item()` and `btrfs_duplicate_item()` accept only EXTENT_DATA, EXTENT_CSUM and RAID_STRIPE items. When the leaf has no room, they release the path and search again, and return -EAGAIN if the item changed or the leaf got room meanwhile: then release the path and start over. After a split the slot is the first half; after a duplication it is the new copy and the original is at slot - 1.
- `btrfs_truncate_item(from_end = 0)` removes data from the front and adds the difference to the key's offset. `btrfs_extend_item()` calls `BUG()` without room, so search with `search_for_extension` first. `btrfs_set_item_key_safe()` calls `BUG()` if the order would break.
- `btrfs_del_items()` needs a search with `ins_len < 0`. When it leaves the leaf less than a third full, it pushes items to the neighbours and may free the leaf. Don't modify through the path afterwards; release it and search again.
- Leaf balancing tries to push right, then left, then splits; a large item in the middle can need two splits. `push_leaf_right()` returns 1, not the errno, when COWing the sibling fails, even if that aborted the transaction. If `check_sibling_keys()` aborts, the damage was usually done earlier.

## Life of an extent buffer

- `alloc_extent_buffer()` creates or finds an eb in `fs_info->buffer_tree`, an xarray indexed by `start >> nodesize_bits`. Its folios are in the btree inode's page cache. If they are still uptodate from an earlier eb, the new one starts `UPTODATE` without a read or validation.
- References: one per user, plus one owned by the `TREE_REF` bit, which `check_buffer_tree_ref()` must set again before any IO. `refs_lock` guards `TREE_REF` and the freeing decision. A clean eb with only the tree ref stays cached until page reclaim. When the last user of a `STALE` eb drops its reference, the tree ref goes too.
- Use `free_extent_buffer_stale()` for a block that left the tree, `free_extent_buffer()` otherwise. A leaked reference shows up only at unmount.
- `UNMAPPED` ebs (clones, dummies, rewound nodes) must never be dirtied.
- `READING` is held from submission until `end_bbio_meta_read()` has validated the block and set `UPTODATE`. Clearing it and dropping the IO reference must happen in one `refs_lock` section (690c2accacb1a), because the unmount check in `invalidate_and_check_btree_folios()` relies on it.
- `btrfs_init_new_buffer()` can get an eb that a freed block left behind: it resets generation, `STALE`, `DIRTY` and `ZONED_ZEROOUT`, clears only the header, and records the range in `dirty_pages` (log trees: `dirty_log_pages`, one bit for each of two log transactions). The commit writes only recorded ranges, so **a block may be dirtied only if it was allocated in this transaction**. `btrfs_mark_buffer_dirty()` needs the write lock and aborts on a generation mismatch.
- A failed write clears `UPTODATE`, sets `WRITE_ERR` (reads of the eb then fail with -EIO) and sets `BTRFS_FS_BTREE_ERR` or the log's error bit, which makes the commit or log sync fail.
- When nodesize is less than the page size (`btrfs_meta_is_subpage()`), `folio->private` is a `btrfs_folio_state` that several ebs share, counted by `eb_refs` under the mapping's `i_private_lock`; otherwise it is the eb. Metadata code must use the `btrfs_meta_folio_*()` helpers, which cover both cases.
- 7.3: searches allocate ebs with GFP_NOWAIT under tree locks; on failure `struct btrfs_eb_prealloc` records `needs_prealloc`, and the search drops its locks, allocates with NOFAIL and restarts (368f20e65afa4, 6b338068ac373). A function that fills a `btrfs_eb_prealloc` ahead with `btrfs_init_eb_prealloc()` must call `btrfs_free_eb_prealloc()` on every exit.

### Clearing and freeing a block

- Order: `btrfs_clear_buffer_dirty()` under the write lock, remove the pointer to the block, `btrfs_free_tree_block()`, `free_extent_buffer_stale()`. The block may be unlocked at any point after the first step, but you need a reference of your own until the last one, and the header must stay intact until `btrfs_free_tree_block()` has read it.
- `btrfs_clear_buffer_dirty()` does nothing if the block's generation isn't the transaction's. On zoned filesystems it leaves the block dirty and sets `ZONED_ZEROOUT`: zeros are written in its place, to keep the write pointer moving in order, and the eb's contents stay as they are. 7.3 also drops dirty zoned metadata that nothing will write after an abort or at unmount (3cbcc099b4d42, 7636e0b45c1d3).
- `btrfs_free_tree_block()` queues a delayed ref drop, except for log trees. If the block is from this transaction, this was the last ref, and `check_ref_cleanup()` could cancel its delayed refs, its space becomes reusable at once, unless it was `WRITTEN`, the tree mod log has users, or the filesystem is zoned: then it is pinned until the commit.

### Writeback inhibition (7.3)

- Writing a block in the middle of a transaction forces another COW of it. So `btrfs_force_cow_block()` and `should_cow_block()` call `btrfs_inhibit_eb_writeback()`, which takes a reference and raises `eb->writeback_inhibitors`. The handle remembers at most `BTRFS_INHIBITED_EBS_SLOTS` (8) of them and evicts older ones.
- `lock_extent_buffer_for_io()` skips inhibited ebs only for `WB_SYNC_NONE`. `WB_SYNC_ALL` must write them, because `btrfs_sync_log()` writes log tree blocks that handles which are still open may inhibit. Inhibition is an optimisation: no correctness argument may depend on it.
- `btrfs_uninhibit_all_eb_writeback()` must run before a handle is freed, or ebs leak and stay unwritten in the background. Nothing may COW with the handle after that.

## Reading and validating

- Every reader passes a `struct btrfs_tree_parent_check` with what the parent says: level, `transid`, first key (if `has_first_key`), owner. Fill in all that you know: a field that is left out is a check that doesn't happen (`transid` 0 and owner 0 mean "skip").
- `btrfs_validate_extent_buffer()` checks, in order: bytenr, fsid, level below `BTRFS_MAX_LEVEL`, checksum, expected level, transid, first key, owner, then the contents with `btrfs_check_leaf()` or `btrfs_check_node()`. The owner check skips log and reloc roots, and for subvolume trees only requires some subvolume's id, because snapshots share blocks. `btrfs_read_extent_buffer()` tries the other mirrors and repairs the first bad one.
- For a block that is already `UPTODATE`, less is checked, and never the owner:
  - 6.18: `read_extent_buffer_pages_nowait()` returns 0 without checks. Callers of `btrfs_buffer_uptodate()` compare the transid, and only `read_block_for_search()` also calls `btrfs_verify_level_key()`.
  - 7.3 (f04c6475c2db7): `btrfs_buffer_uptodate()` also checks level and first key if it is given a parent check, and a mismatch is -EUCLEAN. `read_extent_buffer_pages_nowait()` uses it, but without the transid.
  - `btrfs_verify_level_key()` compares the first key only for blocks whose generation is at most the last committed one: a newer block can be changing under its lock.
  - `btrfs_buffer_uptodate()` returns 1, 0 or a negative errno, so test for `> 0`. On a transid mismatch it clears `UPTODATE` and returns 0; 6.18 with `atomic` set returns -EAGAIN and changes nothing.
- A reader that finds `READING` set waits for the other read, which ran with the other reader's parent check, not with its own.
- `btree_csum_one_bio()` runs the tree-checker again before each write, and fails the write, and so the commit, if the contents are bad or the generation isn't newer than the last commit. A tree-checker error at write time means that memory was corrupted or that code in this transaction built a bad leaf.
