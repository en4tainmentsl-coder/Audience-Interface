-- The public sees a performer's public fields, and nothing else.
--
-- talent_select_public chose which ROWS the public could read, and anon and
-- authenticated hold SELECT on every column. So the public API key returned the
-- legal name and date of birth of every approved performer, along with their base
-- coordinates, rejection note and reviewer. The website never asked for them, but
-- anyone could. Found 2027-01-02. Only a test profile was public at the time.
--
-- Column grants were rejected: they apply to a role, not to a row, so a performer
-- would have lost their own full_name too, and the app's upsert needs SELECT on
-- every column it writes.

create view public.talent_public_profiles
with (security_invoker = false, security_barrier = true) as
  select t.id,
         t.stage_name,
         t.short_bio,
         t.bio,
         t.type_of_performer,
         t.primary_location,
         t.profile_photo_url,
         t.url_trailer_video,
         t.url_live_performance_video,
         t.primary_genre_id,
         t.secondary_genre_id,
         t.tertiary_genre_id,
         t.profile_status,
         t.is_public,
         t.is_verified,
         t.is_featured,
         t.feature_sort_order
    from public.profiles_talent t
   where t.is_public = true
     and t.approval_status = 'approved';

comment on view public.talent_public_profiles is
  'What anyone may see of an approved, public performer. Runs with its owner''s rights on purpose. Every column here is public: never add full_name, date_of_birth or anything else private.';

-- A simple view can be written through, and Supabase grants new objects to anon
-- and authenticated in full. Without this the public could edit profiles.
revoke all on public.talent_public_profiles from public, anon, authenticated;
grant select on public.talent_public_profiles to anon, authenticated, service_role;

-- The gallery policy looked the performer up in profiles_talent with the
-- visitor's own rights, so it has to move before those rights go.
drop policy talent_media_public_read on public.talent_media;
create policy talent_media_public_read on public.talent_media
  for select to anon, authenticated
  using (
    approved_at is not null
    and exists (
      select 1 from public.talent_public_profiles p
       where p.id = talent_media.talent_id
    )
  );

-- What is left on profiles_talent: the performer's own row, the named reviewers
-- and the service role.
drop policy talent_select_public on public.profiles_talent;
revoke all on public.profiles_talent from anon;
