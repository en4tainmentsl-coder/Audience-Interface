-- ═══════════════════════════════════════════════════════════════════════════
-- The dead man's switch itself: alert when a job STOPS checking in.
--
-- Runs hourly from pg_cron and talks to Telegram directly through pg_net.
-- No Edge Function, no VPS involvement — the whole point is that this keeps
-- working when the VPS does not.
--
-- SAFE BEFORE THE SECRETS EXIST
--   If the Vault secrets are absent it reports what it WOULD have sent and
--   changes nothing. It does not stamp last_alert_at, so the first real alert
--   is not silently suppressed by a dry run.
--
-- A JOB THAT HAS NEVER CHECKED IN IS STALE
--   last_ok_at falls back to updated_at, so the clock starts when a job is
--   registered. A heartbeat that is never wired up is exactly the failure this
--   exists to catch, and it should not be invisible because the column is NULL.
-- ═══════════════════════════════════════════════════════════════════════════

create or replace function monitoring.check_job_freshness()
returns jsonb
language plpgsql
volatile
security definer
set search_path = ''
as $fn$
declare
  v_token   text;
  v_chat    text;
  v_row     record;
  v_msg     text;
  v_action  text;
  v_alerted int := 0;
  v_cleared int := 0;
  v_jobs    jsonb := '[]'::jsonb;
  v_ready   boolean;
begin
  select s.decrypted_secret into v_token
    from vault.decrypted_secrets s where s.name = 'telegram_bot_token';
  select s.decrypted_secret into v_chat
    from vault.decrypted_secrets s where s.name = 'telegram_chat_id';
  v_ready := v_token is not null and v_chat is not null;

  for v_row in
    select j.job,
           j.max_age_hours,
           j.repeat_alert_hours,
           j.last_alert_at,
           (j.last_ok_at is null) as never_seen,
           round(extract(epoch from
             (now() - coalesce(j.last_ok_at, j.updated_at))) / 3600.0, 1) as age_hours,
           (now() - coalesce(j.last_ok_at, j.updated_at))
             > (j.max_age_hours::text || ' hours')::interval as stale
      from monitoring.job_heartbeat j
     order by j.job
  loop
    v_action := 'ok';

    if v_row.stale
       and (v_row.last_alert_at is null
            or now() - v_row.last_alert_at
               > (v_row.repeat_alert_hours::text || ' hours')::interval) then

      v_msg := case when v_row.never_seen
        then 'EN4 DEAD MAN SWITCH: job "' || v_row.job
             || '" has NEVER checked in (' || v_row.age_hours
             || 'h since it was registered)'
        else 'EN4 DEAD MAN SWITCH: job "' || v_row.job
             || '" last succeeded ' || v_row.age_hours
             || 'h ago (limit ' || v_row.max_age_hours || 'h)'
      end;

      if v_ready then
        perform net.http_post(
          url     := 'https://api.telegram.org/bot' || v_token || '/sendMessage',
          body    := jsonb_build_object('chat_id', v_chat, 'text', v_msg),
          headers := '{"Content-Type": "application/json"}'::jsonb);
        update monitoring.job_heartbeat set last_alert_at = now() where job = v_row.job;
        v_alerted := v_alerted + 1;
        v_action  := 'alerted';
      else
        v_action := 'would_alert_no_credentials';
      end if;

    elsif not v_row.stale and v_row.last_alert_at is not null then

      v_msg := 'EN4 RECOVERED: job "' || v_row.job
               || '" is checking in again (last success ' || v_row.age_hours || 'h ago)';

      if v_ready then
        perform net.http_post(
          url     := 'https://api.telegram.org/bot' || v_token || '/sendMessage',
          body    := jsonb_build_object('chat_id', v_chat, 'text', v_msg),
          headers := '{"Content-Type": "application/json"}'::jsonb);
      end if;
      update monitoring.job_heartbeat set last_alert_at = null where job = v_row.job;
      v_cleared := v_cleared + 1;
      v_action  := 'recovered';
    end if;

    v_jobs := v_jobs || jsonb_build_object(
      'job', v_row.job, 'age_hours', v_row.age_hours,
      'stale', v_row.stale, 'action', v_action);
  end loop;

  return jsonb_build_object(
    'checked_at',          now(),
    'telegram_configured', v_ready,
    'alerted',             v_alerted,
    'recovered',           v_cleared,
    'jobs',                v_jobs);
end;
$fn$;

-- Supabase's default privileges grant EXECUTE to anon and authenticated BY
-- NAME, so revoking from PUBLIC alone does not remove them. Name them.
revoke all on function monitoring.check_job_freshness() from public;
revoke all on function monitoring.check_job_freshness() from anon;
revoke all on function monitoring.check_job_freshness() from authenticated;
grant execute on function monitoring.check_job_freshness() to postgres;

-- Hourly at :07. The VPS breach poller runs at :17; staggered so the two do
-- not contend, and so a Telegram burst is attributable to one of them.
do $cron$
begin
  perform cron.unschedule('check-job-freshness');
exception when others then null;
end
$cron$;

select cron.schedule('check-job-freshness', '7 * * * *',
  $job$select monitoring.check_job_freshness();$job$);
  