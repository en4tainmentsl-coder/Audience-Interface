-- Behavioural harness: resubmitting a rejected profile
-- (migration 20270101140000_resubmission_clears_rejected_identity).
--
-- A PASS run ends with  P0001  RESULTS ...  and every line reading PASS.
-- The final raise rolls back everything this script did.
-- Needs one approved talent with a complete identity.

do $$
declare
  a_id uuid; a_user uuid; rev uuid;
  st text; ap text;
  out_text text := E'\n';
begin
  set local request.jwt.claims = '{}';
  select t.id, t.user_id into a_id, a_user
    from public.profiles_talent t
    join public.talent_identity i on i.talent_id = t.id
   where t.approval_status = 'approved'
     and i.nic_hash is not null and i.nic_front_public_id is not null and i.nic_back_public_id is not null
   order by t.id limit 1;
  select r.user_id into rev from public.reviewers r where r.revoked_at is null limit 1;
  if a_id is null or rev is null then
    raise exception 'RESULTS %', E'\nABORT  fixtures missing';
  end if;

  perform set_config('en4.admin_override', 'on', true);
  update public.profiles_talent set approval_status = 'pending_approval' where id = a_id;
  perform set_config('en4.admin_override', '', true);
  select kyc_status into st from public.talent_identity where talent_id = a_id;
  out_text := out_text || '1 verified_identity_not_touched: ' || case when st = 'verified' then 'PASS' else 'FAIL ' || st end || E'\n';

  perform public.record_talent_review_as(a_id, rev, 'reject', 'documents_unclear', 'harness');
  select kyc_status into st from public.talent_identity where talent_id = a_id;
  out_text := out_text || '2 rejection_marks_identity: ' || case when st = 'rejected' then 'PASS' else 'FAIL ' || st end || E'\n';

  -- The performer's own session, exactly as the app submits it.
  execute format('set local request.jwt.claims = %L',
    json_build_object('sub', a_user, 'role', 'authenticated')::text);
  set local role authenticated;
  begin
    update public.profiles_talent set approval_status = 'pending_approval' where id = a_id;
  exception when others then
    out_text := out_text || '  (submit refused: ' || sqlstate || ' ' || sqlerrm || ')' || E'\n';
  end;
  reset role;
  set local request.jwt.claims = '{}';
  select t.approval_status, i.kyc_status into ap, st
    from public.profiles_talent t join public.talent_identity i on i.talent_id = t.id where t.id = a_id;
  out_text := out_text || '3 resubmission_reopens_identity: '
    || case when ap = 'pending_approval' and st = 'submitted' then 'PASS' else 'FAIL ' || ap || '/' || st end || E'\n';

  out_text := out_text || '4 not_callable_by_sessions: '
    || case when has_function_privilege('authenticated', 'public.reopen_rejected_identity_on_submit()', 'execute')
              or has_function_privilege('anon', 'public.reopen_rejected_identity_on_submit()', 'execute')
            then 'FAIL' else 'PASS' end || E'\n';

  raise exception 'RESULTS %', out_text;
end $$;
