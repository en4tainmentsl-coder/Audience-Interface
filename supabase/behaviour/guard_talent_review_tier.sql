-- Behavioural test: zx_guard_talent_review_tier on public.profiles_talent
-- Migration: 20261212003000_guard_talent_review_tier.sql
-- Tiers:     D-060
--
-- Seven cases, one transaction, always rolled back. A successful run reports
-- ERROR: P0001: RESULTS followed by seven PASS lines.

do $$
declare
  appr_talent uuid; appr_user uuid; appr_bio text;
  unap_talent uuid; unap_user uuid;
  out_text text := E'\n';
  v_bio text;
begin
  select t.id, t.user_id, t.bio into appr_talent, appr_user, appr_bio
    from public.profiles_talent t join public.profiles_users u on u.id = t.user_id
   where t.approval_status = 'approved' and u.role = 'talent'
   order by t.created_at limit 1;

  select t.id, t.user_id into unap_talent, unap_user
    from public.profiles_talent t join public.profiles_users u on u.id = t.user_id
   where t.approval_status in ('draft', 'rejected') and u.role = 'talent'
   order by t.created_at limit 1;

  if appr_talent is null or unap_talent is null then
    raise exception 'RESULTS skipped: needs one approved talent and one draft or rejected one. A profile under review is frozen too, since 20270101040000.';
  end if;

  execute format('set local request.jwt.claims = %L',
                 json_build_object('sub', appr_user, 'role', 'authenticated')::text);
  set local role authenticated;

  -- 1. A review-tier change on an approved profile is refused.
  begin
    update public.profiles_talent set bio = 'changed without review'
     where id = appr_talent;
    out_text := out_text || '1 review_tier_on_approved_refused: FAIL (accepted)' || E'\n';
  exception when insufficient_privilege then
    out_text := out_text || '1 review_tier_on_approved_refused: PASS ' || sqlstate || E'\n';
  end;

  -- 2. A locked field on an approved profile is refused.
  begin
    update public.profiles_talent set full_name = 'Someone Else'
     where id = appr_talent;
    out_text := out_text || '2 locked_on_approved_refused: FAIL (accepted)' || E'\n';
  exception when insufficient_privilege then
    out_text := out_text || '2 locked_on_approved_refused: PASS ' || sqlstate || E'\n';
  end;

  -- 3. Changing nothing is not an edit. A no-op save must not raise.
  begin
    update public.profiles_talent set bio = appr_bio where id = appr_talent;
    out_text := out_text || '3 noop_save_allowed: PASS' || E'\n';
  exception when others then
    out_text := out_text || '3 noop_save_allowed: FAIL ' || sqlstate || E'\n';
  end;

  -- 4. THE ANTI-GOAL CASE. A talent fixing an unapproved profile is not
  --    locked out of their own bio.
  execute format('set local request.jwt.claims = %L',
                 json_build_object('sub', unap_user, 'role', 'authenticated')::text);
  begin
    update public.profiles_talent set bio = 'fixing my rejected profile'
     where id = unap_talent;
    select bio into v_bio from public.profiles_talent where id = unap_talent;
    out_text := out_text || '4 edit_on_unapproved_allowed: '
      || case when v_bio = 'fixing my rejected profile' then 'PASS'
              else 'FAIL not written' end || E'\n';
  exception when others then
    out_text := out_text || '4 edit_on_unapproved_allowed: FAIL ' || sqlstate || E'\n';
  end;

  -- 5. A locked field on an UNAPPROVED profile is still editable: the lock is
  --    a consequence of verification, not a permanent property of the column.
  begin
    update public.profiles_talent set full_name = 'Corrected Name'
     where id = unap_talent;
    out_text := out_text || '5 locked_on_unapproved_allowed: PASS' || E'\n';
  exception when others then
    out_text := out_text || '5 locked_on_unapproved_allowed: FAIL ' || sqlstate || E'\n';
  end;

  -- 6. The service role may write review-tier columns on an approved profile.
  --    record_talent_edit_review and process-upload both depend on this.
  reset role;
  set local role service_role;
  begin
    update public.profiles_talent set bio = 'applied by the review function'
     where id = appr_talent;
    out_text := out_text || '6 service_role_may_apply: PASS' || E'\n';
  exception when others then
    out_text := out_text || '6 service_role_may_apply: FAIL ' || sqlstate || E'\n';
  end;

  -- 7. The admin override bypasses, matching the sibling guards.
  reset role;
  execute format('set local request.jwt.claims = %L',
                 json_build_object('sub', appr_user, 'role', 'authenticated')::text);
  set local role authenticated;
  set local en4.admin_override = 'on';
  begin
    update public.profiles_talent set bio = 'override' where id = appr_talent;
    out_text := out_text || '7 admin_override_bypasses: PASS' || E'\n';
  exception when others then
    out_text := out_text || '7 admin_override_bypasses: FAIL ' || sqlstate || E'\n';
  end;

  reset role;
  raise exception 'RESULTS %', out_text;
end $$;
