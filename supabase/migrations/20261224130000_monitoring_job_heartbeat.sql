-- ═══════════════════════════════════════════════════════════════════════════
-- Dead man's switch for scheduled jobs
--
-- Every alarm in this system fires on FAILURE. A job that stops running
-- altogether — cron wiped, script deleted, VPS dead — produces no failure, so
-- nothing fires, and silence reads as health. This inverts that: jobs check in
-- after each success, and Postgres complains when a check-in does not arrive.
--
-- WHY THE CHECK LIVES HERE AND NOT ON THE VPS
--   The VPS already has an hourly poller that could do this, but it dies with
--   the box, which is the scenario worth covering. Supabase is the one piece
--   of infrastructure that keeps running when the VPS does not, so it holds
--   the watcher and the outbound alert path.
--
-- ALERT SUPPRESSION
--   Hourly checks against a job that has been dead for a week would be a
--   hundred and sixty identical messages. An alert repeats at most every
--   repeat_alert_hours, and a recovery message is sent once when a job starts
--   checking in again — the same shape as the breach poller, deliberately, so
--   there is one pattern to learn rather than two.
-- ═══════════════════════════════════════════════════════════════════════════

create table if not exists monitoring.job_heartbeat (
  job                 text        primary key,
  last_ok_at          timestamptz,
  max_age_hours       numeric     not null default 26,
  repeat_alert_hours  numeric     not null default 6,
  detail              text,
  last_alert_at       timestamptz,
  updated_at          timestamptz not null default now(),
  constraint job_heartbeat_max_age_positive check (max_age_hours > 0),
  constraint job_heartbeat_repeat_positive  check (repeat_alert_hours > 0)
);

comment on table monitoring.job_heartbeat is
  'One row per scheduled job. Writers upsert last_ok_at on success; '
  'monitoring.check_job_freshness() alerts when a row goes stale.';

-- 26h for a nightly job at 18:30 UTC: a two-hour grace before it is called
-- late. 180h for the weekly verify, which runs Sundays 19:30 UTC.
insert into monitoring.job_heartbeat (job, max_age_hours) values
  ('nightly-backup', 26),
  ('weekly-verify', 180)
on conflict (job) do nothing;
