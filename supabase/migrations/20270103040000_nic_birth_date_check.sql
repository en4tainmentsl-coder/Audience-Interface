-- A performer's date of birth must agree with their NIC number.
--
-- A Sri Lankan NIC number carries the holder's year and day of birth. Until now
-- nothing compared it with the date typed on the form, and the review panel did
-- not show that date, so someone under 18 could be listed by typing an older one.
-- Found 2027-01-02 while writing the impact assessment for the identity checks.
--
-- submit-nic does the comparison, because the raw number exists only there and is
-- never stored. It records the date of birth it matched. That is the date already
-- on the profile, so nothing new about the person is held.

alter table public.talent_identity
  add column nic_checked_dob        date,
  add column nic_dob_mismatch_count integer not null default 0,
  add column nic_dob_alerted_at     timestamptz;

comment on column public.talent_identity.nic_checked_dob is
  'The date of birth that agreed with the NIC number when submit-nic last accepted one. Null means never checked.';
comment on column public.talent_identity.nic_dob_mismatch_count is
  'How many times submit-nic refused a NIC number because it disagreed with the date of birth.';
comment on column public.talent_identity.nic_dob_alerted_at is
  'When alerts@ was last emailed about a mismatch. submit-nic sends at most one a day per performer.';

-- ── Only the Edge Functions write this table ────────────────────────────────
-- ti_insert_own let a signed-in performer create their own row with any values,
-- including a made-up hash and kyc_status 'verified', which would walk straight
-- past this check. The app never used it: submit-nic and upload-document both
-- write with the service role. Reading their own row is unchanged.
drop policy if exists ti_insert_own on public.talent_identity;
revoke insert, update on public.talent_identity from anon, authenticated;

-- ── Submission gate ─────────────────────────────────────────────────────────
-- Going into review only, not on approval: a profile already waiting for review
-- when this lands has never been checked, and must not become unapprovable.
--
-- SECURITY DEFINER so the lookup does not depend on who is submitting. Named to
-- run after the completeness gate, which reports a missing NIC in better words.
create or replace function public.require_nic_dob_match()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_checked date;
begin
  if new.date_of_birth is null then
    return new;  -- trg_require_talent_dob says so in better words.
  end if;

  select ti.nic_checked_dob into v_checked
    from public.talent_identity ti
   where ti.talent_id = new.id;

  if v_checked is distinct from new.date_of_birth then
    raise exception
      'Please enter your NIC number again, so we can check it against your date of birth.'
      using errcode = '23514';
  end if;

  return new;
end;
$$;

revoke all on function public.require_nic_dob_match() from public, anon, authenticated;

create trigger trg_require_nic_dob_match
  before update on public.profiles_talent
  for each row
  when (new.approval_status = 'pending_approval'
        and old.approval_status is distinct from new.approval_status)
  execute function public.require_nic_dob_match();

-- ── Locked with the rest of the identity ────────────────────────────────────
drop trigger zx_guard_identity_lock on public.talent_identity;
create trigger zx_guard_identity_lock
  before update on public.talent_identity
  for each row
  execute function public.guard_talent_identity_lock(
    '{nic_hash,nic_last_four,nic_front_public_id,nic_back_public_id,nic_storage_bucket,nic_checked_dob}');

-- ── Erasure ─────────────────────────────────────────────────────────────────
-- The result of a check means nothing without the number it was made on, and it
-- holds a date of birth. Clearing it here covers anonymise_talent and anything
-- else that clears the hash, now or later.
create or replace function public.clear_nic_check_with_hash()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  new.nic_checked_dob        := null;
  new.nic_dob_mismatch_count := 0;
  new.nic_dob_alerted_at     := null;
  return new;
end;
$$;

revoke all on function public.clear_nic_check_with_hash() from public, anon, authenticated;

create trigger y_clear_nic_check_with_hash
  before update on public.talent_identity
  for each row
  when (new.nic_hash is null
        and (old.nic_hash is not null or new.kyc_deletion_requested_at is not null))
  execute function public.clear_nic_check_with_hash();

-- ── What the review panel shows ─────────────────────────────────────────────
-- A function rather than a reviewer policy on talent_identity, which would also
-- hand over the hash and the document keys.
create or replace function public.reviewer_nic_check(p_talent_id uuid)
returns table (date_of_birth date, matches_nic boolean, blocked_attempts integer)
language plpgsql
stable
security definer
set search_path = ''
as $$
begin
  if not public.is_named_reviewer() then
    raise exception 'Only a named reviewer can see this.' using errcode = '42501';
  end if;

  return query
    select t.date_of_birth,
           coalesce(ti.nic_checked_dob = t.date_of_birth, false),
           coalesce(ti.nic_dob_mismatch_count, 0)
      from public.profiles_talent t
      left join public.talent_identity ti on ti.talent_id = t.id
     where t.id = p_talent_id;
end;
$$;

revoke all on function public.reviewer_nic_check(uuid) from public, anon;
grant execute on function public.reviewer_nic_check(uuid) to authenticated, service_role;
