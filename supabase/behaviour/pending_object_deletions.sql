-- ═══════════════════════════════════════════════════════════════════════════
-- behaviour/pending_object_deletions.sql
--
-- Pins the queue's contract: what may be inserted, what the partial unique
-- index rejects, who can read it, and that monitoring.erasure_poll() actually
-- moves when the columns a retry writes are written.
--
-- WHY THE LAST PART MATTERS MOST
--   Before 2026-12-23 nothing in the system wrote deleted_at or attempts, so
--   erasure_poll()'s 'stuck' and 'completed' were permanently zero whatever the
--   real state was — an alarm wired to a number that could not change. Cases 5
--   and 6 are the regression guard: if a future change stops those columns
--   being written, these fail rather than the monitoring quietly going blind
--   again.
--
-- HOW TO RUN
--   Paste whole into the Supabase SQL editor. It ALWAYS ends in
--   'RESULTS ...' raised as an exception, so the transaction ALWAYS rolls back
--   and nothing it inserts survives. The exception is the report, not a fault.
--
-- WHAT RUNS AS WHAT
--   The body runs as the editor's role (postgres), which is right for the
--   constraint cases — an index and a CHECK apply to every role equally.
--   Cases 9 and 10 switch role deliberately, because they are about privilege
--   rather than about data.
-- ═══════════════════════════════════════════════════════════════════════════

do $$
declare
  v_subject    uuid    := '00000000-0000-0000-0000-0000000000de';
  v_key_a      text    := 'behaviour-test/pending-object-a';
  v_reason     text    := 'behaviour harness - never committed';
  v_out        text    := '';
  v_id_a       bigint;
  v_id_r2      bigint;
  v_poll       jsonb;
  v_base_out   integer;
  v_base_stuck integer;
  v_base_done  integer;
  v_state      text;
