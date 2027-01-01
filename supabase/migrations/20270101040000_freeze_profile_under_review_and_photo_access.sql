-- Nothing a reviewer has looked at may change before the decision is complete,
-- and a performer's photos are public only while the performer is.
--
-- Four gaps, found 2026-12-31 and 2027-01-01 by reading the live schema:
--
-- 1. BETWEEN THE TWO APPROVALS. En410 hides the form while a profile is
--    pending_approval, but nothing in the database did. A talent session could
--    still change the profile, and submit-nic, upload-document and
--    process-upload could still replace the NIC and the photos. The first
--    signature kept counting, so a profile could go live in a state its first
--    reviewer never saw. Same principle as the frozen pending edit
--    (Praveen, 2026-12-10), applied to the first approval.
-- 2. HIDDEN PROFILES' PHOTOS WERE WORLD READABLE. talent_media_public_read
--    tested only approved_at, and an image uploaded before approval is born
--    approved. Draft, pending, rejected and hidden performers' photos could
--    all be read with the anon key.
-- 3. A LIVE PHOTO COULD BE SWAPPED WITHOUT REVIEW. talent_media let a talent
--    session UPDATE any column of an approved row; only approved_at was pinned.
-- 4. THE PHOTO COLUMNS ON profiles_talent WERE WRITABLE BEFORE APPROVAL. A
--    session could store another performer's public_id as its own avatar, and
--    cloudinary-delete, which takes the stored row as proof of ownership,
--    would then destroy that performer's image. It could also store a URL
--    outside Cloudinary, whose content can change after approval.
--
-- The app needs none of the access removed here: every photo write goes
-- through an Edge Function running as service_role (both repos read
-- 2027-01-01).
--
-- en4.admin_override remains the bypass throughout, as in the sibling guards.

-- ── 1a. Profile fields ─────────────────────────────────────────────────────
-- Replaces the function only. The trigger and its D-060 column lists are
-- unchanged, and talent_review_tier_columns() still reads them from it.
create or replace function public.guard_talent_review_tier()
returns trigger
language plpgsql
set search_path = ''
as $$
declare
  review_cols text[] := tg_argv[0]::text[];
  locked_cols text[] := tg_argv[1]::text[];
  needs_review text[] := '{}';
  immutable_hit text[] := '{}';
  k text;
begin
  -- A talent repairing a draft or a rejected profile must stay free to edit.
  if old.approval_status not in ('approved', 'pending_approval') then
    return new;
  end if;

  -- Only the talent's own session. Directus is barred from these columns by
  -- z_directus_column_scope, and the service role applies approved edits. Read
  -- the header of 20261212003000 before changing this.
  if auth.uid() is null or auth.uid() <> old.user_id then
    return new;
  end if;

  if coalesce(current_setting('en4.admin_override', true), '') = 'on' then
    return new;
  end if;

  for k in select jsonb_object_keys(to_jsonb(new)) loop
    if (to_jsonb(old) -> k) is distinct from (to_jsonb(new) -> k) then
      if k = any(locked_cols) then
        immutable_hit := immutable_hit || k;
      elsif k = any(review_cols) then
        needs_review := needs_review || k;
      end if;
    end if;
  end loop;

  -- Under review, both tiers are frozen alike: a reviewer may already have
  -- signed for what is there.
  if old.approval_status = 'pending_approval' then
    if array_length(immutable_hit || needs_review, 1) > 0 then
      raise exception
        'Your profile is being reviewed, so it cannot be changed yet: %.',
        array_to_string(immutable_hit || needs_review, ', ')
        using errcode = '42501',
              hint = 'You can edit it again once the review is finished.';
    end if;
    return new;
  end if;

  -- Locked first: it is the harder no, and a caller changing both should hear
  -- the one they cannot resolve themselves.
  if array_length(immutable_hit, 1) > 0 then
    raise exception
      'These fields cannot be changed once a profile is approved: %.',
      array_to_string(immutable_hit, ', ')
      using errcode = '42501',
            hint = 'Identity fields are fixed after verification. Contact En4tainment to change them.';
  end if;

  if array_length(needs_review, 1) > 0 then
    raise exception
      'These changes need review before they go live: %.',
      array_to_string(needs_review, ', ')
      using errcode = '42501',
            hint = 'Submit them as a pending edit; the approved version stays live until two reviewers approve.';
  end if;

  return new;
end;
$$;

-- ── 1b. NIC number and photos ──────────────────────────────────────────────
-- Same rule as 20261222003000 (no new non-null value, so erasure can always
-- clear), now from submission rather than from approval. It applies to
-- service_role on purpose: submit-nic and upload-document run as it.
create or replace function public.guard_talent_identity_lock()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  locked_cols text[] := tg_argv[0]::text[];
  blocked     text[] := '{}';
  v_status    public.approval_status;
  k           text;
