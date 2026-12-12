-- Behavioural harness: what a named reviewer can read (Task 9a).
--
-- A PASS run ends with  P0001  RESULTS ...  and every line reading PASS.
-- The final raise rolls back everything, fixtures included.
--
-- Run it BEFORE applying the migration: 1, 6 and 8 FAIL (a reviewer cannot
-- see a pending image, and the edits policy still keys on role = 'admin'),
-- and 3 and 7 may FAIL for the same reason in reverse. Run it again after;
-- all nine must read PASS.

do $$
declare
  v_results   text := '';
  v_appr      uuid;   -- approved talent
  v_appr_user uuid;
  v_other     uuid;   -- a talent that is not approved
  v_reviewer  uuid;
  v_admin     uuid;   -- an admin who is NOT a named reviewer
  v_pending   uuid;   -- a pending image
  v_live      uuid;   -- an approved image
  v_n         integer;
  v_claims    text;
begin
  set local request.jwt.claims = '{}';
  perform set_config('en4.admin_override', '', true);

  select t.id, t.user_id into v_appr, v_appr_user
    from public.profiles_talent t
   where t.approval_status = 'approved' order by t.id limit 1;
  select t.id into v_other
    from public.profiles_talent t
   where t.approval_status <> 'approved' order by t.id limit 1;
  select r.user_id into v_reviewer
    from public.reviewers r where r.revoked_at is null order by r.user_id limit 1;

  -- An admin who is not a named reviewer. D-059 keeps these apart on purpose;
  -- if no such account exists the two negative cases cannot be run, and say so
  -- rather than passing vacuously.
  select u.id into v_admin
    from public.profiles_users u
   where u.role = 'admin'
     and not exists (
       select 1 from public.reviewers r
        where r.user_id = u.id and r.revoked_at is null)
   limit 1;

  if v_appr is null or v_other is null or v_reviewer is null then
    raise exception 'RESULTS %', E'\nABORT  fixtures missing: need an approved talent, an unapproved talent and a reviewer';
  end if;

  -- Fixtures: one pending image and one live image on the approved talent.
  delete from public.talent_media where talent_id = v_appr and cloudinary_public_id like 'harness/%';

  insert into public.talent_media
    (talent_id, cloudinary_public_id, resource_type, media_type, sort_order)
  values (v_appr, 'harness/live', 'image', 'gallery', 80)
  returning id into v_live;
  update public.talent_media set approved_at = now() where id = v_live;

  insert into public.talent_media
    (talent_id, cloudinary_public_id, resource_type, media_type, sort_order)
  values (v_appr, 'harness/pending', 'image', 'gallery', 81)
  returning id into v_pending;

  delete from public.talent_profile_edits where talent_id = v_appr;
  insert into public.talent_profile_edits (talent_id, proposed)
  values (v_appr, jsonb_build_object('bio', 'harness reviewer read'));

  v_claims := json_build_object('sub', v_reviewer, 'role', 'authenticated')::text;

  -- 1 ── The whole point: a reviewer can see the image awaiting their review.
  execute format('set local request.jwt.claims = %L', v_claims);
  set local role authenticated;
  select count(*) into v_n from public.talent_media where id = v_pending;
  reset role;
  set local request.jwt.claims = '{}';
  v_results := v_results || E'\n' || case when v_n = 1 then 'PASS' else 'FAIL' end
    || '   1  a reviewer reads a pending image (rows: ' || v_n || ')';

  -- 2 ── and an approved one, which they could already.
  execute format('set local request.jwt.claims = %L', v_claims);
  set local role authenticated;
  select count(*) into v_n from public.talent_media where id = v_live;
  reset role;
  set local request.jwt.claims = '{}';
  v_results := v_results || E'\n' || case when v_n = 1 then 'PASS' else 'FAIL' end
    || '   2  a reviewer reads an approved image (rows: ' || v_n || ')';

  -- 3 ── An admin who is not a named reviewer cannot.
  if v_admin is null then
    v_results := v_results || E'\n'
      || 'SKIP   3  no admin exists who is not also a named reviewer';
  else
    execute format('set local request.jwt.claims = %L',
      json_build_object('sub', v_admin, 'role', 'authenticated')::text);
    set local role authenticated;
    select count(*) into v_n from public.talent_media where id = v_pending;
    reset role;
    set local request.jwt.claims = '{}';
    v_results := v_results || E'\n' || case when v_n = 0 then 'PASS' else 'FAIL' end
      || '   3  a non-reviewer admin cannot read a pending image (rows: ' || v_n || ')';
  end if;

  -- 4 ── anon still sees only approved images.
  set local role anon;
  select count(*) into v_n from public.talent_media where id = v_pending;
  reset role;
  v_results := v_results || E'\n' || case when v_n = 0 then 'PASS' else 'FAIL' end
    || '   4  anon still cannot read a pending image (rows: ' || v_n || ')';

  -- 5 ── The owner still sees their own, through talent_media_manage_own.
  execute format('set local request.jwt.claims = %L',
    json_build_object('sub', v_appr_user, 'role', 'authenticated')::text);
  set local role authenticated;
  select count(*) into v_n from public.talent_media where id = v_pending;
  reset role;
  set local request.jwt.claims = '{}';
  v_results := v_results || E'\n' || case when v_n = 1 then 'PASS' else 'FAIL' end
    || '   5  the owner still reads their own pending image (rows: ' || v_n || ')';

  -- 6 ── A reviewer can read the pending edit row itself.
  execute format('set local request.jwt.claims = %L', v_claims);
  set local role authenticated;
  select count(*) into v_n from public.talent_profile_edits where talent_id = v_appr;
  reset role;
  set local request.jwt.claims = '{}';
  v_results := v_results || E'\n' || case when v_n = 1 then 'PASS' else 'FAIL' end
    || '   6  a reviewer reads the pending edit (rows: ' || v_n || ')';

  -- 7 ── The re-key: an admin who is not a reviewer no longer can. Before this
  --      migration they could read it while being unable to decide it.
  if v_admin is null then
    v_results := v_results || E'\n'
      || 'SKIP   7  no admin exists who is not also a named reviewer';
  else
    execute format('set local request.jwt.claims = %L',
      json_build_object('sub', v_admin, 'role', 'authenticated')::text);
    set local role authenticated;
    select count(*) into v_n from public.talent_profile_edits where talent_id = v_appr;
    reset role;
    set local request.jwt.claims = '{}';
    v_results := v_results || E'\n' || case when v_n = 0 then 'PASS' else 'FAIL' end
      || '   7  a non-reviewer admin cannot read a pending edit (rows: ' || v_n || ')';
  end if;

  -- 8 ── A reviewer can read a profile that is not public, so the panel can
  --      show what a changed field is changing FROM even when the profile is
  --      paused. An unapproved profile is the readily available case.
  execute format('set local request.jwt.claims = %L', v_claims);
  set local role authenticated;
  select count(*) into v_n from public.profiles_talent where id = v_other;
  reset role;
  set local request.jwt.claims = '{}';
  v_results := v_results || E'\n' || case when v_n = 1 then 'PASS' else 'FAIL' end
    || '   8  a reviewer reads a non-public profile (rows: ' || v_n || ')';

  -- 9 ── is_named_reviewer is not reachable from an anon session. It is
  --      SECURITY DEFINER over public.reviewers, so a public grant would hand
  --      out a membership oracle for nothing.
  select count(*) into v_n
    from pg_proc p
    join pg_namespace n on n.oid = p.pronamespace
   where n.nspname = 'public' and p.proname = 'is_named_reviewer'
     and (p.proacl::text like '%anon=X%' or p.proacl is null);
  v_results := v_results || E'\n' || case when v_n = 0 then 'PASS' else 'FAIL' end
    || '   9  is_named_reviewer is not executable by anon';

  raise exception 'RESULTS %', v_results;
end $$;
