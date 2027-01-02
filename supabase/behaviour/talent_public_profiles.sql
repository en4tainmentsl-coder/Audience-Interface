-- Behavioural test: the public cannot read a performer's private fields
-- Migration: 20270102060000_public_profiles_without_private_fields.sql
--
-- Ten cases, one transaction, always rolled back. A successful run reports
-- ERROR: P0001: RESULTS followed by ten PASS lines.
--
-- Needs one approved, public performer with an approved gallery photo, one
-- performer who is not public, and one named reviewer.

do $$
declare
  v_pub uuid; v_pub_user uuid; v_hidden uuid; v_hidden_user uuid; v_reviewer uuid;
  v_n integer; v_cols text; out_text text := E'\n';
begin
  select t.id, t.user_id into v_pub, v_pub_user from public.profiles_talent t
   where t.is_public and t.approval_status = 'approved' and t.date_of_birth is not null
     and exists (select 1 from public.talent_media m where m.talent_id = t.id and m.approved_at is not null)
   limit 1;
  select t.id, t.user_id into v_hidden, v_hidden_user from public.profiles_talent t
   where not t.is_public and t.date_of_birth is not null limit 1;
  select r.user_id into v_reviewer from public.reviewers r
   where r.user_id not in (v_pub_user, v_hidden_user) limit 1;
  if v_pub is null or v_hidden is null or v_reviewer is null then
    raise exception 'RESULTS skipped: fixtures missing.';
  end if;

  -- 1. A visitor cannot read the full table at all.
  set local role anon;
  begin
    perform t.date_of_birth from public.profiles_talent t;
    out_text := out_text || '1 visitor_refused_full_table: FAIL (accepted)' || E'\n';
  exception when insufficient_privilege then
    out_text := out_text || '1 visitor_refused_full_table: PASS ' || sqlstate || E'\n';
  end;

  -- 2. ANTI-GOAL. The visitor still sees the public profile.
  select count(*) into v_n from public.talent_public_profiles where id = v_pub;
  out_text := out_text || '2 visitor_sees_public_profile: '
    || case when v_n = 1 then 'PASS' else 'FAIL rows ' || v_n end || E'\n';

  -- 3. But not one that is not public.
  select count(*) into v_n from public.talent_public_profiles where id = v_hidden;
  out_text := out_text || '3 visitor_cannot_see_hidden_profile: '
    || case when v_n = 0 then 'PASS' else 'FAIL rows ' || v_n end || E'\n';

  -- 4. ANTI-GOAL. The public gallery still loads.
  select count(*) into v_n from public.talent_media where talent_id = v_pub;
  out_text := out_text || '4 visitor_sees_gallery: '
    || case when v_n > 0 then 'PASS' else 'FAIL none' end || E'\n';

  -- 5. The view cannot be written through.
  begin
    update public.talent_public_profiles set stage_name = 'probe' where id = v_pub;
    out_text := out_text || '5 visitor_cannot_write_view: FAIL (accepted)' || E'\n';
  exception when insufficient_privilege then
    out_text := out_text || '5 visitor_cannot_write_view: PASS ' || sqlstate || E'\n';
  end;
  reset role;

  -- 6. Signed in as someone else: no row of the public performer's full record.
  perform set_config('request.jwt.claims',
    json_build_object('sub', v_hidden_user, 'role', 'authenticated')::text, true);
  set local role authenticated;
  select count(*) into v_n from public.profiles_talent where id = v_pub;
  out_text := out_text || '6 other_account_refused_full_record: '
    || case when v_n = 0 then 'PASS' else 'FAIL rows ' || v_n end || E'\n';

  -- 7. ANTI-GOAL. Their own full record still loads.
  select count(*) into v_n from public.profiles_talent
   where id = v_hidden and date_of_birth is not null;
  out_text := out_text || '7 performer_reads_own_record: '
    || case when v_n = 1 then 'PASS' else 'FAIL rows ' || v_n end || E'\n';

  -- 8. Nor can a signed-in account write through the view.
  begin
    update public.talent_public_profiles set stage_name = 'probe' where id = v_pub;
    out_text := out_text || '8 account_cannot_write_view: FAIL (accepted)' || E'\n';
  exception when insufficient_privilege then
    out_text := out_text || '8 account_cannot_write_view: PASS ' || sqlstate || E'\n';
  end;
  reset role;

  -- 9. ANTI-GOAL. A named reviewer still reads the record they are deciding on.
  perform set_config('request.jwt.claims',
    json_build_object('sub', v_reviewer, 'role', 'authenticated')::text, true);
  set local role authenticated;
  select count(*) into v_n from public.profiles_talent where id in (v_pub, v_hidden);
  out_text := out_text || '9 reviewer_reads_record: '
    || case when v_n = 2 then 'PASS' else 'FAIL rows ' || v_n end || E'\n';
  reset role;

  -- 10. Fails if anyone later adds a private column to the view.
  select string_agg(a.attname, ', ') into v_cols from pg_attribute a
   where a.attrelid = 'public.talent_public_profiles'::regclass and a.attnum > 0
     and a.attname in ('user_id','full_name','date_of_birth','base_latitude','base_longitude',
                       'rejection_reason','rejection_note','reviewed_by','deletion_requested_at');
  out_text := out_text || '10 view_has_no_private_columns: '
    || case when v_cols is null then 'PASS' else 'FAIL ' || v_cols end || E'\n';

  raise exception 'RESULTS %', out_text;
end $$;