begin
  -- SECURITY DEFINER so the lookup is never narrowed by the caller's RLS view.
  select t.approval_status into v_status
    from public.profiles_talent t
   where t.id = new.talent_id;

  if v_status is null or v_status not in ('approved', 'pending_approval') then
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
    if v_status = 'pending_approval' then
      raise exception
        'Identity details cannot be changed while a profile is being reviewed: %.',
        array_to_string(blocked, ', ')
        using errcode = '42501',
              hint = 'They can be changed again if the profile is sent back.';
    end if;
    raise exception
      'Verified identity fields cannot be changed once a profile is approved: %.',
      array_to_string(blocked, ', ')
      using errcode = '42501',
            hint = 'Identity is fixed after verification. Contact En4tainment to change it.';
  end if;

  return new;
end;
$$;

-- ── 1c + 4. Profile and cover photos ───────────────────────────────────────
-- Clearing is always allowed: cloudinary-delete and erasure both null these.
create or replace function public.guard_talent_photo_columns()
returns trigger
language plpgsql
set search_path = ''
as $$
declare
  cols    constant text[] := array['profile_photo_url', 'profile_photo_public_id',
                                   'cover_photo_url', 'cover_photo_public_id'];
  v_new   jsonb := to_jsonb(new);
  v_old   jsonb := case when tg_op = 'UPDATE' then to_jsonb(old) else '{}'::jsonb end;
  changed boolean := false;
  k       text;
begin
  if coalesce(current_setting('en4.admin_override', true), '') = 'on' then
    return new;
  end if;

  foreach k in array cols loop
    if coalesce(v_new ->> k, '') <> ''
       and (v_new ->> k) is distinct from (v_old ->> k) then
      changed := true;
    end if;
  end loop;

  if not changed then
    return new;
  end if;

  -- process-upload is the only writer: it proves the public_id was issued to
  -- this caller and that the URL is the matching Cloudinary one.
  if auth.uid() is not null and auth.uid() = new.user_id then
    raise exception 'Profile and cover photos are set by uploading them.'
      using errcode = '42501';
  end if;

  -- And process-upload may not replace one a reviewer may have signed for.
  if tg_op = 'UPDATE' and old.approval_status = 'pending_approval' then
    raise exception 'Photos cannot be changed while a profile is being reviewed.'
      using errcode = '42501';
  end if;

  return new;
end;
$$;

revoke all on function public.guard_talent_photo_columns() from public;
revoke all on function public.guard_talent_photo_columns() from anon;
revoke all on function public.guard_talent_photo_columns() from authenticated;

drop trigger if exists zx_guard_talent_photo_columns on public.profiles_talent;

create trigger zx_guard_talent_photo_columns
  before insert or update on public.profiles_talent
  for each row execute function public.guard_talent_photo_columns();

-- ── 1d. Gallery photos ─────────────────────────────────────────────────────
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

  if v_status = 'pending_approval'
     and coalesce(current_setting('en4.admin_override', true), '') <> 'on' then
    raise exception 'Photos cannot be added while a profile is being reviewed.'
      using errcode = '42501';
  end if;

  -- Unknown talent: leave it pending and let the foreign key complain.
  if v_status is distinct from 'approved' then
    new.approved_at := now();
  else
    new.approved_at := null;
  end if;

  return new;
end;
$$;

-- ── 3. A talent session may read its own gallery, and no more ──────────────
-- Uploads, deletions and withdrawals all go through Edge Functions, which
-- check ownership and clean up the file at Cloudinary as well as the row.
drop policy if exists tm_talent_insert on public.talent_media;
drop policy if exists tm_talent_update on public.talent_media;
drop policy if exists talent_media_manage_own on public.talent_media;
drop policy if exists talent_media_own_read on public.talent_media;

create policy talent_media_own_read
  on public.talent_media
  for select to authenticated
  using (exists (select 1 from public.profiles_talent t
                  where t.id = talent_media.talent_id
                    and t.user_id = (select auth.uid())));

revoke insert, update, delete on public.talent_media from authenticated;

-- ── 2. Photos are public only while the performer is ───────────────────────
-- Same test as talent_select_public on profiles_talent.
drop policy if exists talent_media_public_read on public.talent_media;

create policy talent_media_public_read
  on public.talent_media
  for select to anon, authenticated
  using (approved_at is not null
         and exists (select 1 from public.profiles_talent t
                      where t.id = talent_media.talent_id
                        and t.is_public = true
                        and t.approval_status = 'approved'));
