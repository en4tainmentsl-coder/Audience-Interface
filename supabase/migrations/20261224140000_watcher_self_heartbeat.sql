-- ═══════════════════════════════════════════════════════════════════════════
-- Close the loop: the watcher records that it ran.
--
-- Supabase watches the VPS backup jobs. Nothing watched Supabase. That gap is
-- narrower than it sounds — if the DATABASE dies the whole product dies and
-- you know within minutes — but the quiet failure is Supabase being perfectly
-- healthy while this function has silently stopped: a migration unschedules
-- the cron job, a Vault rotation breaks the secret lookup, the pg_net queue
-- jams. App fine, backups unwatched, nobody told.
--
-- So the function now writes its own heartbeat, and the VPS breach poller
-- reads it. Supabase watches the VPS; the VPS watches Supabase's watcher. The
-- regress terminates at two, which is the point — each side is in the other's
-- failure domain, so only a simultaneous outage is silent, and that is the
-- case you notice through the product anyway.
--
-- The self-row sits in job_heartbeat like any other, with a 2h limit. It can
-- never be stale during a scheduled run, because the run updates it. It CAN
-- be stale on a manual call after a gap, and that is a useful signal rather
-- than a bug: it tells you how long the watcher was out.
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

  -- The loop has finished, so this run has done its job. Record it LAST, and
  -- only after the work, so a run that throws partway does not leave a
  -- heartbeat claiming success.
  insert into monitoring.job_heartbeat
    (job, last_ok_at, max_age_hours, repeat_alert_hours, detail)
  values
    ('supabase-watcher', now(), 2, 6,
     'self-heartbeat; read by the VPS breach poller')
  on conflict (job) do update
    set last_ok_at = now(),
        detail     = excluded.detail,
        updated_at = now();

  return jsonb_build_object(
    'checked_at',          now(),
    'telegram_configured', v_ready,
    'alerted',             v_alerted,
    'recovered',           v_cleared,
    'jobs',                v_jobs);
end;
$fn$;
