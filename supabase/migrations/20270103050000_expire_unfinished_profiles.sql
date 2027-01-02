-- Profiles that were rejected or never submitted are erased after 14 days.
-- Decided by Praveen 2027-01-02.
--
-- PDPA s.9: data is kept only as long as it is needed. Erasure existed only on
-- request, and someone who was rejected, or gave up halfway, never asks. Their NIC
-- photos would have stayed for good.
--
-- The expire-profiles Edge Function does the work once a day, because files and
-- sign-ins cannot be removed from SQL. Every decision about WHO is made here.
--
-- Days are calendar days in Colombo, and the last day is the performer's: told
-- "until 16 January", they still have all of the 16th. Any change they make starts
-- the 14 days again.

create table public.talent_expiry (
  talent_id        uuid primary key references public.profiles_talent(id) on delete cascade,
  -- The activity the warnings below were sent for. A later change makes them void.
  last_activity    timestamptz,
  first_warning_at timestamptz,
  final_warning_at timestamptz,
  exempt_reason    text
);
comment on table public.talent_expiry is
  'Warnings sent before an unfinished profile is erased. exempt_reason protects a profile from expiry altogether.';

-- All that is kept of someone rejected for a serious reason: enough to recognise
-- the same NIC, and nothing that says who it was. Still personal data, so it ends.
create table public.rejected_identities (
  nic_hash    text primary key,
  rejected_on date not null,
  reason      public.talent_rejection_reason not null
    check (reason in ('identity_mismatch', 'duplicate_account', 'unsuitable_content')),
  expires_on  date not null
);
comment on table public.rejected_identities is
  'NICs rejected for a serious reason, kept 12 months after the profile is erased so reviewers can be told. A warning only: it never blocks anyone.';

alter table public.talent_expiry       enable row level security;
alter table public.talent_expiry       force  row level security;
alter table public.rejected_identities enable row level security;
alter table public.rejected_identities force  row level security;
revoke all on public.talent_expiry, public.rejected_identities from public, anon, authenticated;
grant select, insert, update, delete on public.talent_expiry, public.rejected_identities to service_role;
create policy talent_expiry_service_role on public.talent_expiry
  for all to service_role using (true) with check (true);
create policy rejected_identities_service_role on public.rejected_identities
  for all to service_role using (true) with check (true);

-- Test profiles that several behaviour tests and every live check depend on.
insert into public.talent_expiry (talent_id, exempt_reason)
select t.id, 'Test profile'
  from public.profiles_talent t
 where t.id in ('353c8bd9-9bef-4319-ac10-bbcd5b6b75de',   -- Trap
                'db450e81-745d-4891-9dea-bf243ebc535c',   -- Canned
                'e8e82d54-2985-4a86-8af6-5b62c7f9f041');  -- Unicorn Pink

-- ── Who is due, and for what ────────────────────────────────────────────────
-- p_today is there so the behaviour test can move the calendar.
create or replace function public.talent_expiry_plan(
  p_today date default (now() at time zone 'Asia/Colombo')::date)
returns table (talent_id uuid, user_id uuid, stage_name text, account_email text,
               was_rejected boolean, keeps_record boolean,
               last_activity timestamptz, deadline date, action text)
