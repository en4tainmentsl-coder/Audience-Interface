-- Fix: anonymise_talent() cannot complete for any talent past kyc_status 'pending'.
--
-- anonymise_talent() is the PDPA s.16 erasure path. When kyc_legal_hold is false
-- (it defaults to false) it nulls nic_hash, nic_last_four, nic_front_public_id
-- and nic_back_public_id -- but never changes kyc_status. The constraint
-- talent_identity_complete_when_submitted_check requires kyc_status = 'pending'
-- OR all four columns non-null, so clearing the NIC columns on a 'submitted',
-- 'verified' or 'rejected' row makes the row violate its own constraint and the
-- function raises 23514.
--
-- Verified behaviourally 2026-12-19 against production, rolled back:
--   verified (Trap)   -> 23514 talent_identity_complete_when_submitted_check
--   rejected (Canned) -> 23514 talent_identity_complete_when_submitted_check
--   pending  (Test)   -> completed, 4 objects queued
--
-- Fix: allow the NIC columns to be null once the row carries its erasure marker.
-- kyc_deletion_requested_at is set by anonymise_talent() in the same UPDATE, and
-- [V] 2026-12-19 it is the ONLY function in any non-system schema that writes
-- that column -- so the escape clause cannot be reached by anything else.
--
-- Todoist 6jCf8cQWfcxvGxqX

alter table public.talent_identity
  drop constraint if exists talent_identity_complete_when_submitted_check;

alter table public.talent_identity
  add constraint talent_identity_complete_when_submitted_check
  check (
    kyc_status = 'pending'::kyc_status
    or kyc_deletion_requested_at is not null
    or (
          nic_hash            is not null
      and nic_last_four       is not null
      and nic_front_public_id is not null
      and nic_back_public_id  is not null
    )
  );

-- Drop the redundant sibling rather than widening it too.
--
-- talent_identity_verified_requires_hash fails only when kyc_status = 'verified'
-- AND (nic_hash IS NULL OR nic_last_four IS NULL) -- and in that state the
-- four-column test above fails as well, so it forbids nothing that the other
-- constraint does not already forbid. It cannot be left untouched, though:
-- once the deletion escape is in place a verified+erased row passes the new
-- constraint and would still fail this one. Adding the same clause to both
-- would restore the redundancy with two constraints to keep in step, and
-- parallel lists diverging is a documented failure mode on this project.

alter table public.talent_identity
  drop constraint if exists talent_identity_verified_requires_hash;