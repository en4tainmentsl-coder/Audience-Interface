-- Reviewer decisions on a pending profile edit, and the function that applies
-- one once two reviewers have approved it. The heart of D-033 point 4.
--
-- WHY NOT talent_approvals. That table is unique on
-- (talent_id, approver_id, review_cycle) and is never deleted. An edit that is
-- withdrawn and resubmitted would reuse the live row's cycle, so an earlier
-- reviewer's approval would count toward content they never saw, and a
-- reviewer who had already decided could not decide again. Keying on the
-- edit's own submitted_at avoids both: a withdrawn edit's timestamp never
-- recurs, because talent_profile_edits stamps it from now() on every insert.
-- talent_approvals keeps its single job: initial approval of a whole profile.

create table public.talent_edit_decisions (
  id           uuid primary key default gen_random_uuid(),
  talent_id    uuid not null references public.profiles_talent(id) on delete cascade,
  approver_id  uuid not null references public.profiles_users(id),
  -- The edit this decision is about: talent_profile_edits.submitted_at.
  -- Not a foreign key, because the edit row is deleted once applied and the
  -- decision must outlive it as the audit record.
  submitted_at timestamptz not null,
  decision     text not null,
  reason       public.talent_rejection_reason,
  note         text,
  decided_at   timestamptz not null default now(),

  constraint talent_edit_decisions_decision_check
    check (decision in ('approve', 'reject')),

  constraint talent_edit_decisions_reason_shape
    check (
      (decision = 'approve' and reason is null)
      or
      (decision = 'reject'  and reason is not null)
    ),

  -- One decision per reviewer per edit.
  constraint talent_edit_decisions_one_per_edit
    unique (talent_id, approver_id, submitted_at)
);

comment on table public.talent_edit_decisions is
  'Append-only record of reviewer decisions on pending profile edits, keyed by the edit''s submitted_at. Survives the edit row it describes.';

-- Append-only. UPDATE is refused outright; DELETE is deliberately NOT blocked,
-- because erase-talent relies on the cascade from profiles_talent and a
-- blocked delete would break PDPA erasure.
create or replace function public.talent_edit_decisions_no_update()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  raise exception
    'talent_edit_decisions is append-only; a recorded decision cannot be changed.'
    using errcode = '42501',
          hint = 'Withdraw the edit and resubmit it to start a fresh round.';
end;
$$;

revoke all on function public.talent_edit_decisions_no_update() from public;
revoke all on function public.talent_edit_decisions_no_update() from anon;
revoke all on function public.talent_edit_decisions_no_update() from authenticated;

create trigger z_no_update
  before update on public.talent_edit_decisions
  for each row execute function public.talent_edit_decisions_no_update();

alter table public.talent_edit_decisions enable row level security;
alter table public.talent_edit_decisions force  row level security;

create policy service_role_full_access
  on public.talent_edit_decisions
  for all to service_role using (true) with check (true);

-- Matches talent_approvals_admin_select: reviewers read through role = 'admin'.
create policy talent_edit_decisions_admin_select
  on public.talent_edit_decisions
  for select to authenticated
  using (exists (select 1 from public.profiles_users u
                  where u.id = auth.uid() and u.role = 'admin'));

revoke all on public.talent_edit_decisions from anon;
revoke all on public.talent_edit_decisions from authenticated;
grant select on public.talent_edit_decisions to authenticated;

-- Directus reads the signature count for the review panel; it writes nothing.
revoke insert, update, delete on public.talent_edit_decisions from nocobase_admin;

-- ── The tier list, read from the guard rather than copied ──────────────────
-- D-060 says the register is the single authority and that the trigger
-- argument and the application must both DERIVE from it rather than keep
-- their own copies. So this reads the exact array the guard enforces. If the
-- guard is ever renamed, this returns null and the caller raises rather than
-- silently accepting every key.
create or replace function public.talent_review_tier_columns()
returns text[]
language sql
stable
set search_path = ''
as $$
  select (string_to_array(encode(t.tgargs, 'escape'), '\000'))[1]::text[]
    from pg_catalog.pg_trigger t
    join pg_catalog.pg_class c on c.oid = t.tgrelid
    join pg_catalog.pg_namespace n on n.oid = c.relnamespace
   where n.nspname = 'public'
     and c.relname = 'profiles_talent'
     and t.tgname  = 'zx_guard_talent_review_tier'
     and not t.tgisinternal;
$$;

revoke all on function public.talent_review_tier_columns() from public;
revoke all on function public.talent_review_tier_columns() from anon;
revoke all on function public.talent_review_tier_columns() from authenticated;

-- ── The decision and apply function ────────────────────────────────────────
-- Mirrors record_talent_review_as: identity is passed in by the Edge Function
-- from the caller's verified session, and EXECUTE is granted to service_role
-- only, so nothing reachable over PostgREST can record a signature.
--
-- NO NIC-SIGHTING GATE, unlike the initial-approval path. Praveen 2026-12-10:
-- identity fields are locked once approved (enforced by
-- zx_guard_talent_review_tier), so nothing an edit can touch could invalidate
-- the verification, and dragging a reviewer through the document viewer to
-- approve a bio correction would write sensitive-asset access rows for nothing.
create or replace function public.record_talent_edit_review(
  p_talent_id uuid,
  p_approver  uuid,
  p_decision  text,
  p_reason    public.talent_rejection_reason default null,
  p_note      text default null
)
returns table(approvals_now integer, approvals_required integer, applied boolean)
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_required constant integer := 2;
  v_status      public.approval_status;
  v_submitted   timestamptz;
  v_proposed    jsonb;
  v_edit_status text;
  v_review_cols text[];
  v_bad         text[];
  v_cols        text;
  v_sql         text;
  v_count       integer := 0;
  v_applied     boolean := false;
