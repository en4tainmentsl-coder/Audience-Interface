-- behaviour/log_retention.sql
--
-- Pins the retention periods set by 20261226145000_log_retention.sql. The case
-- that matters most is 3: an outstanding object deletion must survive the purge
-- at any age, because it is a file that outlived an erasure.
--
-- Paste whole into the Supabase SQL editor. It ALWAYS ends in 'RESULTS ...'
-- raised as an exception, so everything rolls back, including the purges.

do $$
declare
  v_id   uuid := '00000000-0000-0000-0000-0000000000de';
  v_out  text := '';
  v_n    integer;
  v_old  integer;
  v_new  integer;
  v_fn   text;
  v_role text;
begin
  -- 1 -- audit_log: past 6 years goes, inside 6 years stays
  insert into public.audit_log (table_name, record_id, action, created_at) values
    ('behaviour_old', v_id, 'erase', now() - interval '6 years 1 day'),
    ('behaviour_new', v_id, 'erase', now() - interval '6 years' + interval '1 day');
  perform public.purge_audit_log();
  select count(*) filter (where table_name = 'behaviour_old'),
         count(*) filter (where table_name = 'behaviour_new')
    into v_old, v_new from public.audit_log where record_id = v_id;
  v_out := v_out || format(E'1  %s  audit_log 6 years: old=%s new=%s\n',
    case when v_old = 0 and v_new = 1 then 'PASS' else 'FAIL' end, v_old, v_new);

  -- 2 -- sensitive_asset_access_log: 3 years
  insert into public.sensitive_asset_access_log
    (accessed_by_user_id, asset_type, object_key, storage_bucket, accessed_at)
  select p.id, a.asset_type, k.key, 'behaviour', k.at
    from (select id from public.profiles_users limit 1) p,
         (select asset_type from public.sensitive_asset_access_log limit 1) a,
         (values ('behaviour/old', now() - interval '3 years 1 day'),
                 ('behaviour/new', now() - interval '3 years' + interval '1 day')) k(key, at);
  get diagnostics v_n = row_count;
  if v_n <> 2 then
    v_out := v_out || E'2  SKIP  needs one profiles_users row and one access log row\n';
  else
    perform public.purge_sensitive_asset_access_log();
    select count(*) filter (where 'behaviour/old' = object_key),
           count(*) filter (where 'behaviour/new' = object_key)
      into v_old, v_new from public.sensitive_asset_access_log;
    v_out := v_out || format(E'2  %s  access log 3 years: old=%s new=%s\n',
      case when v_old = 0 and v_new = 1 then 'PASS' else 'FAIL' end, v_old, v_new);
  end if;

  -- 3 and 4 -- outstanding rows survive at any age; closed rows go after a year
  insert into public.pending_object_deletions
    (store, object_key, subject_kind, subject_id, reason, requested_at, deleted_at) values
    ('cloudinary', 'behaviour/outstanding', 'talent', v_id, 'behaviour',
       now() - interval '10 years', null),
    ('cloudinary', 'behaviour/closed-old', 'talent', v_id, 'behaviour',
       now() - interval '2 years', now() - interval '1 year 1 day'),
    ('cloudinary', 'behaviour/closed-new', 'talent', v_id, 'behaviour',
       now() - interval '2 years', now() - interval '1 year' + interval '1 day');
  perform public.purge_completed_object_deletions();
  select count(*) into v_n from public.pending_object_deletions
   where 'behaviour/outstanding' = object_key;
  v_out := v_out || format(E'3  %s  a 10-year-old OUTSTANDING deletion is kept\n',
    case when v_n = 1 then 'PASS' else 'FAIL' end);
  select count(*) filter (where 'behaviour/closed-old' = object_key),
         count(*) filter (where 'behaviour/closed-new' = object_key)
    into v_old, v_new from public.pending_object_deletions;
  v_out := v_out || format(E'4  %s  closed deletions 1 year: old=%s new=%s\n',
    case when v_old = 0 and v_new = 1 then 'PASS' else 'FAIL' end, v_old, v_new);

  -- 5 -- no API role may run a purge
  v_n := 0;
  foreach v_fn in array array['public.purge_audit_log()',
                              'public.purge_sensitive_asset_access_log()',
                              'public.purge_completed_object_deletions()'] loop
    foreach v_role in array array['anon', 'authenticated', 'service_role'] loop
      if has_function_privilege(v_role, v_fn, 'execute') then v_n := v_n + 1; end if;
    end loop;
  end loop;
  v_out := v_out || format(E'5  %s  API roles able to run a purge: %s\n',
    case when v_n = 0 then 'PASS' else 'FAIL' end, v_n);

  -- 6 -- all three jobs are scheduled and active
  select count(*) into v_n from cron.job
   where active and jobname in ('purge-audit-log', 'purge-sensitive-asset-access-log',
                                'purge-completed-object-deletions');
  v_out := v_out || format(E'6  %s  active purge jobs: %s of 3\n',
    case when v_n = 3 then 'PASS' else 'FAIL' end, v_n);

  raise exception E'RESULTS\n%', v_out;
end $$;