language sql
stable
security definer
set search_path = ''
as $$
  with activity as (
    select t.id, t.user_id, t.stage_name,
           t.approval_status = 'rejected' as was_rejected,
           t.approval_status = 'rejected'
             and t.rejection_reason in ('identity_mismatch', 'duplicate_account', 'unsuitable_content')
             and ti.nic_hash is not null as keeps_record,
           greatest(
             t.created_at, t.updated_at, t.reviewed_at, ti.updated_at,
             (select max(m.created_at) from public.talent_media m where m.talent_id = t.id),
             (select max(greatest(r.created_at, r.rate_updated_at))
                from public.talent_rates r where r.talent_id = t.id)
           ) as last_activity
      from public.profiles_talent t
      left join public.talent_identity ti on ti.talent_id = t.id
     where t.approval_status in ('draft', 'rejected')
       and t.full_name <> ''                  -- already erased
       and t.deletion_requested_at is null    -- has its own process and deadline
       and not coalesce(ti.kyc_legal_hold, false)
       and not exists (select 1 from public.bookings b where b.talent_id = t.id)
  ), dated as (
    select a.*,
           p_today - (a.last_activity at time zone 'Asia/Colombo')::date as days_idle,
           (a.last_activity at time zone 'Asia/Colombo')::date + 14 as natural_deadline,
           case when e.last_activity = a.last_activity then e.first_warning_at end as first_warning_at,
           case when e.last_activity = a.last_activity
                then (e.final_warning_at at time zone 'Asia/Colombo')::date end as final_warned_on
      from activity a
      left join public.talent_expiry e on e.talent_id = a.id
     where e.exempt_reason is null
  ), due as (
    select d.*,
           -- Never less than two days after the final warning, however late it went.
           greatest(d.natural_deadline, coalesce(d.final_warned_on, p_today) + 2) as safe_deadline
      from dated d
  )
  select d.id, d.user_id, d.stage_name, u.email::text,
         d.was_rejected, d.keeps_record, d.last_activity,
         case when d.days_idle < 12 then d.natural_deadline else d.safe_deadline end,
         case when d.final_warned_on is not null and p_today > d.safe_deadline then 'erase'
              when d.final_warned_on is null and d.days_idle >= 12 then 'final_warning'
              when d.final_warned_on is null and d.first_warning_at is null
                   and d.days_idle >= 7 then 'first_warning'
         end
    from due d
    join auth.users u on u.id = d.user_id
   where d.days_idle >= 7;
$$;

create or replace function public.record_talent_expiry_warning(
  p_talent_id uuid, p_last_activity timestamptz, p_final boolean)
returns void
language sql
security definer
set search_path = ''
as $$
  insert into public.talent_expiry as e
    (talent_id, last_activity, first_warning_at, final_warning_at)
  values (p_talent_id, p_last_activity,
          case when not p_final then now() end, case when p_final then now() end)
  on conflict (talent_id) do update
    set first_warning_at = coalesce(excluded.first_warning_at,
          case when e.last_activity = excluded.last_activity then e.first_warning_at end),
        final_warning_at = excluded.final_warning_at,
        last_activity    = excluded.last_activity;
$$;

-- ── The erasure ─────────────────────────────────────────────────────────────
-- Decides again under a lock, so a performer who came back a second ago is safe.
-- Returns no row when the profile is no longer due.
create or replace function public.expire_talent(
  p_talent_id uuid,
  p_today date default (now() at time zone 'Asia/Colombo')::date)
returns table (erased_user_id uuid, record_kept boolean)
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_plan   record;
  v_hash   text;
  v_reason public.talent_rejection_reason;
  v_on     date;
begin
  perform 1 from public.profiles_talent t where t.id = p_talent_id for update;

  select * into v_plan from public.talent_expiry_plan(p_today) p
   where p.talent_id = p_talent_id and p.action = 'erase';
  if not found then
    return;
  end if;

  if v_plan.keeps_record then
    select ti.nic_hash, t.rejection_reason,
           (coalesce(t.reviewed_at, t.updated_at) at time zone 'Asia/Colombo')::date
      into v_hash, v_reason, v_on
      from public.profiles_talent t
      join public.talent_identity ti on ti.talent_id = t.id
     where t.id = p_talent_id;

    insert into public.rejected_identities (nic_hash, rejected_on, reason, expires_on)
    values (v_hash, v_on, v_reason, (p_today + interval '12 months')::date)
    on conflict (nic_hash) do update
      set rejected_on = excluded.rejected_on,
          reason      = excluded.reason,
          expires_on  = excluded.expires_on;
  end if;

  perform public.anonymise_talent(
    p_talent_id, null,
    case when v_plan.was_rejected then 'Expired: 14 days after rejection (PDPA s.9)'
         else 'Expired: never submitted, 14 days without activity (PDPA s.9)' end);

  delete from public.talent_expiry e where e.talent_id = p_talent_id;

  return query select v_plan.user_id, v_plan.keeps_record;
end;
$$;

-- Accounts already erased whose sign-in is still open. Asked every day, so one
-- that could not be closed is tried again.
create or replace function public.erased_accounts_still_open()
returns table (user_id uuid)
language sql
stable
security definer
set search_path = ''
as $$
  select p.id
    from public.profiles_users p
    join auth.users u on u.id = p.id
   where p.email = 'erased-' || p.id || '@erased.invalid'
     and u.deleted_at is null;
$$;

