-- A pending edit may carry no field changes at all.
--
-- WHY. Task 5 made a gallery image added to an approved profile born pending,
-- and made the edit apply stamp it. But a gallery upload creates no
-- talent_profile_edits row, so a photo-only change had nothing for a reviewer
-- to approve: the image stayed invisible indefinitely, and if the talent later
-- changed their bio, approving that bio diff silently published a photo the
-- reviewer never saw. That is the 2026-11-21 Canned problem in a new shape.
--
-- Praveen, 2026-12-12: a photo-only change creates a pending edit of its own,
-- with no field diff. One slot per talent still covers everything, so an image
-- uploaded while an edit is already pending simply joins it -- the edit itself
-- is not modified, which keeps the 2026-12-10 rule that a submitted edit is
-- frozen.
--
-- proposed therefore means "the field changes, which may be none", not "the
-- change". The images pending for that talent are the rest of it.

alter table public.talent_profile_edits
  drop constraint talent_profile_edits_proposed_shape;

alter table public.talent_profile_edits
  add constraint talent_profile_edits_proposed_shape
  check (jsonb_typeof(proposed) = 'object');

comment on column public.talent_profile_edits.proposed is
  'The proposed field changes, keyed by profiles_talent column. May be an empty object for a media-only edit: the pending images in talent_media are then the whole of the change.';

-- The apply skips the column write when there is nothing to write, and still
-- stamps the images and clears the slot. The review-tier column list is read
-- only when there are keys to check against it, so a media-only approval does
-- not fail on an unrelated missing trigger.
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
    select string_agg(quote_ident(k), ', ' order by k) into v_cols
      from pg_catalog.jsonb_object_keys(v_proposed) as k;

    -- Null means proposed was '{}': a media-only edit. Nothing to validate
    -- and nothing to write to profiles_talent.
    if v_cols is not null then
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

      v_sql := format(
        'update public.profiles_talent set (%s) = '
        '(select %s from pg_catalog.jsonb_populate_record('
        'null::public.profiles_talent, $1)) where id = $2',
        v_cols, v_cols);
      execute v_sql using v_proposed, p_talent_id;
    end if;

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