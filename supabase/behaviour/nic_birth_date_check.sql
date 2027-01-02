-- Behavioural test: the NIC number and the date of birth must agree
-- Migration: 20270103040000_nic_birth_date_check.sql
--
-- Nine cases, one transaction, always rolled back. A successful run reports
-- ERROR: P0001: RESULTS followed by nine PASS lines.
--
-- Needs one profile under review with a complete identity row, and one named
-- reviewer. The comparison itself lives in submit-nic and is not tested here.

do $$
declare
  v_talent uuid; v_user uuid; v_dob date; v_reviewer uuid;
  v_status text; v_row record; v_n integer;
  out_text text := E'\n';
begin
  select t.id, t.user_id, t.date_of_birth into v_talent, v_user, v_dob
    from public.profiles_talent t
    join public.talent_identity ti on ti.talent_id = t.id
   where t.approval_status = 'pending_approval'
     and ti.nic_hash is not null and ti.nic_front_public_id is not null
     and ti.nic_back_public_id is not null and ti.kyc_deletion_requested_at is null
   order by t.created_at limit 1;
  select r.user_id into v_reviewer from public.reviewers r limit 1;

  if v_talent is null or v_reviewer is null then
    raise exception 'RESULTS skipped: needs a profile under review and a named reviewer.';
  end if;

  perform set_config('en4.admin_override', 'on', true);
  update public.profiles_talent set approval_status = 'draft' where id = v_talent;
  update public.talent_identity
     set nic_checked_dob = null, nic_dob_mismatch_count = 2 where talent_id = v_talent;
  perform set_config('en4.admin_override', 'off', true);
  perform set_config('request.jwt.claims',
    json_build_object('sub', v_user, 'role', 'authenticated')::text, true);

  -- 1. Never checked: cannot be submitted.
  set local role authenticated;
  begin
    update public.profiles_talent set approval_status = 'pending_approval' where id = v_talent;
    out_text := out_text || '1 unchecked_refused: FAIL (accepted)' || E'\n';
  exception when check_violation then
    out_text := out_text || '1 unchecked_refused: '
      || case when sqlerrm like 'Please enter your NIC number again%' then 'PASS ' else 'FAIL ' end
      || sqlstate || ' ' || sqlerrm || E'\n';
  end;

  -- 2. Checked against a different date: cannot be submitted.
  reset role;
  update public.talent_identity set nic_checked_dob = v_dob - 1 where talent_id = v_talent;
  set local role authenticated;
  begin
    update public.profiles_talent set approval_status = 'pending_approval' where id = v_talent;
    out_text := out_text || '2 changed_date_refused: FAIL (accepted)' || E'\n';
  exception when check_violation then
    out_text := out_text || '2 changed_date_refused: '
      || case when sqlerrm like 'Please enter your NIC number again%' then 'PASS ' else 'FAIL ' end
      || sqlstate || E'\n';
  end;

  -- 3. A performer cannot write the result themselves.
  begin
    update public.talent_identity set nic_checked_dob = v_dob where talent_id = v_talent;
    out_text := out_text || '3 self_update_refused: FAIL (accepted)' || E'\n';
  exception when insufficient_privilege then
    out_text := out_text || '3 self_update_refused: PASS ' || sqlstate || E'\n';
  end;

  -- 4. Nor create a row that says it is verified.
  begin
    insert into public.talent_identity (talent_id, kyc_status) values (v_talent, 'pending');
    out_text := out_text || '4 self_insert_refused: FAIL (accepted)' || E'\n';
  exception
    when insufficient_privilege then
      out_text := out_text || '4 self_insert_refused: PASS ' || sqlstate || E'\n';
    when unique_violation then
      out_text := out_text || '4 self_insert_refused: FAIL reached the table ' || sqlstate || E'\n';
  end;

  -- 5. Nor read the reviewer's view of it.
  begin
    select * into v_row from public.reviewer_nic_check(v_talent);
    out_text := out_text || '5 panel_read_refused_to_performer: FAIL (accepted)' || E'\n';
  exception when insufficient_privilege then
    out_text := out_text || '5 panel_read_refused_to_performer: PASS ' || sqlstate || E'\n';
  end;

  -- 6. ANTI-GOAL. A matching check must still let the profile through.
  reset role;
  update public.talent_identity set nic_checked_dob = v_dob where talent_id = v_talent;
  set local role authenticated;
  begin
    update public.profiles_talent set approval_status = 'pending_approval' where id = v_talent;
    select approval_status::text into v_status from public.profiles_talent where id = v_talent;
    out_text := out_text || '6 matching_allowed: '
      || case when v_status = 'pending_approval' then 'PASS' else 'FAIL ' || v_status end || E'\n';
  exception when others then
    out_text := out_text || '6 matching_allowed: FAIL ' || sqlstate || ' ' || sqlerrm || E'\n';
  end;

  -- 7. Under review, the result is locked like the rest of the identity.
  reset role;
  set local role service_role;
  begin
    update public.talent_identity set nic_checked_dob = v_dob - 1 where talent_id = v_talent;
    out_text := out_text || '7 locked_under_review: FAIL (accepted)' || E'\n';
  exception when insufficient_privilege then
    out_text := out_text || '7 locked_under_review: PASS ' || sqlstate || E'\n';
  end;

  -- 8. A named reviewer sees the date, the result and the blocked attempts.
  reset role;
  perform set_config('request.jwt.claims',
    json_build_object('sub', v_reviewer, 'role', 'authenticated')::text, true);
  set local role authenticated;
  begin
    select * into v_row from public.reviewer_nic_check(v_talent);
    out_text := out_text || '8 reviewer_sees_result: '
      || case when v_row.date_of_birth = v_dob and v_row.matches_nic and v_row.blocked_attempts = 2
              then 'PASS' else 'FAIL ' || v_row::text end || E'\n';
  exception when others then
    out_text := out_text || '8 reviewer_sees_result: FAIL ' || sqlstate || ' ' || sqlerrm || E'\n';
  end;

  -- 9. Erasure clears it. Same columns as anonymise_talent, which names none of ours.
  reset role;
  set local role service_role;
  begin
    update public.talent_identity
       set nic_front_public_id = null, nic_back_public_id = null, nic_hash = null,
           nic_last_four = null, kyc_deletion_requested_at = now()
     where talent_id = v_talent;
    select count(*) into v_n from public.talent_identity
     where talent_id = v_talent and nic_checked_dob is null and nic_dob_mismatch_count = 0;
    out_text := out_text || '9 erasure_clears_check: '
      || case when v_n = 1 then 'PASS' else 'FAIL not cleared' end || E'\n';
  exception when others then
    out_text := out_text || '9 erasure_clears_check: FAIL ' || sqlstate || ' ' || sqlerrm || E'\n';
  end;

  raise exception 'RESULTS %', out_text;
end $$;
