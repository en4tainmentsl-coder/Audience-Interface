-- Behavioural test: public.talent_profile_edits
-- Migration: 20261211234000_talent_profile_edits.sql
-- Decision:  D-033 point 4 (the rule), D-060 (which fields are review-tier)
--
-- Proves nine things, in one transaction that always rolls back. A successful
-- run reports ERROR: P0001: RESULTS followed by nine PASS lines.
--
-- Fixtures are resolved from live data: any approved talent, and any other
-- talent. Neither may be role = 'admin', or the admin-read policy would mask
-- the cross-tenant case.

do $$
declare
  own_talent   uuid;
  own_user     uuid;
  other_talent uuid;
  other_user   uuid;
  out_text     text := E'\n';
  v_status     text;
  v_submitted  timestamptz;
  v_count      int;
begin
  -- ── Fixtures ────────────────────────────────────────────────────────────
  select t.id, t.user_id into own_talent, own_user
    from public.profiles_talent t
    join public.profiles_users u on u.id = t.user_id
   where t.approval_status = 'approved' and u.role = 'talent'
   order by t.created_at
   limit 1;

  if own_talent is null then
    raise exception
      'RESULTS skipped: needs one approved talent whose user role is talent.';
  end if;

  select t.id, t.user_id into other_talent, other_user
    from public.profiles_talent t
    join public.profiles_users u on u.id = t.user_id
   where t.id <> own_talent and u.role = 'talent'
   order by t.created_at
   limit 1;

  if other_talent is null then
    raise exception
      'RESULTS skipped: needs a second talent whose user role is talent.';
  end if;

  -- Start from a clean slate for this talent. Rolled back regardless.
  delete from public.talent_profile_edits where talent_id = own_talent;

  execute format('set local request.jwt.claims = %L',
                 json_build_object('sub', own_user, 'role', 'authenticated')::text);
  set local role authenticated;

  -- 1. The owner may submit an edit.
  insert into public.talent_profile_edits (talent_id, proposed)
  values (own_talent, '{"bio":"new bio"}'::jsonb);
  out_text := out_text || '1 own_insert_succeeds: PASS' || E'\n';

  -- 2. A second edit is refused by the primary key. This IS the "frozen until
  --    reviewed" rule: one pending edit per talent, no queue, no stacking.
  begin
    insert into public.talent_profile_edits (talent_id, proposed)
    values (own_talent, '{"short_bio":"another"}'::jsonb);
    out_text := out_text || '2 second_insert_refused: FAIL (accepted)' || E'\n';
  exception when unique_violation then
    out_text := out_text || '2 second_insert_refused: PASS ' || sqlstate || E'\n';
  end;

  -- 3. A supplied status is overwritten. An edit is always born pending.
  delete from public.talent_profile_edits where talent_id = own_talent;
  insert into public.talent_profile_edits
    (talent_id, proposed, status, rejection_reason)
  values (own_talent, '{"bio":"x"}'::jsonb, 'rejected', 'other');
  select status into v_status
    from public.talent_profile_edits where talent_id = own_talent;
  out_text := out_text || '3 status_pinned_to_pending: '
    || case when v_status = 'pending' then 'PASS' else 'FAIL got ' || v_status end
    || E'\n';

  -- 4. A backdated submitted_at is overwritten. THE REPLAY GUARD: decisions are
  --    keyed on (talent_id, approver_id, submitted_at), so a caller-chosen
  --    timestamp would let a resubmitted edit inherit an existing signature.
  delete from public.talent_profile_edits where talent_id = own_talent;
  insert into public.talent_profile_edits (talent_id, proposed, submitted_at)
  values (own_talent, '{"bio":"y"}'::jsonb, '2020-01-01T00:00:00Z');
  select submitted_at into v_submitted
    from public.talent_profile_edits where talent_id = own_talent;
  out_text := out_text || '4 submitted_at_pinned: '
    || case when v_submitted > now() - interval '1 minute'
            then 'PASS' else 'FAIL got ' || v_submitted::text end
    || E'\n';

  -- 5. The owner cannot change a submitted edit. Two layers: no UPDATE grant
  --    (which is what raises here) and no UPDATE policy behind it.
  begin
    update public.talent_profile_edits
       set proposed = '{"bio":"sneaky"}'::jsonb
     where talent_id = own_talent;
    out_text := out_text || '5 own_update_refused: FAIL (no error raised)' || E'\n';
  exception when insufficient_privilege then
    out_text := out_text || '5 own_update_refused: PASS ' || sqlstate || E'\n';
  end;

  -- 6. An empty proposed object is accepted since 20261212041000: it marks an
  --    edit that holds only new photos. Cleared again so case 7 starts clean.
  delete from public.talent_profile_edits where talent_id = own_talent;
  begin
    insert into public.talent_profile_edits (talent_id, proposed)
    values (own_talent, '{}'::jsonb);
    out_text := out_text || '6 photo_only_edit_accepted: PASS' || E'\n';
  exception when check_violation then
    out_text := out_text || '6 photo_only_edit_accepted: FAIL ' || sqlstate || E'\n';
  end;
  delete from public.talent_profile_edits where talent_id = own_talent;

  -- 7. An edit cannot be submitted on another talent's behalf.
  begin
    insert into public.talent_profile_edits (talent_id, proposed)
    values (other_talent, '{"bio":"not mine"}'::jsonb);
    out_text := out_text || '7 cross_tenant_insert_refused: FAIL (accepted)' || E'\n';
  exception when insufficient_privilege then
    out_text := out_text || '7 cross_tenant_insert_refused: PASS ' || sqlstate || E'\n';
  end;

  -- A real pending edit exists from here, so case 8 is meaningful.
  insert into public.talent_profile_edits (talent_id, proposed)
  values (own_talent, '{"bio":"visible to owner only"}'::jsonb);

  -- 8. Another talent sees nothing of it.
  execute format('set local request.jwt.claims = %L',
                 json_build_object('sub', other_user, 'role', 'authenticated')::text);
  select count(*) into v_count from public.talent_profile_edits;
  out_text := out_text || '8 other_talent_sees_nothing: '
    || case when v_count = 0 then 'PASS' else 'FAIL saw ' || v_count end || E'\n';

  -- 9. The owner may withdraw. With no UPDATE path, this is their only escape
  --    from being frozen while two reviewers are busy.
  execute format('set local request.jwt.claims = %L',
                 json_build_object('sub', own_user, 'role', 'authenticated')::text);
  delete from public.talent_profile_edits where talent_id = own_talent;
  select count(*) into v_count from public.talent_profile_edits;
  out_text := out_text || '9 own_delete_succeeds: '
    || case when v_count = 0 then 'PASS' else 'FAIL ' || v_count || ' remain' end
    || E'\n';

  reset role;
  raise exception 'RESULTS %', out_text;
end $$;
