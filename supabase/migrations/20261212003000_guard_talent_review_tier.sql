-- The guard that makes D-033 point 4 real: a talent cannot change a
-- review-tier field on their own APPROVED profile, and cannot change a locked
-- field at all once approved. Both must go through talent_profile_edits.
--
-- Tiers are D-060. The column lists are passed as trigger arguments rather
-- than written into the function, matching enforce_directus_column_scope, so
-- the register stays the single authority and a tier change is a one-line
-- migration rather than a rewrite.
--
-- WHY auth.uid() HERE IS NOT THE enforce_talent_trust_fields BUG.
-- That function opens with `IF auth.uid() IS NOT NULL`, so Directus — which
-- connects as nocobase_admin with no Supabase session — skips it entirely and
-- reaches the trust fields (6hw4v3cGGmW3PMM5). This guard also does nothing
-- when auth.uid() is null, and that is deliberate rather than the same
-- mistake: Directus is independently barred from every content column on this
-- table by z_directus_column_scope, which keys on current_user instead of a
-- JWT. The two guards cover each other FOR CONTENT COLUMNS ONLY. They do not
-- cover base_latitude and base_longitude, which are Directus-writable and
-- price-bearing — an accepted gap, recorded in D-060. Do not "fix" this
-- function by removing the uid test without reading that entry first.
--
-- The service role is deliberately NOT guarded: record_talent_edit_review
-- applies an approved edit by writing these very columns, and process-upload
-- writes avatar and cover. Both run as service_role.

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
  -- Only an approved profile is protected. A talent repairing a draft or a
  -- rejected profile must stay free to edit their own bio.
  if old.approval_status <> 'approved' then
    return new;
  end if;

  -- Only the talent's own session. See the header before changing this.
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

revoke all on function public.guard_talent_review_tier() from public;
revoke all on function public.guard_talent_review_tier() from anon;
revoke all on function public.guard_talent_review_tier() from authenticated;

-- zx_ places this after z_directus_column_scope and z_set_updated_at, and
-- before zy_enforce_approval_threshold and zz_bump_review_cycle. Those two act
-- only on an approval_status change, which a talent session cannot make here,
-- so the relative order with them is immaterial — but the prefix keeps the
-- existing z-block ordering intact and legible.
create trigger zx_guard_talent_review_tier
  before update on public.profiles_talent
  for each row
  execute function public.guard_talent_review_tier(
    '{stage_name,bio,short_bio,languages,type_of_performer,type_of_ensemble,url_trailer_video,url_live_performance_video,profile_photo_url,profile_photo_public_id,cover_photo_url,cover_photo_public_id,primary_genre_id,secondary_genre_id,tertiary_genre_id,base_town_id,primary_location,optional_location_1,optional_location_2,optional_location_3,optional_location_4}',
    '{full_name,date_of_birth}'
  );