-- A replacement feature photo waits at a staging slot, so the live one stays
-- public until the replacement is approved.
--
-- THE PROBLEM. ProfileEditor replaces a feature photo by deleting the old one
-- and then uploading the new one -- it has to, because uq_talent_media_slot is
-- UNIQUE (talent_id, sort_order) and both cannot hold slot 2 at once. After
-- Task 5 that meant: the old photo, which is public, is deleted with no
-- review, and the new one is born pending and invisible. The slot went blank
-- on the public profile for as long as review took. That is the going-dark
-- outcome D-033 point 4 exists to prevent, arriving through the replace path.
--
-- THE CONVENTION. A feature photo awaiting review is stored at
-- sort_order = 100 + slot. The live photo keeps slot 0, 1 or 2 and stays
-- public. On approval the live row is deleted and the staged row moves down
-- into the slot it was always meant for.
--
-- 100 is duplicated in process-upload (Talent_Interface), which is where the
-- offset is applied on insert. The two have no shared module. If it changes
-- here, change it there in the same PR.
--
-- WHY THE FUNCTION RETURNS superseded_public_ids. Deleting the replaced row
-- leaves its Cloudinary asset with nothing pointing at it, and cloudinary-delete
-- proves ownership from a stored row -- so once the row is gone the asset is
-- unreachable and bills forever. Postgres cannot call Cloudinary. The apply is
-- the only place that knows which assets were superseded, so it reports them
-- and review-talent-edit destroys them.
--
-- The return type changes, so the function is dropped and recreated rather
-- than replaced. Grants are re-applied below.

drop function if exists public.record_talent_edit_review(
  uuid, uuid, text, public.talent_rejection_reason, text);

create function public.record_talent_edit_review(
  p_talent_id uuid,
  p_approver  uuid,
  p_decision  text,
  p_reason    public.talent_rejection_reason default null,
  p_note      text default null
)
returns table(
  approvals_now          integer,
  approvals_required     integer,
  applied                boolean,
  superseded_public_ids  text[]
)
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_required constant integer := 2;
  v_staging_offset constant integer := 100;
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
  v_superseded  text[]  := '{}';
  v_staged      record;
  v_old         record;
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
    return query select 0, v_required, false, '{}'::text[];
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

    -- Staged feature photos move into their real slots. This runs BEFORE the
    -- blanket stamp below, which would otherwise approve them where they sit
    -- and leave the replaced photo live alongside them.
    for v_staged in
      select m.id, (m.sort_order - v_staging_offset) as target
        from public.talent_media m
       where m.talent_id   = p_talent_id
         and m.approved_at is null
         and m.media_type  = 'profile_photo'
         and m.sort_order >= v_staging_offset
       order by m.sort_order
    loop
      -- The photo being replaced, if there is one. A staged photo filling a
      -- slot that was empty supersedes nothing, and the loop simply finds no
      -- row.
      for v_old in
        select m.id, m.cloudinary_public_id
          from public.talent_media m
         where m.talent_id  = p_talent_id
           and m.media_type = 'profile_photo'
           and m.sort_order = v_staged.target
      loop
        v_superseded := v_superseded || v_old.cloudinary_public_id;
        delete from public.talent_media where id = v_old.id;
      end loop;

      -- Delete first, then move: uq_talent_media_slot would refuse both rows
      -- in the slot at once.
      update public.talent_media
         set sort_order  = v_staged.target,
             approved_at = now()
       where id = v_staged.id;
    end loop;

    -- Everything else still pending for this talent goes live with the edit.
    update public.talent_media
       set approved_at = now()
     where talent_id = p_talent_id and approved_at is null;

    delete from public.talent_profile_edits where talent_id = p_talent_id;
    v_applied := true;
  end if;

  return query select v_count, v_required, v_applied, v_superseded;
end;
$$;

revoke all on function public.record_talent_edit_review(uuid, uuid, text, public.talent_rejection_reason, text) from public;
revoke all on function public.record_talent_edit_review(uuid, uuid, text, public.talent_rejection_reason, text) from anon;
revoke all on function public.record_talent_edit_review(uuid, uuid, text, public.talent_rejection_reason, text) from authenticated;
grant execute on function public.record_talent_edit_review(uuid, uuid, text, public.talent_rejection_reason, text) to service_role;