create or replace function public.purge_rejected_identities()
returns integer
language plpgsql
security definer
set search_path = ''
as $$
declare n integer;
begin
  delete from public.rejected_identities
   where expires_on < (now() at time zone 'Asia/Colombo')::date;
  get diagnostics n = row_count;
  return n;
end;
$$;

-- ── What the reviewers are told ─────────────────────────────────────────────
create or replace function public.reviewer_prior_rejection(p_talent_id uuid)
returns table (rejected_on date, reason public.talent_rejection_reason)
language plpgsql
stable
security definer
set search_path = ''
as $$
begin
  if not public.is_named_reviewer() then
    raise exception 'Only a named reviewer can see this.' using errcode = '42501';
  end if;

  return query
    select r.rejected_on, r.reason
      from public.talent_identity ti
      join public.rejected_identities r on r.nic_hash = ti.nic_hash
     where ti.talent_id = p_talent_id
       and r.expires_on >= (now() at time zone 'Asia/Colombo')::date;
end;
$$;

-- ── The daily run ───────────────────────────────────────────────────────────
-- The key is made here and read only inside the database, so nobody ever has to
-- copy it anywhere. Deleting it from Vault stops the job.
do $$
begin
  if not exists (select 1 from vault.secrets s where s.name = 'profile_expiry_key') then
    perform vault.create_secret(
      encode(extensions.gen_random_bytes(32), 'hex'), 'profile_expiry_key',
      'Proves to the expire-profiles Edge Function that the database is calling.');
  end if;
end $$;

create or replace function public.check_profile_expiry_key(p_key text)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (
    select 1 from vault.decrypted_secrets s
     where s.name = 'profile_expiry_key'
       and length(p_key) = 64
       and s.decrypted_secret = p_key);
$$;

-- plpgsql on purpose. Postgres checks the body of a `language sql` function when it
-- is created, and pg_net is not in the migrations, so CI's fresh database has no
-- net schema. check_job_freshness is written the same way.
create or replace function public.run_profile_expiry()
returns bigint
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_key text;
begin
  select s.decrypted_secret into v_key
    from vault.decrypted_secrets s where s.name = 'profile_expiry_key';

  return net.http_post(
    url     := 'https://sqovyodycuyajmumcjnn.supabase.co/functions/v1/expire-profiles',
    body    := '{}'::jsonb,
    headers := jsonb_build_object('Content-Type', 'application/json', 'x-expiry-key', v_key),
    timeout_milliseconds := 120000);
end;
$$;

-- Called only after a clean run. The first call registers the job, and from then
-- on check_job_freshness raises the Telegram alarm if it goes quiet for 26 hours.
create or replace function public.record_profile_expiry_run(p_detail text)
returns void
language sql
security definer
set search_path = ''
as $$
  insert into monitoring.job_heartbeat
    (job, last_ok_at, max_age_hours, repeat_alert_hours, detail)
  values ('expire-profiles', now(), 26, 6, p_detail)
  on conflict (job) do update
    set last_ok_at = now(), detail = excluded.detail, updated_at = now();
$$;

revoke all on function
  public.talent_expiry_plan(date),
  public.record_talent_expiry_warning(uuid, timestamptz, boolean),
  public.expire_talent(uuid, date),
  public.erased_accounts_still_open(),
  public.purge_rejected_identities(),
  public.reviewer_prior_rejection(uuid),
  public.check_profile_expiry_key(text),
  public.run_profile_expiry(),
  public.record_profile_expiry_run(text)
from public, anon, authenticated;

grant execute on function
  public.talent_expiry_plan(date),
  public.record_talent_expiry_warning(uuid, timestamptz, boolean),
  public.expire_talent(uuid, date),
  public.erased_accounts_still_open(),
  public.check_profile_expiry_key(text),
  public.record_profile_expiry_run(text)
to service_role;
grant execute on function public.reviewer_prior_rejection(uuid) to authenticated, service_role;
revoke execute on function public.run_profile_expiry(), public.purge_rejected_identities() from service_role;

-- 04:15 UTC is 09:45 in Colombo: warning emails arrive in the morning.
select cron.schedule('expire-profiles', '15 4 * * *', 'select public.run_profile_expiry();');
select cron.schedule('purge-rejected-identities', '35 20 * * *', 'select public.purge_rejected_identities();');
