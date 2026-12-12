-- Behavioural test: public.record_talent_edit_review
-- Migration: 20261212010000_talent_edit_decisions.sql
-- Decision:  D-033 point 4 (the rule), D-060 (the tiers)
--
-- Twelve cases, one transaction, always rolled back. A successful run reports
-- ERROR: P0001: RESULTS followed by twelve lines.
--
-- Case 12 is NOT a behavioural test and says so: two reviewers approving at
-- the same instant cannot be simulated from one session, because this project
-- has neither pg_background nor dblink. The row lock is asserted structurally
-- and the race is recorded as untested rather than claimed as passing.

do $$
declare
  appr_talent uuid; appr_user uuid; appr_bio text;
  unap_talent uuid;
  rev_a uuid; rev_b uuid;
  out_text text := E'\n';
  v_now int; v_req int; v_applied boolean;
  v_bio text; v_status text; v_count int; v_src text;
begin
  select t.id, t.user_id, t.bio into appr_talent, appr_user, appr_bio
    from public.profiles_talent t join public.profiles_users u on u.id = t.user_id
   where t.approval_status = 'approved' and u.role = 'talent'
   order by t.created_at limit 1;

  select t.id into unap_talent
    from public.profiles_talent t
   where t.approval_status <> 'approved' order by t.created_at limit 1;

  select user_id into rev_a from public.reviewers
   where revoked_at is null order by granted_at limit 1;
  select user_id into rev_b from public.reviewers
   where revoked_at is null and user_id <> rev_a order by granted_at limit 1;

  if appr_talent is null or unap_talent is null or rev_b is null then
    raise exception
      'RESULTS skipped: needs an approved talent, an unapproved one, and two active reviewers.';
  end if;

  delete from public.talent_profile_edits where talent_id in (appr_talent, unap_talent);

  -- 1. Someone who is not a named reviewer cannot decide.
  begin
    perform public.record_talent_edit_review(appr_talent, appr_user, 'approve');
    out_text := out_text || '1 non_reviewer_refused: FAIL (accepted)' || E'\n';
  exception when insufficient_privilege then
    out_text := out_text || '1 non_reviewer_refused: PASS ' || sqlstate || E'\n';
  end;

  -- 2. There must be an edit to decide on.
  begin
    perform public.record_talent_edit_review(appr_talent, rev_a, 'approve');
    out_text := out_text || '2 no_pending_edit_refused: FAIL (accepted)' || E'\n';
  exception when no_data_found or undefined_object then
    out_text := out_text || '2 no_pending_edit_refused: PASS ' || sqlstate || E'\n';
  when others then
    out_text := out_text || '2 no_pending_edit_refused: '
      || case when sqlstate = '42704' then 'PASS 42704'
              else 'FAIL ' || sqlstate end || E'\n';
  end;

  insert into public.talent_profile_edits (talent_id, proposed)
  values (appr_talent, '{"bio":"approved via two signatures"}'::jsonb);

  -- 3. One approval records a signature and changes nothing live.
  select * into v_now, v_req, v_applied
    from public.record_talent_edit_review(appr_talent, rev_a, 'approve');
  select bio into v_bio from public.profiles_talent where id = appr_talent;
  out_text := out_text || '3 first_approval_does_not_apply: '
    || case when v_now = 1 and v_applied = false and v_bio is not distinct from appr_bio
            then 'PASS' else 'FAIL now=' || v_now || ' applied=' || v_applied end || E'\n';

  -- 4. The same reviewer cannot sign twice.
  begin
    perform public.record_talent_edit_review(appr_talent, rev_a, 'approve');
    out_text := out_text || '4 same_reviewer_twice_refused: FAIL (accepted)' || E'\n';
  exception when unique_violation then
    out_text := out_text || '4 same_reviewer_twice_refused: PASS ' || sqlstate || E'\n';
  end;

  -- 5. The second distinct reviewer applies the edit and clears it.
  select * into v_now, v_req, v_applied
    from public.record_talent_edit_review(appr_talent, rev_b, 'approve');
  select bio into v_bio from public.profiles_talent where id = appr_talent;
  select count(*) into v_count from public.talent_profile_edits where talent_id = appr_talent;
  out_text := out_text || '5 second_approval_applies: '
    || case when v_applied and v_bio = 'approved via two signatures' and v_count = 0
            then 'PASS' else 'FAIL applied=' || v_applied || ' bio=' || coalesce(v_bio,'null')
                 || ' rows=' || v_count end || E'\n';

  insert into public.talent_profile_edits (talent_id, proposed)
  values (appr_talent, '{"bio":"this one gets rejected"}'::jsonb);

  -- 6. A rejection needs a reason.
  begin
    perform public.record_talent_edit_review(appr_talent, rev_a, 'reject');
    out_text := out_text || '6 reject_without_reason_refused: FAIL (accepted)' || E'\n';
  exception when others then
    out_text := out_text || '6 reject_without_reason_refused: '
      || case when sqlstate = '22023' then 'PASS 22023' else 'FAIL ' || sqlstate end || E'\n';
  end;

  -- 7. A rejection marks the edit and leaves the live row alone.
  perform public.record_talent_edit_review(
    appr_talent, rev_a, 'reject', 'unsuitable_content'::public.talent_rejection_reason, 'not this photo');
  select status into v_status from public.talent_profile_edits where talent_id = appr_talent;
  select bio into v_bio from public.profiles_talent where id = appr_talent;
  out_text := out_text || '7 reject_marks_edit_only: '
    || case when v_status = 'rejected' and v_bio = 'approved via two signatures'
            then 'PASS' else 'FAIL status=' || coalesce(v_status,'null') end || E'\n';

  -- 8. A key outside the review tier stops the apply rather than being dropped.
  delete from public.talent_profile_edits where talent_id = appr_talent;
  insert into public.talent_profile_edits (talent_id, proposed)
  values (appr_talent, '{"bio":"fine","is_verified":true}'::jsonb);
  perform public.record_talent_edit_review(appr_talent, rev_a, 'approve');
  begin
    perform public.record_talent_edit_review(appr_talent, rev_b, 'approve');
    out_text := out_text || '8 unknown_key_refused: FAIL (applied)' || E'\n';
  exception when others then
    select count(*) into v_count from public.talent_profile_edits
     where talent_id = appr_talent and status = 'pending';
    out_text := out_text || '8 unknown_key_refused: '
      || case when sqlstate = '22023' and v_count = 1 then 'PASS 22023, edit still pending'
              else 'FAIL ' || sqlstate || ' pending=' || v_count end || E'\n';
  end;

  -- 9. An edit on a profile that is no longer approved cannot be applied.
  delete from public.talent_profile_edits where talent_id = appr_talent;
  insert into public.talent_profile_edits (talent_id, proposed)
  values (unap_talent, '{"bio":"on an unapproved profile"}'::jsonb);
  begin
    perform public.record_talent_edit_review(unap_talent, rev_a, 'approve');
    out_text := out_text || '9 unapproved_profile_refused: FAIL (accepted)' || E'\n';
  exception when insufficient_privilege then
    out_text := out_text || '9 unapproved_profile_refused: PASS ' || sqlstate || E'\n';
  end;

  -- 10. A recorded decision cannot be altered.
  begin
    update public.talent_edit_decisions set decision = 'reject'
     where talent_id = appr_talent;
    out_text := out_text || '10 decision_append_only: FAIL (accepted)' || E'\n';
  exception when insufficient_privilege then
    out_text := out_text || '10 decision_append_only: PASS ' || sqlstate || E'\n';
  end;

  -- 11. Nothing reachable over PostgREST can record a signature.
  set local role authenticated;
  begin
    perform public.record_talent_edit_review(appr_talent, rev_a, 'approve');
    out_text := out_text || '11 authenticated_cannot_execute: FAIL (accepted)' || E'\n';
  exception when insufficient_privilege then
    out_text := out_text || '11 authenticated_cannot_execute: PASS ' || sqlstate || E'\n';
  end;
  reset role;

  -- 12. NOT a behavioural test. See the header.
  select pg_catalog.pg_get_functiondef(p.oid) into v_src
    from pg_catalog.pg_proc p join pg_catalog.pg_namespace n on n.oid = p.pronamespace
   where n.nspname = 'public' and p.proname = 'record_talent_edit_review';
  out_text := out_text || '12 row_lock_present_RACE_UNTESTED: '
    || case when v_src ilike '%for update%' then 'PASS (structural only)'
            else 'FAIL no FOR UPDATE' end || E'\n';

  raise exception 'RESULTS %', out_text;
end $$;