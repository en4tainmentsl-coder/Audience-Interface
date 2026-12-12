-- Behavioural harness: superseded avatar and cover assets (Task 8d).
--
-- A PASS run ends with  P0001  RESULTS ...  and every line reading PASS.
-- The final raise rolls back everything, including the fixture columns it
-- writes on the approved talent.
--
-- Run it BEFORE applying the migration: 1, 3 and 6 FAIL, because the apply
-- reports nothing for a photo column it overwrites. Run it again after; all
-- six must read PASS. Re-run staged_feature_photos.sql (8),
-- record_talent_edit_review.sql (12) and media_only_edits.sql (7) too — this
-- rewrites the function all three cover.

do $$
declare
  v_results    text := '';
  v_appr       uuid;
  v_reviewer_a uuid;
  v_reviewer_b uuid;
  v_superseded text[];
  v_now        text;
  v_n          integer;
begin
  set local request.jwt.claims = '{}';
  perform set_config('en4.admin_override', '', true);

  select t.id into v_appr from public.profiles_talent t
   where t.approval_status = 'approved' order by t.id limit 1;
  select r.user_id into v_reviewer_a from public.reviewers r
   where r.revoked_at is null order by r.user_id limit 1;
  select r.user_id into v_reviewer_b from public.reviewers r
   where r.revoked_at is null and r.user_id <> v_reviewer_a order by r.user_id limit 1;

  if v_appr is null or v_reviewer_b is null then
    raise exception 'RESULTS %', E'\nABORT  fixtures missing: need an approved talent and two active reviewers';
  end if;

  -- 1 and 2 ── An avatar edit supersedes the avatar it replaces.
  delete from public.talent_edit_decisions where talent_id = v_appr;
  delete from public.talent_profile_edits  where talent_id = v_appr;
  update public.profiles_talent
     set profile_photo_public_id = 'harness/old-avatar',
         profile_photo_url       = 'https://res.cloudinary.com/x/old-avatar.jpg'
   where id = v_appr;

  insert into public.talent_profile_edits (talent_id, proposed)
  values (v_appr, jsonb_build_object(
    'profile_photo_public_id', 'harness/new-avatar',
    'profile_photo_url',       'https://res.cloudinary.com/x/new-avatar.jpg'));

  perform public.record_talent_edit_review(v_appr, v_reviewer_a, 'approve');
  select superseded_public_ids into v_superseded
    from public.record_talent_edit_review(v_appr, v_reviewer_b, 'approve');

  v_results := v_results || E'\n'
    || case when v_superseded = array['harness/old-avatar']::text[] then 'PASS' else 'FAIL' end
    || '   1  the replaced avatar is reported (got: '
    || coalesce(array_to_string(v_superseded, ','), 'null') || ')';

  select t.profile_photo_public_id into v_now
    from public.profiles_talent t where t.id = v_appr;
  v_results := v_results || E'\n'
    || case when v_now = 'harness/new-avatar' then 'PASS' else 'FAIL' end
    || '   2  the new avatar is live (got: ' || coalesce(v_now, 'null') || ')';

  -- 3 ── The same for a cover.
  delete from public.talent_edit_decisions where talent_id = v_appr;
  delete from public.talent_profile_edits  where talent_id = v_appr;
  update public.profiles_talent
     set cover_photo_public_id = 'harness/old-cover',
         cover_photo_url       = 'https://res.cloudinary.com/x/old-cover.jpg'
   where id = v_appr;

  insert into public.talent_profile_edits (talent_id, proposed)
  values (v_appr, jsonb_build_object(
    'cover_photo_public_id', 'harness/new-cover',
    'cover_photo_url',       'https://res.cloudinary.com/x/new-cover.jpg'));

  perform public.record_talent_edit_review(v_appr, v_reviewer_a, 'approve');
  select superseded_public_ids into v_superseded
    from public.record_talent_edit_review(v_appr, v_reviewer_b, 'approve');

  v_results := v_results || E'\n'
    || case when v_superseded = array['harness/old-cover']::text[] then 'PASS' else 'FAIL' end
    || '   3  the replaced cover is reported (got: '
    || coalesce(array_to_string(v_superseded, ','), 'null') || ')';

  -- 4 ── An edit that touches no photo column supersedes nothing. The read
  --      must be keyed on the proposed keys, not run unconditionally.
  delete from public.talent_edit_decisions where talent_id = v_appr;
  delete from public.talent_profile_edits  where talent_id = v_appr;

  insert into public.talent_profile_edits (talent_id, proposed)
  values (v_appr, jsonb_build_object('bio', 'harness bio only'));

  perform public.record_talent_edit_review(v_appr, v_reviewer_a, 'approve');
  select superseded_public_ids into v_superseded
    from public.record_talent_edit_review(v_appr, v_reviewer_b, 'approve');

  v_results := v_results || E'\n'
    || case when coalesce(array_length(v_superseded, 1), 0) = 0 then 'PASS' else 'FAIL' end
    || '   4  a non-photo edit supersedes nothing (got: '
    || coalesce(array_to_string(v_superseded, ','), 'none') || ')';

  -- 5 ── A talent who had no avatar supersedes nothing. Reporting an empty
  --      string would have review-talent-edit call Cloudinary with garbage.
  delete from public.talent_edit_decisions where talent_id = v_appr;
  delete from public.talent_profile_edits  where talent_id = v_appr;
  update public.profiles_talent
     set profile_photo_public_id = null, profile_photo_url = null
   where id = v_appr;

  insert into public.talent_profile_edits (talent_id, proposed)
  values (v_appr, jsonb_build_object(
    'profile_photo_public_id', 'harness/first-avatar',
    'profile_photo_url',       'https://res.cloudinary.com/x/first-avatar.jpg'));

  perform public.record_talent_edit_review(v_appr, v_reviewer_a, 'approve');
  select superseded_public_ids into v_superseded
    from public.record_talent_edit_review(v_appr, v_reviewer_b, 'approve');

  v_results := v_results || E'\n'
    || case when coalesce(array_length(v_superseded, 1), 0) = 0 then 'PASS' else 'FAIL' end
    || '   5  a first avatar supersedes nothing (got: '
    || coalesce(array_to_string(v_superseded, ','), 'none') || ')';

  -- 6 ── One edit carrying both an avatar change and a staged feature photo
  --      reports both assets. The two paths must not overwrite each other.
  delete from public.talent_edit_decisions where talent_id = v_appr;
  delete from public.talent_profile_edits  where talent_id = v_appr;
  delete from public.talent_media          where talent_id = v_appr;
  update public.profiles_talent
     set profile_photo_public_id = 'harness/old-avatar-2',
         profile_photo_url       = 'https://res.cloudinary.com/x/old-avatar-2.jpg'
   where id = v_appr;

  insert into public.talent_media
    (talent_id, cloudinary_public_id, resource_type, media_type, sort_order)
  values (v_appr, 'harness/live-0', 'image', 'profile_photo', 0);
  update public.talent_media set approved_at = now()
   where talent_id = v_appr and approved_at is null;

  insert into public.talent_media
    (talent_id, cloudinary_public_id, resource_type, media_type, sort_order)
  values (v_appr, 'harness/staged-0', 'image', 'profile_photo', 100);

  insert into public.talent_profile_edits (talent_id, proposed)
  values (v_appr, jsonb_build_object(
    'profile_photo_public_id', 'harness/new-avatar-2',
    'profile_photo_url',       'https://res.cloudinary.com/x/new-avatar-2.jpg'));

  perform public.record_talent_edit_review(v_appr, v_reviewer_a, 'approve');
  select superseded_public_ids into v_superseded
    from public.record_talent_edit_review(v_appr, v_reviewer_b, 'approve');

  select count(*) into v_n from public.talent_media
   where talent_id = v_appr and cloudinary_public_id = 'harness/staged-0' and sort_order = 0;

  v_results := v_results || E'\n'
    || case when coalesce(array_length(v_superseded, 1), 0) = 2
              and v_superseded @> array['harness/old-avatar-2']::text[]
              and v_superseded @> array['harness/live-0']::text[]
              and v_n = 1
            then 'PASS' else 'FAIL' end
    || '   6  an avatar change and a staged photo both report (got: '
    || coalesce(array_to_string(v_superseded, ','), 'none')
    || ', staged moved: ' || v_n || ')';

  raise exception 'RESULTS %', v_results;
end $$;
