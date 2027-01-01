-- Behavioural harness: what an erasure reaches beyond the profile row
-- (migration 20270101060000_erasure_covers_account_and_pending_edit).
--
-- A PASS run ends with  P0001  RESULTS ...  and every line reading PASS.
-- The final raise rolls back everything this script did.
-- Run it BEFORE that migration and the cases that prove the gap FAIL.
--
-- Fixtures are resolved by lookup. Needs two talents, one of them approved.

do $$
declare
  a_id uuid; a_user uuid;          -- the person being erased
  b_id uuid; b_user uuid;          -- a bystander
  rev  uuid;
  r    jsonb;
  n    integer;
  seeded integer;
  txt  text;
  out_text text := E'\n';
begin
  perform set_config('en4.admin_override', '', true);
  set local request.jwt.claims = '{}';

  select t.id, t.user_id into a_id, a_user
    from public.profiles_talent t join public.profiles_users u on u.id = t.user_id
   where t.approval_status = 'approved' and u.role = 'talent' order by t.id limit 1;
  select t.id, t.user_id into b_id, b_user
    from public.profiles_talent t
   where t.id <> a_id and t.stage_name <> 'Deleted user' order by t.id limit 1;
  select u.id into rev from public.profiles_users u where u.role = 'admin' order by u.id limit 1;
  if a_id is null or b_id is null or rev is null then
    raise exception 'RESULTS %', E'\nABORT  fixtures missing';
  end if;

  -- ── A session cannot name photos in its own edit ─────────────────────────
  delete from public.talent_profile_edits where talent_id = a_id;
  execute format('set local request.jwt.claims = %L',
    json_build_object('sub', a_user, 'role', 'authenticated')::text);
  set local role authenticated;
  begin
    insert into public.talent_profile_edits (talent_id, proposed)
    values (a_id, '{"profile_photo_public_id":"someone/elses"}');
    out_text := out_text || ' 1 session_cannot_name_a_photo: FAIL (accepted)' || E'\n';
  exception when insufficient_privilege then
    out_text := out_text || ' 1 session_cannot_name_a_photo: PASS' || E'\n';
  end;
  delete from public.talent_profile_edits where talent_id = a_id;
  begin
    insert into public.talent_profile_edits (talent_id, proposed) values (a_id, '{"bio":"new words"}');
    out_text := out_text || ' 2 session_text_edit_still_works: PASS' || E'\n';
  exception when others then
    out_text := out_text || ' 2 session_text_edit_still_works: FAIL ' || sqlstate || E'\n';
  end;
  reset role;
  set local request.jwt.claims = '{}';
  delete from public.talent_profile_edits where talent_id = a_id;

  -- ── Everything an erasure should reach ───────────────────────────────────
  set local role service_role;
  begin
    insert into public.talent_profile_edits (talent_id, proposed)
    values (a_id, '{"full_name":"New Name","profile_photo_url":"u","profile_photo_public_id":"harness/staged"}');
    out_text := out_text || ' 3 upload_function_can_stage_a_photo: PASS' || E'\n';
  exception when others then
    out_text := out_text || ' 3 upload_function_can_stage_a_photo: FAIL ' || sqlstate || E'\n';
  end;
  reset role;

  update public.profiles_talent set type_of_ensemble = 'guitar by Nimal' where id = a_id;
  update public.profiles_users set phone = '0770000000', date_of_birth = '1990-01-01' where id = a_user;
  insert into public.talent_contact (talent_id, email, mobile)
  values (a_id, 'Contact-A@harness.test', '0770000001')
  on conflict (talent_id) do update set email = excluded.email;
  insert into public.email_deliveries (resend_id, recipient, bounced_at, bounce_reason)
  values ('harness-1', (select email from public.profiles_users where id = a_user), now(), 'no such user'),
         ('harness-2', 'contact-a@harness.test', null, null),
         ('harness-3', 'someone-else@harness.test', null, null),
         ('harness-4', (select email from public.profiles_users where id = b_user), null, null);
  insert into public.notifications (user_id, type, related_entity_id, message_preview, channel)
  select a_user, (enum_range(null::public.notifications_type))[1], b.id, 'Hello', 'in_app'
    from public.bookings b limit 1;
  get diagnostics seeded = row_count;
  perform set_config('en4.admin_override', 'on', true);
  delete from public.talent_approvals where talent_id = a_id;
  insert into public.talent_approvals (talent_id, approver_id, review_cycle, decision, reason, note)
  values (a_id, rev, 99, 'reject', 'other', 'personal remark');
  insert into public.talent_edit_decisions (talent_id, approver_id, submitted_at, decision, reason, note, edit_id)
  values (a_id, rev, now(), 'reject', 'other', 'personal remark', gen_random_uuid());
  perform set_config('en4.admin_override', '', true);

  select to_jsonb(x) into r from public.anonymise_talent(a_id, null, 'harness') x;

  select count(*) into n from public.profiles_users
   where id = a_user and email like 'erased-%@erased.invalid' and phone is null and date_of_birth is null;
  out_text := out_text || ' 4 account_details_gone: ' || case when n = 1 then 'PASS' else 'FAIL' end || E'\n';

  out_text := out_text || ' 5 tells_caller_to_close_sign_in: '
    || case when (r ->> 'account_erasable')::boolean then 'PASS' else 'FAIL' end || E'\n';

  select count(*) into n from public.talent_profile_edits where talent_id = a_id;
  out_text := out_text || ' 6 pending_edit_gone: ' || case when n = 0 then 'PASS' else 'FAIL' end || E'\n';

  select count(*) into n from public.pending_object_deletions
   where object_key = 'harness/staged' and deleted_at is null;
  out_text := out_text || ' 7 staged_photo_queued: ' || case when n = 1 then 'PASS' else 'FAIL' end || E'\n';

  select count(*) into n from public.email_deliveries
   where resend_id in ('harness-1', 'harness-2') and recipient is null and bounce_reason is null;
  out_text := out_text || ' 8 email_addresses_blanked: ' || case when n = 2 then 'PASS' else 'FAIL ' || n end || E'\n';

  select count(*) into n from public.email_deliveries
   where resend_id in ('harness-3', 'harness-4') and recipient is not null;
  out_text := out_text || ' 9 other_peoples_email_records_kept: ' || case when n = 2 then 'PASS' else 'FAIL ' || n end || E'\n';

  select count(*) into n from public.notifications where user_id = a_user;
  out_text := out_text || '10 notifications_gone: ' || case when seeded = 0 then 'SKIP (no booking to attach one to)' when n = 0 then 'PASS' else 'FAIL' end || E'\n';

  select count(*) filter (where note is null and decision = 'reject') into n from (
    select note, decision from public.talent_approvals where talent_id = a_id
    union all select note, decision from public.talent_edit_decisions where talent_id = a_id) d;
  out_text := out_text || '11 review_notes_blanked_decisions_kept: ' || case when n >= 2 then 'PASS' else 'FAIL ' || n end || E'\n';

  begin
    update public.talent_edit_decisions set decision = 'approve', reason = null where talent_id = a_id;
    out_text := out_text || '12 decisions_still_append_only: FAIL (accepted)' || E'\n';
  exception when insufficient_privilege then
    out_text := out_text || '12 decisions_still_append_only: PASS' || E'\n';
  end;

  select count(*) into n from public.audit_log a
   where a.record_id = a_id and a.action = 'erase'
     and a.new_values -> 'rows_deleted_from' ? 'talent_profile_edits'
     and a.new_values -> 'account_erased' = 'true'::jsonb;
  out_text := out_text || '13 audit_record_says_so: ' || case when n >= 1 then 'PASS' else 'FAIL' end || E'\n';

  select count(*) into n from public.profiles_talent where id = a_id and type_of_ensemble = '';
  out_text := out_text || '16 line_up_cleared: ' || case when n = 1 then 'PASS' else 'FAIL' end || E'\n';

  -- erase-talent is safe to run again if closing the sign-in failed.
  begin
    select to_jsonb(x) into r from public.anonymise_talent(a_id, null, 'harness again') x;
    out_text := out_text || '14 can_be_run_again: '
      || case when (r ->> 'account_erasable')::boolean and (r ->> 'objects_queued')::int = 0
              then 'PASS' else 'FAIL ' || r::text end || E'\n';
  exception when others then
    out_text := out_text || '14 can_be_run_again: FAIL ' || sqlstate || ' ' || sqlerrm || E'\n';
  end;

  -- ── An account that is more than a talent keeps its sign-in ──────────────
  select email into txt from public.profiles_users where id = b_user;
  update public.profiles_users set role = 'admin' where id = b_user;
  select to_jsonb(x) into r from public.anonymise_talent(b_id, null, 'harness') x;
  select count(*) into n from public.profiles_users where id = b_user and email = txt;
  out_text := out_text || '15 admin_account_left_alone: '
    || case when n = 1 and (r ->> 'account_erasable')::boolean is false then 'PASS' else 'FAIL' end || E'\n';

  raise exception 'RESULTS %', out_text;
end $$;
