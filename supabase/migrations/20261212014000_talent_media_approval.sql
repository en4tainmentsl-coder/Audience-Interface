-- Gallery images join the review regime. An image added to an APPROVED
-- profile is not public until two reviewers approve the edit it belongs to.
--
-- WHY A TRIGGER DECIDES THE INITIAL VALUE, not a column default.
-- Verified live 2026-12-12: Trap's three images were uploaded 2026-10-01 and
-- the profile was approved 2026-10-24, so its whole gallery predates its
-- approval. A plain null default would hide the gallery of every performer
-- who uploads before going live -- which is exactly the outage this feature
-- exists to avoid, arriving from the other direction.
--
-- The rule instead: an image uploaded while the profile is NOT yet approved
-- is born approved, because the initial 2-of-3 review looks at the whole
-- profile including its photos. An image added AFTER approval is born
-- pending, because nobody has seen it. In a trigger rather than in
-- process-upload so it holds whatever does the insert.

alter table public.talent_media add column approved_at timestamptz;

comment on column public.talent_media.approved_at is
  'When this image became publicly visible. Null means it is waiting on review. Set by trigger at insert, or by record_talent_edit_review when the edit carrying it is approved.';

-- Praveen 2026-12-10: backfill the existing rows as approved. Accepted
-- knowingly -- this includes the two images added to Canned unreviewed on
-- 2026-11-21, which are the evidence this whole design was written from. The
-- alternative was hiding them until someone reviewed them.
update public.talent_media set approved_at = now() where approved_at is null;

create or replace function public.set_talent_media_approval_on_insert()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_status public.approval_status;
begin
  select t.approval_status into v_status
    from public.profiles_talent t where t.id = new.talent_id;

  -- Unknown talent: leave it pending and let the foreign key complain.
  if v_status is distinct from 'approved' then
    new.approved_at := now();
  else
    new.approved_at := null;
  end if;

  return new;
end;
$$;

revoke all on function public.set_talent_media_approval_on_insert() from public;
revoke all on function public.set_talent_media_approval_on_insert() from anon;
revoke all on function public.set_talent_media_approval_on_insert() from authenticated;

create trigger a_set_talent_media_approval
  before insert on public.talent_media
  for each row execute function public.set_talent_media_approval_on_insert();

-- A talent must not be able to approve their own image. talent_media_manage_own
-- is an ALL policy, so without this the flag is self-settable and the gate is
-- decoration.
create or replace function public.pin_talent_media_approval_on_update()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if auth.uid() is not null
     and auth.uid() = (select t.user_id from public.profiles_talent t
                        where t.id = old.talent_id)
     and coalesce(current_setting('en4.admin_override', true), '') <> 'on' then
    new.approved_at := old.approved_at;
  end if;
  return new;
end;
$$;

revoke all on function public.pin_talent_media_approval_on_update() from public;
revoke all on function public.pin_talent_media_approval_on_update() from anon;
revoke all on function public.pin_talent_media_approval_on_update() from authenticated;

create trigger z_pin_talent_media_approval
  before update on public.talent_media
  for each row execute function public.pin_talent_media_approval_on_update();

-- ── The public gate, in RLS rather than in a frontend query ────────────────
-- Was: USING (true) for anon and authenticated, so every row was world
-- readable regardless of approval. A filter in ArtistDetail.tsx would have
-- left pending images readable by anyone holding the anon key.
--
-- The owner still sees their own pending images through talent_media_manage_own,
-- which is a permissive ALL policy -- permissive policies are OR'd, so no
-- extra policy is needed for that.
drop policy talent_media_public_read on public.talent_media;

create policy talent_media_public_read
  on public.talent_media
  for select to anon, authenticated
  using (approved_at is not null);

-- anon held DELETE, INSERT, UPDATE and TRUNCATE here. RLS refuses the first
-- three; TRUNCATE is not subject to RLS at all. Same lesson as user_consents
-- and 6j7Q3P5JqJ84F3pr, which covered bookings, payments and quotes but not
-- this table.
revoke all on public.talent_media from anon;
grant select on public.talent_media to anon;

revoke all on public.talent_media from authenticated;
grant select, insert, update, delete on public.talent_media to authenticated;

-- ── The apply stamps the images the edit carried ───────────────────────────
-- Under the one-pending-edit rule (Praveen 2026-12-10), any unapproved image
-- on an approved profile belongs to the edit currently under review, so the
-- apply can stamp them without needing a link column.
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

    -- Images added since the profile was approved go live with the edit.
    update public.talent_media
       set approved_at = now()
     where talent_id = p_talent_id and approved_at is null;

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
