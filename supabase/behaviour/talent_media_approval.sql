-- Behavioural harness: talent_media approval (Task 5 of D-033 point 4).
--
-- A PASS run ends with  P0001  RESULTS ...  and every line reading PASS.
-- The final raise rolls back everything this script did.
--
-- Run it BEFORE applying the migration: cases 1 and 2 FAIL, by design, and
-- the rest report NOT APPLIED because talent_media.approved_at does not
-- exist yet. Run it again after applying; all 15 must read PASS.
--
-- Fixtures are resolved by lookup, never hardcoded.

do $$
declare
  v_results      text := '';
  v_appr         uuid;    -- a talent whose profile is approved
  v_appr_user    uuid;
  v_unappr       uuid;    -- a talent whose profile is not approved
  v_unappr_user  uuid;
  v_reviewer_a   uuid;
  v_reviewer_b   uuid;
  v_has_col      boolean;
  v_id_pending   uuid;
  v_id_live      uuid;
  v_id_forced    uuid;
  v_id_delete    uuid;
  v_stamp        timestamptz;
  v_n            integer;
  v_applied      boolean;
begin
  perform set_config('en4.admin_override', '', true);
  set local request.jwt.claims = '{}';

  select t.id, t.user_id into v_appr, v_appr_user
    from public.profiles_talent t
   where t.approval_status = 'approved' order by t.id limit 1;

  select t.id, t.user_id into v_unappr, v_unappr_user
    from public.profiles_talent t
   where t.approval_status in ('draft', 'rejected') order by t.id limit 1;

  select r.user_id into v_reviewer_a
    from public.reviewers r where r.revoked_at is null order by r.user_id limit 1;
  select r.user_id into v_reviewer_b
    from public.reviewers r
   where r.revoked_at is null and r.user_id <> v_reviewer_a
   order by r.user_id limit 1;

  if v_appr is null or v_unappr is null or v_reviewer_b is null then
    raise exception 'RESULTS %', E'\nABORT  fixtures missing: need one approved talent, one draft or rejected talent, two active reviewers';
  end if;

  -- 1 ── anon must hold nothing but SELECT. TRUNCATE is not subject to RLS,
  --      so a grant here is a hole whatever the policies say.
  select count(*) into v_n from information_schema.role_table_grants
   where table_schema = 'public' and table_name = 'talent_media'
     and grantee = 'anon' and privilege_type <> 'SELECT';
  v_results := v_results || E'\n' || case when v_n = 0 then 'PASS' else 'FAIL' end
    || '   1  anon holds no privilege but SELECT (non-SELECT found: ' || v_n || ')';

  -- 2 ── authenticated must not hold TRUNCATE either.
  select count(*) into v_n from information_schema.role_table_grants
   where table_schema = 'public' and table_name = 'talent_media'
     and grantee = 'authenticated'
     and privilege_type in ('TRUNCATE', 'REFERENCES', 'TRIGGER');
  v_results := v_results || E'\n' || case when v_n = 0 then 'PASS' else 'FAIL' end
    || '   2  authenticated holds no TRUNCATE/REFERENCES/TRIGGER (found: ' || v_n || ')';

  select exists (
    select 1 from pg_attribute
     where attrelid = 'public.talent_media'::regclass
       and attname = 'approved_at' and not attisdropped
  ) into v_has_col;

  if not v_has_col then
    raise exception 'RESULTS %', v_results || E'\n'
      || 'NOT APPLIED  cases 3-15 skipped: talent_media.approved_at does not exist yet';
  end if;

  -- 3 ── The initial value must come from the trigger, not a column default.
  --      A default would quietly make every future insert public.
  select count(*) into v_n
    from pg_attrdef d
    join pg_attribute a on a.attrelid = d.adrelid and a.attnum = d.adnum
   where d.adrelid = 'public.talent_media'::regclass and a.attname = 'approved_at';
  v_results := v_results || E'\n' || case when v_n = 0 then 'PASS' else 'FAIL' end
    || '   3  approved_at has no column default (defaults found: ' || v_n || ')';

  -- 4 ── The backfill left nothing behind. Must run before this script inserts.
  select count(*) into v_n from public.talent_media where approved_at is null;
  v_results := v_results || E'\n' || case when v_n = 0 then 'PASS' else 'FAIL' end
    || '   4  backfill left no pre-existing row unapproved (null found: ' || v_n || ')';

  -- 5 ── Added to an APPROVED profile: born pending.
  insert into public.talent_media
    (talent_id, cloudinary_public_id, resource_type, media_type, sort_order)
  values (v_appr, 'harness/born-pending', 'image', 'gallery', 90)
  returning id, approved_at into v_id_pending, v_stamp;
  v_results := v_results || E'\n' || case when v_stamp is null then 'PASS' else 'FAIL' end
    || '   5  image added to an approved profile is born pending';

  -- 6 ── Added to a profile that is NOT yet approved: born approved, because
  --      the initial 2-of-3 reviews the whole profile including its photos.
  --      This is the case that keeps a new performer's gallery from going dark
  --      the moment they are approved.
  insert into public.talent_media
    (talent_id, cloudinary_public_id, resource_type, media_type, sort_order)
  values (v_unappr, 'harness/born-approved', 'image', 'gallery', 90)
  returning id, approved_at into v_id_live, v_stamp;
  v_results := v_results || E'\n' || case when v_stamp is not null then 'PASS' else 'FAIL' end
    || '   6  image added to an unapproved profile is born approved';

  -- 7 ── A supplied approved_at is overridden at insert, so nothing that can
  --      reach this table can hand itself a stamp.
  insert into public.talent_media
    (talent_id, cloudinary_public_id, resource_type, media_type, sort_order, approved_at)
  values (v_appr, 'harness/forced', 'image', 'gallery', 91, now())
  returning id, approved_at into v_id_forced, v_stamp;
  v_results := v_results || E'\n' || case when v_stamp is null then 'PASS' else 'FAIL' end
    || '   7  approved_at supplied at insert is discarded';

  -- 8 ── The talent cannot approve their own image. Since 20270101040000 a
  --      talent session cannot update this table at all, so this is refused
  --      outright rather than silently pinned.
  execute format('set local request.jwt.claims = %L',
    json_build_object('sub', v_appr_user, 'role', 'authenticated')::text);
  set local role authenticated;
  begin
    update public.talent_media set approved_at = now() where id = v_id_pending;
  exception when insufficient_privilege then null;
  end;
  reset role;
  set local request.jwt.claims = '{}';
  select approved_at into v_stamp from public.talent_media where id = v_id_pending;
  v_results := v_results || E'\n' || case when v_stamp is null then 'PASS' else 'FAIL' end
    || '   8  talent cannot set approved_at on their own image';

  -- 9 ── en4.admin_override still works, same convention as the profile guard.
  execute format('set local request.jwt.claims = %L',
    json_build_object('sub', v_appr_user, 'role', 'authenticated')::text);
  perform set_config('en4.admin_override', 'on', true);
  update public.talent_media set approved_at = now() where id = v_id_forced;
  perform set_config('en4.admin_override', '', true);
  set local request.jwt.claims = '{}';
  select approved_at into v_stamp from public.talent_media where id = v_id_forced;
  v_results := v_results || E'\n' || case when v_stamp is not null then 'PASS' else 'FAIL' end
    || '   9  admin override can stamp an image';

  -- 10 ── The gate is in RLS, not in a frontend query: the anon key cannot
  --       read a pending image at all.
  set local role anon;
  select count(*) into v_n from public.talent_media where id = v_id_pending;
  reset role;
  v_results := v_results || E'\n' || case when v_n = 0 then 'PASS' else 'FAIL' end
    || '  10  anon cannot read a pending image (rows: ' || v_n || ')';

  -- 11 ── and still reads an approved one on a public profile. An approved
  --       image on a hidden profile is covered by review_freeze_and_photos.sql.
  set local role anon;
  select count(*) into v_n from public.talent_media where id = v_id_forced;
  reset role;
  v_results := v_results || E'\n' || case when v_n = 1 then 'PASS' else 'FAIL' end
    || '  11  anon reads an approved image (rows: ' || v_n || ')';

  -- 12 ── The owner keeps seeing their own pending image, through
  --       talent_media_own_read. Permissive policies are OR'd.
  execute format('set local request.jwt.claims = %L',
    json_build_object('sub', v_appr_user, 'role', 'authenticated')::text);
  set local role authenticated;
  select count(*) into v_n from public.talent_media where id = v_id_pending;
  reset role;
  set local request.jwt.claims = '{}';
  v_results := v_results || E'\n' || case when v_n = 1 then 'PASS' else 'FAIL' end
    || '  12  owner reads their own pending image (rows: ' || v_n || ')';

  -- 13 ── Nobody else does, signed in or not.
  execute format('set local request.jwt.claims = %L',
    json_build_object('sub', v_unappr_user, 'role', 'authenticated')::text);
  set local role authenticated;
  select count(*) into v_n from public.talent_media where id = v_id_pending;
  reset role;
  set local request.jwt.claims = '{}';
  v_results := v_results || E'\n' || case when v_n = 0 then 'PASS' else 'FAIL' end
    || '  13  another talent cannot read that pending image (rows: ' || v_n || ')';

  -- 14 ── Removing an already-approved image needs no review, but it goes
  --       through cloudinary-delete, which runs as service_role and destroys
  --       the file as well. A direct delete would orphan it.
  insert into public.talent_media
    (talent_id, cloudinary_public_id, resource_type, media_type, sort_order)
  values (v_appr, 'harness/to-delete', 'image', 'gallery', 92)
  returning id into v_id_delete;
  update public.talent_media set approved_at = now() where id = v_id_delete;
  set local role service_role;
  delete from public.talent_media where id = v_id_delete;
  reset role;
  select count(*) into v_n from public.talent_media where id = v_id_delete;
  v_results := v_results || E'\n' || case when v_n = 0 then 'PASS' else 'FAIL' end
    || '  14  cloudinary-delete can remove an approved image (rows left: ' || v_n || ')';

  -- 15 ── The apply stamps the images the edit carried. Under the
  --       one-pending-edit rule, any unapproved image on an approved profile
  --       belongs to the edit under review.
  insert into public.talent_profile_edits (talent_id, proposed)
  values (v_appr, jsonb_build_object('bio', 'harness edit'));

  select applied into v_applied
    from public.record_talent_edit_review(v_appr, v_reviewer_a, 'approve');
  select applied into v_applied
    from public.record_talent_edit_review(v_appr, v_reviewer_b, 'approve');

  select count(*) into v_n from public.talent_media
   where talent_id = v_appr and approved_at is null;
  v_results := v_results || E'\n'
    || case when v_applied and v_n = 0 then 'PASS' else 'FAIL' end
    || '  15  approving the edit stamps its pending images (applied: ' || v_applied
    || ', still pending: ' || v_n || ')';

  raise exception 'RESULTS %', v_results;
end $$;
