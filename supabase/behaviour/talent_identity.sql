-- Behavioural test: zx_guard_identity_lock on public.talent_identity
-- Migration: 20261222003000_guard_talent_identity_lock.sql
-- Tier:      D-060 `locked`
--
-- Nine cases, one transaction, always rolled back. A successful run reports
-- ERROR: P0001: RESULTS followed by nine PASS lines.
--
-- EVERYTHING RUNS AS service_role, DELIBERATELY. talent_identity has no UPDATE
-- policy for authenticated, so an authenticated session is refused 42501 by
-- RLS before the guard is ever reached -- a case written that way would pass
-- for the wrong reason. service_role is also what submit-nic, upload-document
-- and erase-talent actually use, which is precisely why this guard, unlike
-- guard_talent_review_tier, does not exempt it.
--
-- CASE 8 ASSERTS 23514, NOT 42501, AND THAT IS NOT A MISTAKE. A lone NULL on a
-- locked column passes this guard -- erasure must be able to clear these
-- fields -- and is then refused by
-- talent_identity_complete_when_submitted_check, because for a verified talent
-- none of that CHECK's three arms holds mid-clear: the status is not
-- 'pending', the deletion flag is not yet set, and one field has just gone
-- null. Asserting 23514 rather than 42501 is what proves the guard is not the
-- thing refusing it.
--
-- That refusal is WHY erase-talent writes its clears as a single update
-- carrying kyc_deletion_requested_at (Talent_Interface #164, 2026-12-22). It
-- is a permanent property of the schema, not a defect awaiting a fix. Do not
-- change this expectation to "accepted".

do $$
declare
  appr_talent uuid; appr_hash text;
  unap_talent uuid; unap_hash text;
  out_text text := E'\n';
  v_front text; v_hash text;
begin
  select ti.talent_id, ti.nic_hash
    into appr_talent, appr_hash
    from public.talent_identity ti
    join public.profiles_talent t on t.id = ti.talent_id
   where t.approval_status = 'approved'
     and ti.kyc_deletion_requested_at is null
     and ti.nic_hash is not null
     and ti.nic_front_public_id is not null
     and ti.nic_back_public_id is not null
   order by ti.created_at limit 1;

  select ti.talent_id, ti.nic_hash
    into unap_talent, unap_hash
    from public.talent_identity ti
    join public.profiles_talent t on t.id = ti.talent_id
   where t.approval_status <> 'approved'
     and ti.nic_hash is not null
   order by ti.created_at limit 1;

  if appr_talent is null or unap_talent is null then
    raise exception
      'RESULTS skipped: needs one approved and one unapproved talent, each with a complete talent_identity row.';
  end if;

  -- A profile under review is locked too since 20270101040000, so case 6 needs
  -- this one to be a draft whatever it is today. Rolled back with the rest.
  perform set_config('en4.admin_override', 'on', true);
  update public.profiles_talent set approval_status = 'draft' where id = unap_talent;
  perform set_config('en4.admin_override', 'off', true);

  out_text := out_text || 'fixtures approved=' || appr_talent
                       || ' unapproved=' || unap_talent || E'\n';

  set local role service_role;

  -- 1. The hash a reviewer verified cannot be replaced.
  begin
    update public.talent_identity set nic_hash = 'probe-not-a-real-hash'
     where talent_id = appr_talent;
    out_text := out_text || '1 hash_change_on_approved_refused: FAIL (accepted)' || E'\n';
  exception when insufficient_privilege then
    out_text := out_text || '1 hash_change_on_approved_refused: PASS ' || sqlstate || E'\n';
  end;

  -- 2. Nor the document images. This is the upload-document:248 path.
  begin
    update public.talent_identity set nic_front_public_id = 'probe/not-a-real-key'
     where talent_id = appr_talent;
    out_text := out_text || '2 front_image_change_on_approved_refused: FAIL (accepted)' || E'\n';
  exception when insufficient_privilege then
    out_text := out_text || '2 front_image_change_on_approved_refused: PASS ' || sqlstate || E'\n';
  end;

  -- 3. Nor the bucket the documents are read from.
  begin
    update public.talent_identity set nic_storage_bucket = 'probe-bucket'
     where talent_id = appr_talent;
    out_text := out_text || '3 bucket_change_on_approved_refused: FAIL (accepted)' || E'\n';
  exception when insufficient_privilege then
    out_text := out_text || '3 bucket_change_on_approved_refused: PASS ' || sqlstate || E'\n';
  end;

  -- 4. Changing nothing is not an edit. A no-op write must not raise.
  begin
    update public.talent_identity set nic_hash = appr_hash
     where talent_id = appr_talent;
    out_text := out_text || '4 noop_write_allowed: PASS' || E'\n';
  exception when others then
    out_text := out_text || '4 noop_write_allowed: FAIL ' || sqlstate || E'\n';
  end;

  -- 5. Non-locked columns stay writable. record_talent_review_as writes these.
  begin
    update public.talent_identity set verified_at = now()
     where talent_id = appr_talent;
    out_text := out_text || '5 unlocked_column_allowed: PASS' || E'\n';
  exception when others then
    out_text := out_text || '5 unlocked_column_allowed: FAIL ' || sqlstate || E'\n';
  end;

  -- 6. ANTI-GOAL. The lock follows submission, it is not a property of the
  --    column: a talent still drafting must be able to supply a NIC.
  begin
    update public.talent_identity set nic_hash = 'probe-unapproved-hash'
     where talent_id = unap_talent;
    select nic_hash into v_hash from public.talent_identity where talent_id = unap_talent;
    out_text := out_text || '6 change_on_unapproved_allowed: '
      || case when v_hash = 'probe-unapproved-hash' then 'PASS'
              else 'FAIL not written' end || E'\n';
  exception when others then
    out_text := out_text || '6 change_on_unapproved_allowed: FAIL ' || sqlstate || E'\n';
  end;

  -- 7. The admin override bypasses the lock, matching the sibling guards.
  set local en4.admin_override = 'on';
  begin
    update public.talent_identity set nic_hash = 'probe-override-hash'
     where talent_id = appr_talent;
    out_text := out_text || '7 admin_override_bypasses: PASS' || E'\n';
  exception when others then
    out_text := out_text || '7 admin_override_bypasses: FAIL ' || sqlstate || E'\n';
  end;
  set local en4.admin_override = 'off';

  -- 8. A lone NULL passes the guard and is then refused by the CHECK. This is
  --    why erase-talent clears its columns in one update together with the
  --    deletion flag (#164). Expects 23514, NOT 42501. See the header.
  begin
    update public.talent_identity set nic_front_public_id = null
     where talent_id = appr_talent;
    out_text := out_text || '8 lone_null_hits_check_not_guard: FAIL (accepted)' || E'\n';
  exception
    when check_violation then
      out_text := out_text || '8 lone_null_hits_check_not_guard: PASS ' || sqlstate || E'\n';
    when insufficient_privilege then
      out_text := out_text || '8 lone_null_hits_check_not_guard: FAIL guard refused it ' || sqlstate || E'\n';
  end;

  -- 9. THE CASE A FLAG-BASED GUARD WOULD HAVE FAILED. anonymise_talent's own
  --    shape: all four cleared together with kyc_deletion_requested_at.
  begin
    update public.talent_identity
       set nic_front_public_id       = null,
           nic_back_public_id        = null,
           nic_hash                  = null,
           nic_last_four             = null,
           kyc_deletion_requested_at = now()
     where talent_id = appr_talent;
    select nic_front_public_id into v_front
      from public.talent_identity where talent_id = appr_talent;
    out_text := out_text || '9 erasure_shape_allowed: '
      || case when v_front is null then 'PASS' else 'FAIL not cleared' end || E'\n';
  exception when others then
    out_text := out_text || '9 erasure_shape_allowed: FAIL ' || sqlstate || E'\n';
  end;

  raise exception 'RESULTS %', out_text;
end $$;
