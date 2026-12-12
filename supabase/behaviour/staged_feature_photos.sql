-- Behavioural harness: staged feature photos (Task 8a).
--
-- A PASS run ends with  P0001  RESULTS ...  and every line reading PASS.
-- The final raise rolls back everything, including the fixture rows it
-- deletes from the approved talent to get a deterministic starting state.
--
-- Run it BEFORE applying the migration: it stops at case 0, because the
-- function does not yet return superseded_public_ids. Run it again after;
-- all eight must read PASS. Re-run record_talent_edit_review.sql (12) and
-- media_only_edits.sql (7) too — this migration drops and recreates the
-- function those cover.

do $$
declare
  v_results    text := '';
  v_appr       uuid;
  v_reviewer_a uuid;
  v_reviewer_b uuid;
  v_has_col    boolean;
  v_superseded text[];
  v_slot       smallint;
  v_stamp      timestamptz;
  v_type       text;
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

  -- 0 ── The function reports which Cloudinary assets it superseded. Without
  --      this column nothing can clean them up, so the rest is moot.
  select exists (
    select 1
      from pg_proc p
      join pg_namespace n on n.oid = p.pronamespace,
           unnest(p.proargnames) as argname
     where n.nspname = 'public'
       and p.proname = 'record_talent_edit_review'
       and argname = 'superseded_public_ids'
  ) into v_has_col;

  v_results := v_results || E'\n' || case when v_has_col then 'PASS' else 'FAIL' end
    || '   0  record_talent_edit_review returns superseded_public_ids';

  if not v_has_col then
    raise exception 'RESULTS %', v_results || E'\n'
      || 'NOT APPLIED  cases 1-7 skipped: the function has the old return shape';
  end if;

  -- ── Fixture. Cleared first so the starting state is exact; the final
  --    raise puts the talent's real rows back.
  delete from public.talent_edit_decisions where talent_id = v_appr;
  delete from public.talent_profile_edits  where talent_id = v_appr;
  delete from public.talent_media          where talent_id = v_appr;

  -- Two live, public photos in slots 0 and 2. The insert trigger makes a row
  -- born pending on an approved profile, so approved_at is set afterwards —
  -- the pin does not fire here because auth.uid() is null.
  insert into public.talent_media
    (talent_id, cloudinary_public_id, resource_type, media_type, sort_order)
  values
    (v_appr, 'harness/live-0', 'image', 'profile_photo', 0),
    (v_appr, 'harness/live-2', 'image', 'profile_photo', 2);
  update public.talent_media set approved_at = now()
   where talent_id = v_appr and approved_at is null;

  -- A replacement for slot 0, a new photo for the empty slot 1, and a gallery
  -- image, all awaiting review.
  insert into public.talent_media
    (talent_id, cloudinary_public_id, resource_type, media_type, sort_order)
  values
    (v_appr, 'harness/staged-0', 'image', 'profile_photo', 100),
    (v_appr, 'harness/staged-1', 'image', 'profile_photo', 101),
    (v_appr, 'harness/gallery',  'image', 'gallery',       50);

  insert into public.talent_profile_edits (talent_id, proposed) values (v_appr, '{}'::jsonb);
  perform public.record_talent_edit_review(v_appr, v_reviewer_a, 'approve');
  select superseded_public_ids into v_superseded
    from public.record_talent_edit_review(v_appr, v_reviewer_b, 'approve');

  -- 1 ── The replacement took the slot it was staged for.
  select m.sort_order, m.approved_at into v_slot, v_stamp
    from public.talent_media m
   where m.talent_id = v_appr and m.cloudinary_public_id = 'harness/staged-0';
  v_results := v_results || E'\n'
    || case when v_slot = 0 and v_stamp is not null then 'PASS' else 'FAIL' end
    || '   1  a staged replacement moves into its slot and goes live (slot: '
    || coalesce(v_slot::text,'gone') || ')';

  -- 2 ── The photo it replaced is gone.
  select count(*) into v_n from public.talent_media
   where talent_id = v_appr and cloudinary_public_id = 'harness/live-0';
  v_results := v_results || E'\n' || case when v_n = 0 then 'PASS' else 'FAIL' end
    || '   2  the photo it replaced is deleted (rows: ' || v_n || ')';

  -- 3 ── and is reported back, so its Cloudinary asset can be destroyed.
  v_results := v_results || E'\n'
    || case when v_superseded = array['harness/live-0']::text[] then 'PASS' else 'FAIL' end
    || '   3  the superseded id is returned (got: '
    || coalesce(array_to_string(v_superseded, ','), 'null') || ')';

  -- 4 ── A staged photo filling an EMPTY slot supersedes nothing and still
  --      lands correctly. This is the add case, not the replace case.
  select m.sort_order, m.approved_at into v_slot, v_stamp
    from public.talent_media m
   where m.talent_id = v_appr and m.cloudinary_public_id = 'harness/staged-1';
  v_results := v_results || E'\n'
    || case when v_slot = 1 and v_stamp is not null then 'PASS' else 'FAIL' end
    || '   4  a staged photo for an empty slot lands without superseding (slot: '
    || coalesce(v_slot::text,'gone') || ')';

  -- 5 ── A gallery image is stamped where it sits. The offset rule is for
  --      slotted feature photos only and must not move anything else.
  select m.sort_order, m.approved_at, m.media_type::text into v_slot, v_stamp, v_type
    from public.talent_media m
   where m.talent_id = v_appr and m.cloudinary_public_id = 'harness/gallery';
  v_results := v_results || E'\n'
    || case when v_slot = 50 and v_stamp is not null and v_type = 'gallery'
            then 'PASS' else 'FAIL' end
    || '   5  a gallery image is stamped in place (slot: '
    || coalesce(v_slot::text,'gone') || ', type: ' || coalesce(v_type,'gone') || ')';

  -- 6 ── A live photo with no replacement staged is left completely alone.
  select m.sort_order, m.approved_at into v_slot, v_stamp
    from public.talent_media m
   where m.talent_id = v_appr and m.cloudinary_public_id = 'harness/live-2';
  v_results := v_results || E'\n'
    || case when v_slot = 2 and v_stamp is not null then 'PASS' else 'FAIL' end
    || '   6  an unreplaced live photo is untouched (slot: '
    || coalesce(v_slot::text,'gone') || ')';

  -- 7 ── A rejection moves nothing and supersedes nothing. The staged photo
  --      stays where it is, invisible, and the live one stays public.
  delete from public.talent_edit_decisions where talent_id = v_appr;
  delete from public.talent_profile_edits  where talent_id = v_appr;
  delete from public.talent_media          where talent_id = v_appr;

  insert into public.talent_media
    (talent_id, cloudinary_public_id, resource_type, media_type, sort_order)
  values (v_appr, 'harness/live-0', 'image', 'profile_photo', 0);
  update public.talent_media set approved_at = now()
   where talent_id = v_appr and approved_at is null;

  insert into public.talent_media
    (talent_id, cloudinary_public_id, resource_type, media_type, sort_order)
  values (v_appr, 'harness/staged-0', 'image', 'profile_photo', 100);

  insert into public.talent_profile_edits (talent_id, proposed) values (v_appr, '{}'::jsonb);
  select superseded_public_ids into v_superseded
    from public.record_talent_edit_review(
      v_appr, v_reviewer_a, 'reject', 'unsuitable_content', null);

  select count(*) into v_n from public.talent_media
   where talent_id = v_appr
     and ((cloudinary_public_id = 'harness/live-0'   and sort_order = 0   and approved_at is not null)
       or (cloudinary_public_id = 'harness/staged-0' and sort_order = 100 and approved_at is null));

  v_results := v_results || E'\n'
    || case when v_n = 2 and coalesce(array_length(v_superseded, 1), 0) = 0
            then 'PASS' else 'FAIL' end
    || '   7  a rejection moves and supersedes nothing (rows as expected: '
    || v_n || '/2, superseded: '
    || coalesce(array_length(v_superseded, 1), 0) || ')';

  raise exception 'RESULTS %', v_results;
end $$;