begin
  v_poll       := monitoring.erasure_poll();
  v_base_out   := (v_poll->>'outstanding')::int;
  v_base_stuck := (v_poll->>'stuck')::int;
  v_base_done  := (v_poll->>'completed')::int;
  v_out := v_out || format(E'baseline  outstanding=%s stuck=%s completed=%s\n\n',
                           v_base_out, v_base_stuck, v_base_done);

  -- 1 ── a new outstanding row is counted
  insert into public.pending_object_deletions
    (store, object_key, resource_type, subject_kind, subject_id, reason)
  values ('cloudinary', v_key_a, 'image', 'talent', v_subject, v_reason)
  returning id into v_id_a;

  v_poll := monitoring.erasure_poll();
  if (v_poll->>'outstanding')::int = v_base_out + 1 then
    v_out := v_out || E'1  PASS  outstanding counts a new queue row\n';
  else
    v_out := v_out || format(E'1  FAIL  outstanding=%s, expected %s\n',
                             v_poll->>'outstanding', v_base_out + 1);
  end if;

  -- 2 ── the same object cannot be queued twice while outstanding
  begin
    insert into public.pending_object_deletions
      (store, object_key, subject_kind, subject_id, reason)
    values ('cloudinary', v_key_a, 'talent', v_subject, v_reason);
    v_out := v_out || E'2  FAIL  duplicate outstanding row was ACCEPTED\n';
  exception when unique_violation then
    get stacked diagnostics v_state = returned_sqlstate;
    v_out := v_out || format(E'2  PASS  duplicate outstanding row rejected %s\n', v_state);
  end;

  -- 3 ── the index is on the PAIR, so the same key in the other store is fine
  begin
    insert into public.pending_object_deletions
      (store, object_key, bucket, subject_kind, subject_id, reason)
    values ('r2', v_key_a, 'en4tainment-sensitive', 'talent', v_subject, v_reason)
    returning id into v_id_r2;
    v_out := v_out || E'3  PASS  same key under a different store accepted\n';
  exception when others then
    get stacked diagnostics v_state = returned_sqlstate;
    v_out := v_out || format(E'3  FAIL  rejected %s - index is too broad\n', v_state);
  end;

  -- 4 ── once a row is closed the key may be queued again.
  -- The index is partial for exactly this reason: an erased public_id can be
  -- reissued to a later upload, and history must not block a real deletion.
  update public.pending_object_deletions set deleted_at = now() where id = v_id_a;

  begin
    insert into public.pending_object_deletions
      (store, object_key, subject_kind, subject_id, reason)
    values ('cloudinary', v_key_a, 'talent', v_subject, v_reason);
    v_out := v_out || E'4  PASS  key re-queued after the earlier row was closed\n';
  exception when others then
    get stacked diagnostics v_state = returned_sqlstate;
    v_out := v_out || format(E'4  FAIL  re-queue rejected %s - index is not partial\n', v_state);
  end;

  -- 5 ── completed moves once deleted_at is written  [was permanently 0]
  v_poll := monitoring.erasure_poll();
  if (v_poll->>'completed')::int = v_base_done + 1 then
    v_out := v_out || E'5  PASS  completed moves when deleted_at is written\n';
  else
    v_out := v_out || format(E'5  FAIL  completed=%s, expected %s\n',
                             v_poll->>'completed', v_base_done + 1);
  end if;

  -- 6 ── stuck moves once attempts reaches 3  [was permanently 0]
  update public.pending_object_deletions
     set attempts = 3, last_error = 'simulated failure'
   where id = v_id_r2;

  v_poll := monitoring.erasure_poll();
  if (v_poll->>'stuck')::int = v_base_stuck + 1 then
    v_out := v_out || E'6  PASS  stuck moves when attempts reaches 3\n';
  else
    v_out := v_out || format(E'6  FAIL  stuck=%s, expected %s\n',
                             v_poll->>'stuck', v_base_stuck + 1);
  end if;

  -- 7 ── last_error survives the write and is readable
  if exists (select 1 from public.pending_object_deletions
              where id = v_id_r2 and last_error = 'simulated failure') then
    v_out := v_out || E'7  PASS  last_error is recorded\n';
  else
    v_out := v_out || E'7  FAIL  last_error was not recorded\n';
  end if;

  -- 8 ── by_store reports outstanding rows per store
  v_poll := monitoring.erasure_poll();
  if coalesce((v_poll->'by_store'->>'r2')::int, 0) >= 1
     and coalesce((v_poll->'by_store'->>'cloudinary')::int, 0) >= 1 then
    v_out := v_out || E'8  PASS  by_store reports both stores\n';
  else
    v_out := v_out || format(E'8  FAIL  by_store=%s\n', v_poll->'by_store');
  end if;

  -- 9 ── only the two known stores are accepted
  begin
    insert into public.pending_object_deletions
      (store, object_key, subject_kind, subject_id, reason)
    values ('s3', 'behaviour-test/elsewhere', 'talent', v_subject, v_reason);
    v_out := v_out || E'9  FAIL  an unknown store was ACCEPTED\n';
  exception when check_violation then
    get stacked diagnostics v_state = returned_sqlstate;
    v_out := v_out || format(E'9  PASS  unknown store rejected %s\n', v_state);
  end;

  -- 10 ── the queue is not readable by app users.
  -- It holds object keys for NIC images; a signed-in talent must not be able
  -- to enumerate them, their own included.
  begin
    set local role authenticated;
    perform 1 from public.pending_object_deletions limit 1;
    reset role;
    v_out := v_out || E'10 FAIL  authenticated could READ the queue\n';
  exception when insufficient_privilege then
    reset role;
    get stacked diagnostics v_state = returned_sqlstate;
    v_out := v_out || format(E'10 PASS  authenticated cannot read the queue %s\n', v_state);
  end;

  -- 11 ── the poller's own role can still reach the poll.
  -- erasure_poll is SECURITY DEFINER and granted only to postgres and
  -- breach_poller. If a future migration recreates it and drops that grant,
  -- the VPS poller goes silent without anything failing loudly.
  --
  -- Checked by privilege lookup rather than SET ROLE. breach_poller is granted
  -- to postgres with INHERIT FALSE and SET FALSE (verified 2026-12-23), so not
  -- even postgres can assume it, and a SET ROLE test fails 42501 before it ever
  -- reaches the function. That restriction is worth keeping: it means nothing
  -- in an ordinary session can quietly act as the poller.
  if has_function_privilege('breach_poller', 'monitoring.erasure_poll()', 'EXECUTE')
     and has_schema_privilege('breach_poller', 'monitoring', 'USAGE') then
    v_out := v_out || E'11 PASS  breach_poller can reach monitoring.erasure_poll()\n';
  else
    v_out := v_out || E'11 FAIL  breach_poller lost EXECUTE or schema USAGE - the poller is blind\n';
  end if;

  -- 12 ── and no app role can reach it
  if has_function_privilege('authenticated', 'monitoring.erasure_poll()', 'EXECUTE')
     or has_function_privilege('anon', 'monitoring.erasure_poll()', 'EXECUTE') then
    v_out := v_out || E'12 FAIL  an app role can run monitoring.erasure_poll()\n';
  else
    v_out := v_out || E'12 PASS  anon and authenticated cannot run the poll\n';
  end if;

  raise exception E'RESULTS\n\n%', v_out;
end $$;
