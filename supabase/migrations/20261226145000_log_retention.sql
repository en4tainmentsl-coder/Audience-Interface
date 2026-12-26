-- 20261226145000_log_retention.sql
--
-- Gives the platform's log tables a stated retention period and enforces it.
-- Until now these tables grew without limit and no period was written down.
-- PDPA Parts I and III commence on 2027-01-01. Todoist 6jGCH2GWq4g7Vxq5.
--
-- PERIODS, agreed by Praveen on 2026-12-26
-- ----------------------------------------
--   audit_log                    6 years. Holds the proof that an erasure was
--                                carried out. PROVISIONAL: chosen to match an
--                                assumed limitation period for contract claims,
--                                which Ragu has still to confirm.
--   sensitive_asset_access_log   3 years. Who opened a NIC image, and when.
--   pending_object_deletions     1 year after deleted_at. Outstanding rows are
--                                NEVER purged, see below.
--   talent_profile_sync_logs     no schedule. No code writes to it. The table
--                                stays; its five failed rows from June 2026 are
--                                removed here, once.
--
-- directus_activity (1 year) and directus_revisions (90 days) are not here.
-- Directus owns those tables and purges them itself through its RETENTION_*
-- environment variables on the VPS.
--
-- WHY OUTSTANDING DELETIONS ARE NEVER PURGED
-- ------------------------------------------
-- A row with deleted_at null is a file that SURVIVED an erasure. It can be the
-- only record that a NIC image still exists after we said it was gone, so an
-- age-based purge would hide the failure and leave the file live. A closed row
-- is kept for a year because retry-object-deletions does not write to
-- audit_log: it is the only lasting evidence of when a late deletion succeeded.
--
-- A DELETE HERE IS PERMANENT. Changing a period later is a new migration that
-- replaces the function; the schedule does not need to change.
--
-- NOT GRANTED TO service_role. pg_cron runs these as postgres and nothing else
-- has a reason to call them. The roles are named because revoking from public
-- does not remove Supabase's default by-name grants.
--
-- TIMES ARE UTC. 20:10, 20:15 and 20:20 are 01:40, 01:45 and 01:50 in Colombo.
-- Check with: select * from public.scheduled_job_health;

begin;

create or replace function public.purge_audit_log()
returns integer
language plpgsql
security definer
set search_path to 'public'
as $$
declare n integer;
begin
  delete from public.audit_log
   where created_at < now() - interval '6 years';
  get diagnostics n = row_count;
  return n;
end;
$$;

create or replace function public.purge_sensitive_asset_access_log()
returns integer
language plpgsql
security definer
set search_path to 'public'
as $$
declare n integer;
begin
  delete from public.sensitive_asset_access_log
   where accessed_at < now() - interval '3 years';
  get diagnostics n = row_count;
  return n;
end;
$$;

create or replace function public.purge_completed_object_deletions()
returns integer
language plpgsql
security definer
set search_path to 'public'
as $$
declare n integer;
begin
  -- deleted_at, never requested_at: an outstanding row must survive at any age.
  delete from public.pending_object_deletions
   where deleted_at is not null
     and deleted_at < now() - interval '1 year';
  get diagnostics n = row_count;
  return n;
end;
$$;

revoke all on function public.purge_audit_log()
  from public, anon, authenticated, service_role;
revoke all on function public.purge_sensitive_asset_access_log()
  from public, anon, authenticated, service_role;
revoke all on function public.purge_completed_object_deletions()
  from public, anon, authenticated, service_role;

select cron.schedule(
  'purge-audit-log',
  '10 20 * * *',
  $$select public.purge_audit_log();$$
);

select cron.schedule(
  'purge-sensitive-asset-access-log',
  '15 20 * * *',
  $$select public.purge_sensitive_asset_access_log();$$
);

select cron.schedule(
  'purge-completed-object-deletions',
  '20 20 * * *',
  $$select public.purge_completed_object_deletions();$$
);

-- One-off. The date bound means only the known June 2026 failures can match.
delete from public.talent_profile_sync_logs
 where status = 'failed'
   and created_at < timestamptz '2026-07-01 00:00:00+00';

comment on table public.audit_log is
  'Accountability record of privileged actions, including erasures. Survives an erasure by design. Retention 6 years (provisional, pending legal confirmation) via purge_audit_log(), nightly.';

comment on table public.sensitive_asset_access_log is
  'Who opened a sensitive asset such as a NIC image, and when. Retention 3 years via purge_sensitive_asset_access_log(), nightly.';

comment on table public.talent_profile_sync_logs is
  'Unused as of 2026-12-26: no application code or database function writes to it. Kept deliberately. It has no retention schedule, so add one before anything starts writing here again.';

comment on function public.purge_completed_object_deletions() is
  'Deletes pending_object_deletions rows one year after deleted_at. Outstanding rows (deleted_at null) are never touched: each one is a file that survived an erasure.';

commit;
