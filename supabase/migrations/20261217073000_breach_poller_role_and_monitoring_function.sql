-- Out-of-band breach detection: least-privilege poller role + aggregate-only function.
-- Task 6j8mrqC2cPvjvm7X.
--
-- The poller runs on the RackNerd VPS, deliberately outside Supabase, so an attacker
-- holding the service-role key cannot switch the alerting off.
--
-- Why a SECURITY DEFINER function rather than a SELECT grant:
--   public.sensitive_asset_access_log has RLS enabled with one policy
--   (saal_admin_select, `authenticated` where get_my_role() = 'admin'). A plain
--   read-only role returns ZERO rows, so the poller would report "all quiet"
--   forever -- a silent detection failure, the worst kind.
--
-- The function returns AGGREGATES ONLY: no object_key, no subject_talent_id,
-- no ip_address. A VPS compromise discloses counts, not where the KYC images are.

create schema if not exists monitoring;
revoke all on schema monitoring from public;

-- NO PASSWORD IS SET HERE, deliberately: it must never enter git.
do $$
begin
  if not exists (select 1 from pg_roles where rolname = 'breach_poller') then
    create role breach_poller login;
  end if;
end
$$;

do $$
begin
  execute format('grant connect on database %I to breach_poller', current_database());
end
$$;

grant usage on schema monitoring to breach_poller;

create or replace function monitoring.breach_poll()
returns jsonb
language sql
security definer
set search_path = ''
stable
as $$
  select jsonb_build_object(
    'generated_at', now(),
    'window_start', now() - interval '1 hour',
    'total_rows',   (select count(*) from public.sensitive_asset_access_log),
    'actors', coalesce(
      (
        select jsonb_agg(jsonb_build_object(
                 'actor_id',          t.accessed_by_user_id,
                 'accesses',          t.n,
                 'distinct_subjects', t.s))
        from (
          select accessed_by_user_id,
                 count(*)                          as n,
                 count(distinct subject_talent_id) as s
          from public.sensitive_asset_access_log
          where accessed_at > now() - interval '1 hour'
          group by accessed_by_user_id
        ) t
      ),
      '[]'::jsonb
    )
  );
$$;

-- anon and authenticated MUST be named explicitly. Supabase's default privileges
-- grant EXECUTE to them BY NAME, and `revoke ... from public` does not remove it.
revoke all on function monitoring.breach_poll() from public;
revoke all on function monitoring.breach_poll() from anon;
revoke all on function monitoring.breach_poll() from authenticated;
grant execute on function monitoring.breach_poll() to breach_poller;

comment on function monitoring.breach_poll() is
  'Aggregate-only view of sensitive_asset_access_log for the out-of-band breach poller on the VPS. Counts per actor for the last hour plus a total row count for tamper detection. Returns no object keys or subject ids. Task 6j8mrqC2cPvjvm7X.';
