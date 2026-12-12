-- Give a pending edit its own identity, and key reviewer decisions on that
-- instead of on a timestamp.
--
-- WHY. talent_edit_decisions was unique on
-- (talent_id, approver_id, submitted_at), which made a timestamp do identity
-- work. now() is the TRANSACTION timestamp, so two edits written inside one
-- transaction share it exactly — caught by the behavioural harness, which
-- runs a whole lifecycle in one transaction and found a reviewer blocked from
-- deciding on a second edit because they had decided on the first.
--
-- Production was not affected, because each edit there is submitted, decided
-- and applied in separate requests. But the replay-protection argument rested
-- on submitted_at being unique per edit, which made it rest on clock
-- resolution rather than on identity. An id removes the question.
--
-- Done now because both tables are empty: no backfill, and no story needed
-- about which existing decisions belong to which edit. The same change in a
-- month would need both.

alter table public.talent_profile_edits
  add column id uuid not null default gen_random_uuid();

alter table public.talent_profile_edits
  add constraint talent_profile_edits_id_key unique (id);

comment on column public.talent_profile_edits.id is
  'Identity of this submission. A withdrawn-and-resubmitted edit gets a new one, so approvals recorded against the old edit can never count toward the new one.';

-- Pinned on insert for exactly the reason submitted_at is: a caller who could
-- choose the id could reuse one that already carries an approval, which is the
-- replay this guards against.
create or replace function public.pin_talent_profile_edit_on_insert()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  new.id               := pg_catalog.gen_random_uuid();
  new.submitted_at     := now();
  new.status           := 'pending';
  new.rejection_reason := null;
  new.rejection_note   := null;
  return new;
end;
$$;

revoke all on function public.pin_talent_profile_edit_on_insert() from public;
revoke all on function public.pin_talent_profile_edit_on_insert() from anon;
revoke all on function public.pin_talent_profile_edit_on_insert() from authenticated;

-- ── Re-key the decisions ───────────────────────────────────────────────────
-- NOT NULL with no default is safe: the table is empty.
alter table public.talent_edit_decisions
  add column edit_id uuid not null;

alter table public.talent_edit_decisions
  drop constraint talent_edit_decisions_one_per_edit;

alter table public.talent_edit_decisions
  add constraint talent_edit_decisions_one_per_edit unique (edit_id, approver_id);

comment on column public.talent_edit_decisions.edit_id is
  'talent_profile_edits.id of the edit decided on. Deliberately not a foreign key: the edit row is deleted once applied, and this record must outlive it.';

comment on column public.talent_edit_decisions.submitted_at is
  'When the edit was submitted. Informational since edit_id became the key, and kept because the edit row does not survive being applied.';

-- ── The function, re-pointed at edit_id ────────────────────────────────────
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
  v_edit_id     uuid;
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

  select e.id, e.submitted_at, e.proposed, e.status
    into v_edit_id, v_submitted, v_proposed, v_edit_status
    from public.talent_profile_edits e
   where e.talent_id = p_talent_id for update;
  if not found then
    raise exception 'There is no pending edit for this talent.' using errcode = '42704';
  end if;

  if v_edit_status <> 'pending' then
    raise exception 'This edit has already been %.', v_edit_status
      using errcode = '42501';
  end if;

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
      (talent_id, approver_id, edit_id, submitted_at, decision, reason, note)
    values
      (p_talent_id, p_approver, v_edit_id, v_submitted, p_decision,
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
   where d.edit_id  = v_edit_id
     and d.decision = 'approve';

  if v_count >= v_required then
    v_review_cols := public.talent_review_tier_columns();
    if v_review_cols is null then
      raise exception
        'Cannot apply an edit: the review-tier column list could not be read.'
        using errcode = '55000',
              hint = 'zx_guard_talent_review_tier on profiles_talent is missing or renamed.';
    end if;

    select array_agg(k) into v_bad
      from pg_catalog.jsonb_object_keys(v_proposed) as k
     where k <> all(v_review_cols);
    if v_bad is not null then
      raise exception 'This edit contains fields that are not review-tier: %.',
        array_to_string(v_bad, ', ')
        using errcode = '22023';
    end if;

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