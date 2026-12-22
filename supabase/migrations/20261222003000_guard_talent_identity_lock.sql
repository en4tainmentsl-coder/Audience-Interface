-- Locks the verified identity columns on talent_identity once the owning
-- profile is approved.
--
-- D-060 puts nic_hash, nic_last_four, nic_front_public_id, nic_back_public_id
-- and nic_storage_bucket in the `locked` tier -- "not editable through the app
-- at all" once approved -- and the rule that an edit review carries no KYC
-- re-check rests on that being true. Until now it was true only in the En410
-- form (ProfileEditor.tsx:492), which is not enforcement: submit-nic:150 and
-- upload-document:248 both write these columns with no status check, so an
-- approved talent could replace the NIC that two reviewers verified while
-- kyc_status stayed 'verified'.
--
-- WHY THIS DOES NOT EXEMPT service_role, UNLIKE guard_talent_review_tier.
-- That guard returns early when auth.uid() is null because
-- record_talent_edit_review and process-upload legitimately write
-- profiles_talent CONTENT columns as service_role. There is no equivalent
-- here. process-upload does not write this table at all -- upload-document is
-- deliberately its only writer (see that file's header) -- and the only
-- service_role writers of these columns are submit-nic and upload-document,
-- which are the paths being closed. A uid test would also guard nothing:
-- talent_identity has no UPDATE policy for authenticated, so a talent session
-- cannot reach this trigger. Do not "align" this with the sibling guard.
--
-- WHY THE RULE IS "NO NEW NON-NULL VALUE" RATHER THAN "IMMUTABLE".
-- PDPA s.16 erasure nulls these columns from two places. anonymise_talent sets
-- all four to null in the same UPDATE as kyc_deletion_requested_at, but
-- erase-talent nulls nic_front_public_id and nic_back_public_id one at a time
-- BEFORE calling it, as each R2 object is confirmed deleted
-- (erase-talent/index.ts:201; the ordering is explained at :10-15 -- the keys
-- must still be readable to delete the objects). A guard keyed on
-- kyc_deletion_requested_at would therefore reject erasure's own cleanup --
-- the same class of defect 20261219154500 had to fix on the CHECK constraint.
-- Allowing any transition to NULL sidesteps ordering entirely: tampering
-- always writes a value, erasure only ever clears one.

create or replace function public.guard_talent_identity_lock()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  locked_cols text[] := tg_argv[0]::text[];
  blocked     text[] := '{}';
  v_approved  boolean;
  k           text;
begin
  -- SECURITY DEFINER so the approval lookup is never narrowed by the caller's
  -- RLS view, matching enforce_talent_approval_threshold. A missing profile
  -- row (impossible under the FK) reads as not approved and lets the write by.
  select (t.approval_status = 'approved')
    into v_approved
    from public.profiles_talent t
   where t.id = new.talent_id;

  if coalesce(v_approved, false) is not true then
    return new;
  end if;

  if coalesce(current_setting('en4.admin_override', true), '') = 'on' then
    return new;
  end if;

  for k in select jsonb_object_keys(to_jsonb(new)) loop
    if k = any(locked_cols)
       and (to_jsonb(old) -> k) is distinct from (to_jsonb(new) -> k)
       and (to_jsonb(new) -> k) <> 'null'::jsonb then
      blocked := blocked || k;
    end if;
  end loop;

  if array_length(blocked, 1) > 0 then
    raise exception
      'Verified identity fields cannot be changed once a profile is approved: %.',
      array_to_string(blocked, ', ')
      using errcode = '42501',
            hint = 'Identity is fixed after verification. Contact En4tainment to change it.';
  end if;

  return new;
end;
$$;

-- The column list is a trigger argument rather than written into the function,
-- matching guard_talent_review_tier and enforce_directus_column_scope, so
-- D-060 stays the single authority and a tier change is a one-line migration.
drop trigger if exists zx_guard_identity_lock on public.talent_identity;

create trigger zx_guard_identity_lock
before update on public.talent_identity
for each row
execute function public.guard_talent_identity_lock(
  '{nic_hash,nic_last_four,nic_front_public_id,nic_back_public_id,nic_storage_bucket}'
);

-- anon and authenticated must be named explicitly: revoking from public does
-- not remove the EXECUTE that Supabase's default privileges grant them by name
-- (the rate_config_at lesson, 2026-10-26).
revoke all on function public.guard_talent_identity_lock() from public;
revoke all on function public.guard_talent_identity_lock() from anon;
revoke all on function public.guard_talent_identity_lock() from authenticated;
