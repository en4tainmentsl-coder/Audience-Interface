-- Behavioural test: rejected and never-submitted profiles are erased after 14 days
-- Migration: 20270103050000_expire_unfinished_profiles.sql
--
-- Seventeen cases, one transaction, always rolled back. A successful run reports
-- ERROR: P0001: RESULTS followed by seventeen PASS lines.
--
-- Needs one profile under review with a complete identity row, one approved
-- profile and one named reviewer. The calendar is moved with p_today rather than
-- by back-dating rows, because z_set_updated_at stamps every write with now().

do $$
declare
  v_t uuid; v_user uuid; v_approved uuid; v_reviewer uuid; v_hash text;
  d0 date := (now() at time zone 'Asia/Colombo')::date;
  v_act timestamptz; v_action text; v_deadline date; v_n integer; v_row record;
  out_text text := E'\n';

  -- shorthand
  ok boolean;
begin
  select t.id, t.user_id, ti.nic_hash into v_t, v_user, v_hash
    from public.profiles_talent t
    join public.talent_identity ti on ti.talent_id = t.id
   where t.approval_status = 'pending_approval' and ti.nic_hash is not null
     and ti.nic_front_public_id is not null and ti.nic_back_public_id is not null
     and not ti.kyc_legal_hold
     and not exists (select 1 from public.bookings b where b.talent_id = t.id)
   order by t.created_at limit 1;
  select t.id into v_approved from public.profiles_talent t
   where t.approval_status = 'approved' and t.full_name <> '' limit 1;
  select r.user_id into v_reviewer from public.reviewers r where r.user_id <> v_user limit 1;
  if v_t is null or v_approved is null or v_reviewer is null then
    raise exception 'RESULTS skipped: fixtures missing.';
  end if;

  delete from public.talent_expiry where talent_id in (v_t, v_approved);
  perform set_config('en4.admin_override', 'on', true);

  -- 1. ANTI-GOAL. A profile under review is never touched, however long it waits.
  select count(*) into v_n from public.talent_expiry_plan(d0 + 400) where talent_id = v_t;
  out_text := out_text || '1 under_review_never_due: ' || case when v_n = 0 then 'PASS' else 'FAIL' end || E'\n';

  -- 2. ANTI-GOAL. Nor an approved one.
  select count(*) into v_n from public.talent_expiry_plan(d0 + 400) where talent_id = v_approved;
  out_text := out_text || '2 approved_never_due: ' || case when v_n = 0 then 'PASS' else 'FAIL' end || E'\n';

  update public.profiles_talent
     set approval_status = 'rejected', rejection_reason = 'identity_mismatch', reviewed_at = now()
   where id = v_t;

  -- 3-5. Day 6 nothing, day 7 first warning, day 12 final warning.
  select count(*) into v_n from public.talent_expiry_plan(d0 + 6) where talent_id = v_t;
  out_text := out_text || '3 day_6_nothing: ' || case when v_n = 0 then 'PASS' else 'FAIL' end || E'\n';

  select p.action, p.deadline, p.last_activity into v_action, v_deadline, v_act
    from public.talent_expiry_plan(d0 + 7) p where p.talent_id = v_t;
  out_text := out_text || '4 day_7_first_warning: '
    || case when v_action = 'first_warning' and v_deadline = d0 + 14 then 'PASS'
            else 'FAIL ' || coalesce(v_action, 'none') || ' ' || coalesce(v_deadline::text, '') end || E'\n';
  perform public.record_talent_expiry_warning(v_t, v_act, false);

  select p.action into v_action from public.talent_expiry_plan(d0 + 12) p where p.talent_id = v_t;
  out_text := out_text || '5 day_12_final_warning: '
    || case when v_action = 'final_warning' then 'PASS' else 'FAIL ' || coalesce(v_action, 'none') end || E'\n';

  -- 6. Without a final warning nothing is erased, even a year later.
  select count(*) into v_n from public.expire_talent(v_t, d0 + 365);
  out_text := out_text || '6 never_erased_unwarned: ' || case when v_n = 0 then 'PASS' else 'FAIL' end || E'\n';

  -- 7. Warned late: the deadline moves, so there are always two days.
  perform public.record_talent_expiry_warning(v_t, v_act, true);
  update public.talent_expiry set final_warning_at = now() + interval '20 days' where talent_id = v_t;
  select count(*) into v_n from public.expire_talent(v_t, d0 + 22);
  out_text := out_text || '7 late_warning_keeps_two_days: ' || case when v_n = 0 then 'PASS' else 'FAIL' end || E'\n';

  -- 8. The last day belongs to the performer.
  update public.talent_expiry set final_warning_at = now() + interval '12 days' where talent_id = v_t;
  select count(*) into v_n from public.expire_talent(v_t, d0 + 14);
  out_text := out_text || '8 not_on_the_last_day: ' || case when v_n = 0 then 'PASS' else 'FAIL' end || E'\n';

  -- 9. A change since the warnings makes them void.
  update public.talent_expiry set last_activity = last_activity - interval '1 hour' where talent_id = v_t;
  select count(*) into v_n from public.expire_talent(v_t, d0 + 15);
  select p.action into v_action from public.talent_expiry_plan(d0 + 15) p where p.talent_id = v_t;
  out_text := out_text || '9 activity_voids_warnings: '
    || case when v_n = 0 and v_action = 'final_warning' then 'PASS' else 'FAIL ' || coalesce(v_action, 'none') end || E'\n';
  update public.talent_expiry set last_activity = v_act where talent_id = v_t;

  -- 10. A legal hold stops it.
  update public.talent_identity set kyc_legal_hold = true where talent_id = v_t;
  select count(*) into v_n from public.talent_expiry_plan(d0 + 60) where talent_id = v_t;
  out_text := out_text || '10 legal_hold_stops_it: ' || case when v_n = 0 then 'PASS' else 'FAIL' end || E'\n';
  update public.talent_identity set kyc_legal_hold = false where talent_id = v_t;

  -- 11. So does an exemption.
  update public.talent_expiry set exempt_reason = 'probe' where talent_id = v_t;
  select count(*) into v_n from public.talent_expiry_plan(d0 + 60) where talent_id = v_t;
  out_text := out_text || '11 exempt_stops_it: ' || case when v_n = 0 then 'PASS' else 'FAIL' end || E'\n';
  update public.talent_expiry set exempt_reason = null where talent_id = v_t;

  -- 12. Nobody signed in can read or run any of it.
  perform set_config('request.jwt.claims', json_build_object('sub', v_user, 'role', 'authenticated')::text, true);
  set local role authenticated;
  ok := true;
  begin perform 1 from public.rejected_identities; ok := false; exception when insufficient_privilege then null; end;
  begin perform 1 from public.talent_expiry; ok := false; exception when insufficient_privilege then null; end;
  begin perform public.expire_talent(v_t, d0 + 15); ok := false; exception when insufficient_privilege then null; end;
  begin perform public.run_profile_expiry(); ok := false; exception when insufficient_privilege then null; end;
  begin perform public.reviewer_prior_rejection(v_t); ok := false; exception when insufficient_privilege then null; end;
  reset role;
  perform set_config('request.jwt.claims', '', true);
  out_text := out_text || '12 closed_to_accounts: ' || case when ok then 'PASS' else 'FAIL' end || E'\n';

  -- 13. Day 15, warned on day 12: erased, as the Edge Function's own role.
  update public.talent_expiry set last_activity =
    (select p.last_activity from public.talent_expiry_plan(d0 + 15) p where p.talent_id = v_t)
   where talent_id = v_t;
  perform set_config('en4.admin_override', 'off', true);
  set local role service_role;
  select * into v_row from public.expire_talent(v_t, d0 + 15);
  reset role;
  select count(*) into v_n from public.profiles_talent t
    join public.talent_identity ti on ti.talent_id = t.id
   where t.id = v_t and t.full_name = '' and t.date_of_birth is null and t.bio is null
     and ti.nic_hash is null and ti.nic_last_four is null and ti.nic_front_public_id is null
     and not exists (select 1 from public.talent_contact c where c.talent_id = v_t)
     and not exists (select 1 from public.talent_media m where m.talent_id = v_t);
  out_text := out_text || '13 erased_on_day_15: '
    || case when v_row.erased_user_id = v_user and v_n = 1 then 'PASS' else 'FAIL rows ' || v_n end || E'\n';

  -- 14. What is kept: the code, a date and a reason, for 12 months.
  select count(*) into v_n from public.rejected_identities r
   where r.nic_hash = v_hash and r.reason = 'identity_mismatch' and r.rejected_on = d0
     and r.expires_on = (d0 + 15 + interval '12 months')::date;
  out_text := out_text || '14 record_kept_12_months: ' || case when v_n = 1 then 'PASS' else 'FAIL' end || E'\n';

  -- 15. Erased once, not again.
  select count(*) into v_n from public.talent_expiry_plan(d0 + 400) where talent_id = v_t;
  out_text := out_text || '15 not_due_again: ' || case when v_n = 0 then 'PASS' else 'FAIL' end || E'\n';

  -- 16. The same NIC on another profile: the reviewer is told.
  perform set_config('en4.admin_override', 'on', true);
  update public.talent_identity set nic_hash = v_hash where talent_id = v_approved;
  perform set_config('request.jwt.claims', json_build_object('sub', v_reviewer, 'role', 'authenticated')::text, true);
  set local role authenticated;
  select count(*) into v_n from public.reviewer_prior_rejection(v_approved) where reason = 'identity_mismatch';
  reset role;
  out_text := out_text || '16 reviewer_told_of_same_nic: ' || case when v_n = 1 then 'PASS' else 'FAIL' end || E'\n';

  -- 17. And the record goes when its time is up.
  update public.rejected_identities set expires_on = d0 - 1 where nic_hash = v_hash;
  perform public.purge_rejected_identities();
  select count(*) into v_n from public.rejected_identities where nic_hash = v_hash;
  out_text := out_text || '17 record_purged: ' || case when v_n = 0 then 'PASS' else 'FAIL' end || E'\n';

  raise exception 'RESULTS %', out_text;
end $$;
