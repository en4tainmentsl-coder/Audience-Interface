-- monitoring.erasure_poll() -- the out-of-band view of the erasure queue.
--
-- A row in pending_object_deletions means an object deletion FAILED or never
-- ran. Nothing retries it (6jCfPc825pxvWq95, findings 1 and 2), erasure_health
-- is a view nobody queries, and there is no digest to put it in -- so today a
-- half-failed PDPA s.16 erasure is completely silent. This makes it audible on
-- the one alerting path that already exists and is proven: the breach poller
-- on the VPS, hourly at :17, straight to Telegram.
--
-- A SIBLING of breach_poll() rather than an extension of it. That function is
-- live security alerting that works, its name means what it says, and erasure
-- health is not a breach. No reason to risk one to add the other.
--
-- SECURITY DEFINER for the same reason breach_poll is: the breach_poller role
-- deliberately has NO access to public -- erasure_health and
-- pending_object_deletions grant only to postgres, service_role and
-- nocobase_admin. Granting that role into public would erode exactly the
-- narrowness that makes an out-of-band poller worth having. It gets EXECUTE on
-- this function and nothing else.
--
-- Worth knowing when reading an alert from this: since Talent_Interface #164
-- (2026-12-22) the queue can no longer fill with phantom rows for objects that
-- were in fact deleted -- erase-talent's per-column clears used to fail 23514
-- for any verified talent. So a non-zero count here is now unambiguously a
-- real failure rather than possibly an artifact.

create or replace function monitoring.erasure_poll()
returns jsonb
language sql
stable security definer
set search_path to ''
as $function$
  select jsonb_build_object(
    'generated_at',       now(),
    'outstanding',        count(*) filter (where deleted_at is null),
    'stuck',              count(*) filter (where deleted_at is null and attempts >= 3),
    'completed',          count(*) filter (where deleted_at is not null),
    'oldest_outstanding', min(requested_at) filter (where deleted_at is null),
    'oldest_age_hours',   round(
                            extract(epoch from (
                              now() - min(requested_at) filter (where deleted_at is null)
                            )) / 3600.0, 1),
    'by_store', coalesce(
      (select jsonb_object_agg(s.store, s.n)
         from (select store, count(*) as n
                 from public.pending_object_deletions
                where deleted_at is null
                group by store) s),
      '{}'::jsonb)
  )
  from public.pending_object_deletions;
$function$;

-- Mirrors breach_poll's grants exactly: proacl ends {postgres=X, breach_poller=X}.
-- anon and authenticated are named explicitly -- revoking from public does not
-- remove Supabase's default by-name grants (the rate_config_at lesson).
revoke all on function monitoring.erasure_poll() from public;
revoke all on function monitoring.erasure_poll() from anon;
revoke all on function monitoring.erasure_poll() from authenticated;
grant execute on function monitoring.erasure_poll() to breach_poller;