begin
  if p_decision not in ('approve', 'reject') then
    raise exception 'Decision must be approve or reject.' using errcode = '22023';
  end if;

  if p_approver is null then
    raise exception 'No reviewer identity on this call.' using errcode = '42501';
  end if;

  if not exists (select 1 from public.reviewers r
                  where r.user_id = p_approver and r.revoked_at is null) then
    raise exception 'Only a named reviewer may decide a profile edit.'
      using errcode = '42501',
            hint = 'Reviewers live in public.reviewers, which is not the same as role = admin.';
  end if;

  -- Lock the profile, then the edit. Two reviewers approving at the same
  -- moment serialise here, so the apply runs once.
  select t.approval_status into v_status
    from public.profiles_talent t where t.id = p_talent_id for update;
  if not found then
    raise exception 'No such talent profile.' using errcode = '42704';
  end if;

  select e.submitted_at, e.proposed, e.status
    into v_submitted, v_proposed, v_edit_status
    from public.talent_profile_edits e
   where e.talent_id = p_talent_id for update;
  if not found then
    raise exception 'There is no pending edit for this talent.' using errcode = '42704';
  end if;

  if v_edit_status <> 'pending' then
    raise exception 'This edit has already been %.', v_edit_status
      using errcode = '42501';
  end if;

  -- The profile must still be approved. A reviewer may have rejected the whole
  -- profile from the initial-approval panel while this edit was waiting, and
  -- applying it then would write content onto a profile under re-review.
  if v_status <> 'approved' then
    raise exception 'This profile is % and is not in the edit-review path.', v_status
      using errcode = '42501',
            hint = 'An unapproved profile goes through the initial approval panel.';
  end if;

  if p_decision = 'reject' then
    if p_reason is null then
      raise exception 'A rejection reason is required.' using errcode = '22023';
    end if;
    if p_reason in ('other', 'incomplete_profile')
       and (p_note is null or btrim(p_note) = '') then
      raise exception
        'A note is required for this reason — the talent cannot act on it otherwise.'
        using errcode = '22023';
    end if;
  end if;

  begin
    insert into public.talent_edit_decisions
      (talent_id, approver_id, submitted_at, decision, reason, note)
    values
      (p_talent_id, p_approver, v_submitted, p_decision,
       case when p_decision = 'reject' then p_reason else null end,
       nullif(btrim(coalesce(p_note, '')), ''));
  exception when unique_violation then
    raise exception 'You have already recorded a decision on this edit.'
      using errcode = '23505', hint = 'One decision per reviewer per edit.';
  end;

  if p_decision = 'reject' then
    update public.talent_profile_edits
       set status           = 'rejected',
           rejection_reason = p_reason,
           rejection_note   = nullif(btrim(coalesce(p_note, '')), '')
     where talent_id = p_talent_id;
    return query select 0, v_required, false;
    return;
  end if;

  select count(distinct d.approver_id) into v_count
    from public.talent_edit_decisions d
    join public.reviewers r
      on r.user_id = d.approver_id and r.revoked_at is null
   where d.talent_id    = p_talent_id
     and d.submitted_at = v_submitted
     and d.decision     = 'approve';

  if v_count >= v_required then
    v_review_cols := public.talent_review_tier_columns();
    if v_review_cols is null then
      raise exception
        'Cannot apply an edit: the review-tier column list could not be read.'
        using errcode = '55000',
              hint = 'zx_guard_talent_review_tier on profiles_talent is missing or renamed.';
    end if;

    -- A key outside the review tier is a bug upstream, not something to drop
    -- quietly. Raising keeps the edit pending so it can be fixed.
    select array_agg(k) into v_bad
      from pg_catalog.jsonb_object_keys(v_proposed) as k
     where k <> all(v_review_cols);
    if v_bad is not null then
      raise exception 'This edit contains fields that are not review-tier: %.',
        array_to_string(v_bad, ', ')
        using errcode = '22023';
    end if;

    -- jsonb_populate_record casts each key to its real column type, so a
    -- bigint or uuid field applies correctly. Proven against production
    -- before this migration was written.
    select string_agg(quote_ident(k), ', ' order by k) into v_cols
      from pg_catalog.jsonb_object_keys(v_proposed) as k;

    v_sql := format(
      'update public.profiles_talent set (%s) = '
      '(select %s from pg_catalog.jsonb_populate_record('
      'null::public.profiles_talent, $1)) where id = $2',
      v_cols, v_cols);
    execute v_sql using v_proposed, p_talent_id;

    delete from public.talent_profile_edits where talent_id = p_talent_id;
    v_applied := true;
  end if;

  return query select v_count, v_required, v_applied;
end;
$$;

revoke all on function public.record_talent_edit_review(uuid, uuid, text, public.talent_rejection_reason, text) from public;
revoke all on function public.record_talent_edit_review(uuid, uuid, text, public.talent_rejection_reason, text) from anon;
revoke all on function public.record_talent_edit_review(uuid, uuid, text, public.talent_rejection_reason, text) from authenticated;
grant execute on function public.record_talent_edit_review(uuid, uuid, text, public.talent_rejection_reason, text) to service_role;