-- ═══════════════════════════════════════════════════════════════════════════
-- One outstanding queue row per object
--
-- pending_object_deletions is about to have TWO writers instead of one.
-- anonymise_talent queues an object whose database reference is still set.
-- erase-talent will now also queue an object it watched fail to delete.
--
-- For a failed R2 deletion both conditions hold at once: the key is still set
-- because erase-talent only clears keys for objects verified absent, AND
-- erase-talent saw the failure. Without a constraint the same surviving object
-- would be queued twice and retried twice.
--
-- PARTIAL, on deleted_at IS NULL, deliberately. A key may legitimately reappear
-- later: an erasure is closed out with deleted_at set, and nothing stops a
-- future upload being assigned the same public_id. Only OUTSTANDING rows are
-- unique, so history is never the thing that blocks a new queue entry.
--
-- Verified live immediately before writing this: the table holds 0 rows, and
-- its only indexes are the pkey and pending_object_deletions_outstanding_idx.
-- So this cannot fail on pre-existing duplicates.
-- ═══════════════════════════════════════════════════════════════════════════

create unique index if not exists pending_object_deletions_outstanding_unique
  on public.pending_object_deletions (store, object_key)
  where deleted_at is null;
  