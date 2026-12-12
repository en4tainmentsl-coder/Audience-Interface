-- Behavioural harness: media-only pending edits (Task 7a).
--
-- A PASS run ends with  P0001  RESULTS ...  and every line reading PASS.
-- The final raise rolls back everything this script did.
--
-- Run it BEFORE applying the migration: cases 1, 3, 4 and 7 FAIL, by design,
-- because the CHECK still forbids an empty proposed. Run it again after; all
-- seven must read PASS. Re-run record_talent_edit_review.sql too — this
-- migration rewrites the function those 12 cases cover.

do $$
declare
  v_results     text := '';
  v_appr        uuid;
  v_unappr      uuid;
  v_reviewer_a  uuid;
  v_reviewer_b  uuid;
  v_before      jsonb;
  v_after       jsonb;
  v_applied     boolean;
  v_n           integer;
  v_bio         text;
  v_state       text;
  v_err         text;
begin
  set local request.jwt.claims = '{}';
  perform set_config('en4.admin_override', '', true);

  select t.id into v_appr from public.profiles_talent t
   where t.approval_status = 'approved' order by t.id limit 1;
  select t.id into v_unappr from public.profiles_talent t
   where t.approval_status <> 'approved' order by t.id limit 1;
  select r.user_id into v_reviewer_a from public.reviewers r
   where r.revoked_at is null order by r.user_id limit 1;
  select r.user_id into v_reviewer_b from public.reviewers r
   where r.revoked_at is null and r.user_id <> v_reviewer_a order by r.user_id limit 1;

  if v_appr is null or v_reviewer_b is null then
    raise exception 'RESULTS %', E'\nABORT  fixtures missing: need an approved talent and two active reviewers';
  end if;

  -- 1 ── An empty proposed is now a legal pending edit. This is the whole
  --      point: a photo-only change has no field diff to carry.
  begin
    delete from public.talent_profile_edits where talent_id = v_appr;
    insert into public.talent_profile_edits (talent_id, proposed)
    values (v_appr, '{}'::jsonb);
    v_results := v_results || E'\n' || 'PASS   1  an empty proposed is accepted';
  exception when others then
    v_results := v_results || E'\n' || 'FAIL   1  an empty proposed was rejected (' || sqlstate || ')';
  end;

  -- 2 ── But proposed must still be an OBJECT. Relaxing the emptiness rule
  --      must not have relaxed the shape rule with it.
  begin
    delete from public.talent_profile_edits where talent_id = v_appr;
    insert into public.talent_profile_edits (talent_id, proposed)
    values (v_appr, '[]'::jsonb);
    v_results := v_results || E'\n' || 'FAIL   2  a non-object proposed was accepted';
  exception
    when check_violation then
      v_results := v_results || E'\n' || 'PASS   2  a non-object proposed is still rejected (23514)';
    when others then
      v_results := v_results || E'\n' || 'FAIL   2  wrong error for a non-object proposed (' || sqlstate || ')';
  end;

  -- 3 and 4 ── A media-only edit applies: the pending image goes live, the
  --      slot clears, and profiles_talent is not touched at all.
  delete from public.talent_edit_decisions where talent_id = v_appr;
  delete from public.talent_profile_edits  where talent_id = v_appr;
  delete from public.talent_media where cloudinary_public_id like 'harness/%';

  insert into public.talent_media
    (talent_id, cloudinary_public_id, resource_type, media_type, sort_order)
  values (v_appr, 'harness/media-only', 'image', 'gallery', 90);

  select to_jsonb(t) into v_before from public.profiles_talent t where t.id = v_appr;

  begin
    insert into public.talent_profile_edits (talent_id, proposed) values (v_appr, '{}'::jsonb);
    perform public.record_talent_edit_review(v_appr, v_reviewer_a, 'approve');
    select applied into v_applied
      from public.record_talent_edit_review(v_appr, v_reviewer_b, 'approve');

    select count(*) into v_n from public.talent_media
     where talent_id = v_appr and approved_at is null;
    select count(*) into v_state from public.talent_profile_edits where talent_id = v_appr;

    v_results := v_results || E'\n'
      || case when v_applied and v_n = 0 and v_state = '0' then 'PASS' else 'FAIL' end
      || '   3  a media-only edit applies (applied: ' || coalesce(v_applied::text,'null')
      || ', images pending: ' || v_n || ', slot rows: ' || v_state || ')';

    select to_jsonb(t) into v_after from public.profiles_talent t where t.id = v_appr;
    v_results := v_results || E'\n'
      || case when v_after = v_before then 'PASS' else 'FAIL' end
      || '   4  a media-only apply leaves profiles_talent untouched';
  exception when others then
    v_err := sqlstate || ' ' || sqlerrm;
    v_results := v_results || E'\n' || 'FAIL   3  a media-only edit could not be applied (' || v_err || ')';
    v_results := v_results || E'\n' || 'SKIP   4  not reached';
  end;

  -- 5 ── A field edit still applies and still writes the value. The empty
  --      branch must not have bypassed the write for everyone.
  delete from public.talent_edit_decisions where talent_id = v_appr;
  delete from public.talent_profile_edits  where talent_id = v_appr;
  begin
    insert into public.talent_profile_edits (talent_id, proposed)
    values (v_appr, jsonb_build_object('bio', 'harness field edit'));
    perform public.record_talent_edit_review(v_appr, v_reviewer_a, 'approve');
    perform public.record_talent_edit_review(v_appr, v_reviewer_b, 'approve');
    select t.bio into v_bio from public.profiles_talent t where t.id = v_appr;
    v_results := v_results || E'\n'
      || case when v_bio = 'harness field edit' then 'PASS' else 'FAIL' end
      || '   5  a field edit still applies and writes the value';
  exception when others then
    v_results := v_results || E'\n'
      || 'FAIL   5  a field edit could not be applied (' || sqlstate || ' ' || sqlerrm || ')';
  end;

  -- 6 ── A key outside the review tier is still refused at apply. The
  --      validation must still run whenever there ARE keys.
  delete from public.talent_edit_decisions where talent_id = v_appr;
  delete from public.talent_profile_edits  where talent_id = v_appr;
  begin
    insert into public.talent_profile_edits (talent_id, proposed)
    values (v_appr, jsonb_build_object('is_public', false));
    perform public.record_talent_edit_review(v_appr, v_reviewer_a, 'approve');
    perform public.record_talent_edit_review(v_appr, v_reviewer_b, 'approve');
    v_results := v_results || E'\n' || 'FAIL   6  a non-review-tier key was applied';
  exception
    when invalid_parameter_value then
      v_results := v_results || E'\n' || 'PASS   6  a non-review-tier key is still refused (22023)';
    when others then
      v_results := v_results || E'\n'
        || 'FAIL   6  wrong error for a non-review-tier key (' || sqlstate || ')';
  end;

  -- 7 ── Rejecting a media-only edit must NOT publish the images. A reviewer
  --      who says no to a photo has to leave it invisible.
  delete from public.talent_edit_decisions where talent_id = v_appr;
  delete from public.talent_profile_edits  where talent_id = v_appr;
  delete from public.talent_media where cloudinary_public_id like 'harness/%';

  insert into public.talent_media
    (talent_id, cloudinary_public_id, resource_type, media_type, sort_order)
  values (v_appr, 'harness/rejected-image', 'image', 'gallery', 91);

  begin
    insert into public.talent_profile_edits (talent_id, proposed) values (v_appr, '{}'::jsonb);
    perform public.record_talent_edit_review(
      v_appr, v_reviewer_a, 'reject', 'unsuitable_content', null);
    select count(*) into v_n from public.talent_media
     where talent_id = v_appr and approved_at is null;
    select e.status into v_state from public.talent_profile_edits e where e.talent_id = v_appr;
    v_results := v_results || E'\n'
      || case when v_n = 1 and v_state = 'rejected' then 'PASS' else 'FAIL' end
      || '   7  rejecting a media-only edit leaves the image pending (pending: '
      || v_n || ', status: ' || coalesce(v_state,'none') || ')';
  exception when others then
    v_results := v_results || E'\n'
      || 'FAIL   7  a media-only edit could not be rejected (' || sqlstate || ' ' || sqlerrm || ')';
  end;

  raise exception 'RESULTS %', v_results;
end $$;
