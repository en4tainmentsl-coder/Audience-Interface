-- Behavioural harness: PDPA s.16 erasure via anonymise_talent()
-- (migration 20261219154500_fix_erasure_check_constraints).
--
-- A PASS run ends with  P0001  RESULTS ...  and every line reading PASS.
-- The final raise rolls back everything this script did.
--
-- Run it BEFORE applying that migration: case 1 FAILS and the rest report
-- NOT APPLIED. Before the migration, cases 4-8 fail with 23514 on
-- talent_identity_complete_when_submitted_check, because anonymise_talent
-- nulls the four NIC columns without changing kyc_status, so any row past
-- 'pending' violated its own constraint. That was live for the whole of
-- 2026 and was never caught, because the only row the path had ever been
-- run against was in 'pending'.
--
-- Case 3 is the negative control and matters as much as the rest: the fix
-- widened a CHECK, and a widened CHECK that lets anything through is worse
-- than the bug.
--
-- Case 11 exercises the kyc_legal_hold branch, which nothing else does.
--
-- Cases 12 and 13 cover 20261222013000: talent_rates is deleted, and the
-- audit record says so. Before that migration both FAIL — the rows survive
-- and the record names only four tables.
--
-- Fixtures are resolved by lookup, never hardcoded.

do $$
declare
  v_results   text := '';
  v_t1        uuid;    -- non-pending talent, all four NIC columns set
  v_t1_status text;
  v_t2        uuid;    -- a second one, for the legal-hold case; optional
  v_pending   uuid;    -- talent in kyc_status 'pending'
  v_escape    boolean;
  v_sibling   integer;
  v_queued    integer;
  v_n         integer;
  v_rates_before integer;
  v_state     record;
  r           record;
