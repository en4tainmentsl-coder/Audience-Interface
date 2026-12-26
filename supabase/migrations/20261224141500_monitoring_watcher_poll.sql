-- ═══════════════════════════════════════════════════════════════════════════
-- Lets the VPS poller see whether Supabase's watcher is still running.
--
-- breach_poller has USAGE on monitoring and EXECUTE on the two existing poll
-- functions, but no table privileges anywhere — deliberately. So it reads this
-- through a function like everything else, rather than being granted SELECT on
-- job_heartbeat.
--
-- Returns a row even when the heartbeat does not exist yet, so the poller can
-- treat "never run" and "stopped running" identically. Both mean the same
-- thing to the operator.
-- ═══════════════════════════════════════════════════════════════════════════

create or replace function monitoring.watcher_poll()
returns jsonb
language sql
stable
security definer
set search_path = ''
as $fn$
  select coalesce(
    (select jsonb_build_object(
       'generated_at',  now(),
       'last_run_at',   j.last_ok_at,
       'age_hours',     round(extract(epoch from (now() - j.last_ok_at)) / 3600.0, 1),
       'max_age_hours', j.max_age_hours)
       from monitoring.job_heartbeat j
      where j.job = 'supabase-watcher'),
    jsonb_build_object(
       'generated_at',  now(),
       'last_run_at',   null,
       'age_hours',     null,
       'max_age_hours', 2));
$fn$;

revoke all on function monitoring.watcher_poll() from public;
revoke all on function monitoring.watcher_poll() from anon;
revoke all on function monitoring.watcher_poll() from authenticated;
grant execute on function monitoring.watcher_poll() to postgres;
grant execute on function monitoring.watcher_poll() to breach_poller;