begin
  perform set_config('en4.admin_override', '', true);
  set local request.jwt.claims = '{}';

  ---------------------------------------------------------------- fixtures
  select ti.talent_id, ti.kyc_status::text into v_t1, v_t1_status
    from public.talent_identity ti
   where ti.kyc_status <> 'pending'
     and ti.kyc_deletion_requested_at is null
     and ti.nic_hash is not null
     and ti.nic_last_four is not null
     and ti.nic_front_public_id is not null
     and ti.nic_back_public_id is not null
     and coalesce(ti.kyc_legal_hold, false) = false
   order by ti.talent_id limit 1;

  select ti.talent_id into v_t2
    from public.talent_identity ti
   where ti.kyc_status <> 'pending'
     and ti.kyc_deletion_requested_at is null
     and ti.nic_hash is not null
     and ti.talent_id <> v_t1
   order by ti.talent_id limit 1;

  select ti.talent_id into v_pending
    from public.talent_identity ti
   where ti.kyc_status = 'pending'
   order by ti.talent_id limit 1;

  if v_t1 is null or v_pending is null then
    raise exception 'RESULTS %', E'\nABORT  fixtures missing: need one talent past '
      || '''pending'' with all four NIC columns set and no legal hold, and one in ''pending''';
  end if;

  -- 1 ── The CHECK carries the erasure escape. Keyed on
  --      kyc_deletion_requested_at because anonymise_talent sets it in the
  --      same UPDATE, so the row proves its own erasure. Verified separately
  --      that anonymise_talent is the only function in any non-system schema
  --      that writes that column, so nothing else can reach this branch.
  select pg_get_constraintdef(oid) ilike '%kyc_deletion_requested_at%'
    into v_escape
    from pg_constraint
   where conrelid = 'public.talent_identity'::regclass
     and conname = 'talent_identity_complete_when_submitted_check';
  v_escape := coalesce(v_escape, false);
  v_results := v_results || E'\n' || case when v_escape then 'PASS' else 'FAIL' end
    || '   1  complete_when_submitted_check carries the kyc_deletion_requested_at escape';

  -- 2 ── The redundant sibling is gone rather than widened in parallel.
  --      Every state it rejected was already rejected by the four-column
  --      test, so it forbade nothing; keeping both would mean two CHECKs to
  --      hold in step, and parallel lists diverging is a known failure mode
  --      on this project.
  select count(*) into v_sibling
    from pg_constraint
   where conrelid = 'public.talent_identity'::regclass
     and conname = 'talent_identity_verified_requires_hash';
  v_results := v_results || E'\n' || case when v_sibling = 0 then 'PASS' else 'FAIL' end
    || '   2  talent_identity_verified_requires_hash dropped (found: ' || v_sibling || ')';

  if not v_escape then
    raise exception 'RESULTS %', v_results || E'\n'
      || 'NOT APPLIED  cases 3-11 skipped: the escape clause is not in the CHECK yet';
  end if;

  -- 3 ── NEGATIVE CONTROL. Clearing the NIC with no erasure marker must
  --      still be refused. If this passes, the widened CHECK is a hole.
  begin
    update public.talent_identity
       set nic_hash = null, nic_last_four = null
     where talent_id = v_t1;
    v_results := v_results || E'\n' || 'FAIL' ||
      '   3  negative control: null with no erasure marker was ACCEPTED';
  exception when check_violation then
    v_results := v_results || E'\n' || 'PASS' ||
      '   3  negative control: null with no erasure marker refused (' || sqlstate || ')';
  when others then
    v_results := v_results || E'\n' || 'FAIL' ||
      '   3  negative control refused by the WRONG thing: ' || sqlstate || ' ' || sqlerrm;
  end;

  -- Every talent has rate rows: talent_rates_seed fires on profiles_talent
  -- insert. Captured before the erasure so case 12 cannot pass vacuously.
  select count(*) into v_rates_before
    from public.talent_rates tr where tr.talent_id = v_t1;

  -- 4 ── Erasure completes for a talent past 'pending'. This is the defect.
  begin
    select * into r from public.anonymise_talent(v_t1, null, 'behaviour harness');
    v_queued := r.objects_queued;
    v_results := v_results || E'\n' || 'PASS' ||
      '   4  erasure completes for a talent in ''' || v_t1_status ||
      ''' (objects queued: ' || v_queued || ', kyc_retained: ' || r.kyc_retained || ')';
  exception when others then
    v_queued := -1;
    v_results := v_results || E'\n' || 'FAIL' ||
      '   4  erasure for a talent in ''' || v_t1_status || ''' raised ' || sqlstate
      || ' | ' || sqlerrm;
  end;

  if v_queued >= 0 then
    select ti.kyc_status::text as status,
           (ti.nic_hash is null and ti.nic_last_four is null) as hash_cleared,
           (ti.nic_front_public_id is null and ti.nic_back_public_id is null) as images_cleared,
           (ti.kyc_deletion_requested_at is not null) as marker_set
      into v_state
      from public.talent_identity ti
     where ti.talent_id = v_t1;

    -- 5 ── The NIC data is actually gone from the row, not merely marked.
    v_results := v_results || E'\n'
      || case when v_state.hash_cleared and v_state.images_cleared then 'PASS' else 'FAIL' end
      || '   5  NIC hash, last four and both image ids cleared';

    -- 6 ── The marker the CHECK depends on is set by the same call.
    v_results := v_results || E'\n' || case when v_state.marker_set then 'PASS' else 'FAIL' end
      || '   6  kyc_deletion_requested_at set by the erasure itself';

    -- 7 ── ACCEPTED CONSEQUENCE, pinned so a later change is deliberate.
    --      kyc_status is NOT changed, so an erased row still reads
    --      'verified' or 'rejected'. The discriminator is the marker, not
    --      the status. Anything that later gates on "is this talent
    --      verified" must check the marker too, or it will read an erased
    --      talent as a verified one. This was the trade-off taken against
    --      adding an 'erased' member to the kyc_status enum.
    v_results := v_results || E'\n'
      || case when v_state.status = v_t1_status then 'PASS' else 'FAIL' end
      || '   7  kyc_status deliberately unchanged by erasure (still ''' || v_state.status || ''')';

    -- 8 ── The profile itself is anonymised and delisted, not just the NIC.
    select count(*) into v_n
      from public.profiles_talent t
     where t.id = v_t1 and t.stage_name = 'Deleted user' and t.is_public = false;
    v_results := v_results || E'\n' || case when v_n = 1 then 'PASS' else 'FAIL' end
      || '   8  profile renamed to ''Deleted user'' and delisted';

    -- 9 ── Objects are queued for the stores that hold them. Queuing is not
    --      deletion: whether anything drains pending_object_deletions is a
    --      separate question, and an erasure that leaves the files in R2 and
    --      Cloudinary behind a row claiming they are gone is not complete
    --      under s.16.
    select count(*) into v_n
      from public.pending_object_deletions p
     where p.subject_id = v_t1;
    v_results := v_results || E'\n' || case when v_n > 0 then 'PASS' else 'FAIL' end
      || '   9  objects queued into pending_object_deletions (rows: ' || v_n || ')';
  else
    v_results := v_results || E'\n' || 'SKIP   5-9  dependent on case 4';
  end if;

  -- 10 ── Erasure still works for a talent in 'pending'. This is the case
  --       that always worked and is the regression guard on the escape
  --       branch of the CHECK.
  begin
    select * into r from public.anonymise_talent(v_pending, null, 'behaviour harness');
    v_results := v_results || E'\n' || 'PASS' ||
      '  10  erasure completes for a talent in ''pending'' (objects queued: '
      || r.objects_queued || ')';
  exception when others then
    v_results := v_results || E'\n' || 'FAIL' ||
      '  10  erasure for a talent in ''pending'' raised ' || sqlstate || ' | ' || sqlerrm;
  end;

  -- 11 ── kyc_legal_hold RETAINS the identity data. Nothing else exercises
  --       this branch, and it is the one that matters when an erasure
  --       request collides with a retention obligation: the profile is
  --       anonymised but the NIC evidence stays.
  if v_t2 is null then
    v_results := v_results || E'\n' ||
      'SKIP  11  legal-hold branch: needs a second talent past ''pending'' with a NIC hash';
  else
    update public.talent_identity set kyc_legal_hold = true where talent_id = v_t2;
    begin
      select * into r from public.anonymise_talent(v_t2, null, 'behaviour harness, legal hold');
      select count(*) into v_n
        from public.talent_identity ti
       where ti.talent_id = v_t2
         and ti.nic_hash is not null
         and ti.nic_front_public_id is not null;
      v_results := v_results || E'\n'
        || case when r.kyc_retained and v_n = 1 then 'PASS' else 'FAIL' end
        || '  11  legal hold retains NIC hash and images (kyc_retained: '
        || r.kyc_retained || ', row intact: ' || v_n || ')';
    exception when others then
      v_results := v_results || E'\n' || 'FAIL' ||
        '  11  erasure under legal hold raised ' || sqlstate || ' | ' || sqlerrm;
    end;
  end if;

  -- 12 ── The rate card is deleted. Decided 2026-12-22: talent_rates is
  --       current-state like the other four deleted tables, nothing in the
  --       schema has a foreign key to it, and historical money lives on
  --       quotes and bookings. Before 20261222013000 it survived an erasure
  --       and was named in neither list.
  select count(*) into v_n
    from public.talent_rates tr where tr.talent_id = v_t1;
  v_results := v_results || E'\n'
    || case when v_rates_before > 0 and v_n = 0 then 'PASS'
            when v_rates_before = 0            then 'SKIP'
            else 'FAIL' end
    || '  12  talent_rates deleted (before: ' || v_rates_before
    || ', after: ' || v_n || ')';

  -- 13 ── The erasure RECORD says so. A s.16 entry that under-reports what
  --       was erased is the half that matters.
  select count(*) into v_n
    from public.audit_log a
   where a.record_id = v_t1
     and a.action = 'erase'
     and jsonb_exists(a.new_values -> 'rows_deleted_from', 'talent_rates');
  v_results := v_results || E'\n'
    || case when v_n >= 1 then 'PASS' else 'FAIL' end
    || '  13  audit record names talent_rates in rows_deleted_from';
  raise exception 'RESULTS %', v_results;
end $$;
