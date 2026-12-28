-- behaviour/talent_contact_changes.sql
--
-- Pins 20261228133000_contact_change_confirmation.sql. Cases 2 and 3 matter
-- most: a submitted performer must not be able to change their own contact
-- details directly, and a confirmed change must be able to.
--
-- Paste whole into the Supabase SQL editor. It ALWAYS ends in 'RESULTS ...'
-- raised as an exception, so everything rolls back. No email is sent.

do $$
declare
  v_tid uuid; v_uid uuid; v_email text; v_mobile text;
  v_h1 text := repeat('a', 64);
  v_h2 text := repeat('b', 64);
  v_out text := ''; v_r jsonb; v_n integer; v_s text;
begin
  select t.id, t.user_id, c.email, c.mobile into v_tid, v_uid, v_email, v_mobile
    from public.profiles_talent t join public.talent_contact c on c.talent_id = t.id
   where t.approval_status <> 'draft' and t.deletion_requested_at is null
     and btrim(coalesce(c.email, '')) <> '' limit 1;
  if v_tid is null then
    raise exception 'RESULTS none: needs one submitted profile with contact details';
  end if;
  delete from public.talent_contact_changes where talent_id = v_tid;
  delete from public.email_deliveries
   where template = 'contact_change_confirm' and recipient = v_email;

  perform set_config('request.jwt.claims',
    json_build_object('sub', v_uid, 'role', 'authenticated')::text, true);

  -- 1 -- saving the same values is still allowed (the form may re-send them)
  begin
    set local role authenticated;
    update public.talent_contact set email = v_email, mobile = v_mobile where talent_id = v_tid;
    get diagnostics v_n = row_count;
    reset role;
    v_out := v_out || format(E'1  %s  unchanged save allowed: rows=%s\n', case when v_n = 1 then 'PASS' else 'FAIL' end, v_n);
  exception when others then
    reset role; v_out := v_out || format(E'1  FAIL  unchanged save: %s %s\n', sqlstate, sqlerrm);
  end;

  -- 2 -- a direct change by a submitted performer is refused, both fields
  foreach v_s in array array['email', 'mobile'] loop
    begin
      set local role authenticated;
      if v_s = 'email' then
        update public.talent_contact set email = 'thief@example.com' where talent_id = v_tid;
      else
        update public.talent_contact set mobile = '0700000000' where talent_id = v_tid;
      end if;
      reset role;
      v_out := v_out || format(E'2  FAIL  direct %s change went through\n', v_s);
    exception when others then
      reset role;
      v_out := v_out || format(E'2  %s  direct %s change: %s\n', case when sqlstate = '42501' then 'PASS' else 'FAIL' end, v_s, sqlstate);
    end;
  end loop;

  -- 3 -- request, then confirm
  v_r := public.request_contact_change(v_uid, ' new@example.com ', '0711111111', v_h1);
  select email into v_s from public.talent_contact where talent_id = v_tid;
  v_out := v_out || format(E'3a %s  request opens and old email stays: %s\n',
    case when v_r->>'outcome' = 'ok' and v_s = v_email then 'PASS' else 'FAIL' end, v_r->>'outcome');
  v_r := public.resolve_contact_change(v_h1, 'view');
  select count(*) into v_n from public.talent_contact_changes where talent_id = v_tid;
  v_out := v_out || format(E'3b %s  opening the link changes nothing\n',
    case when v_r->>'outcome' = 'ok' and v_n = 1 then 'PASS' else 'FAIL' end);
  v_r := public.resolve_contact_change(v_h1, 'confirm');
  select email || '/' || mobile into v_s from public.talent_contact where talent_id = v_tid;
  v_out := v_out || format(E'3c %s  confirm applies both, trimmed\n',
    case when v_s = 'new@example.com/0711111111' then 'PASS' else 'FAIL' end);
  v_r := public.resolve_contact_change(v_h1, 'confirm');
  v_out := v_out || format(E'3d %s  link works once: %s\n',
    case when v_r->>'outcome' = 'invalid' then 'PASS' else 'FAIL' end, v_r->>'outcome');
  select count(*) into v_n from public.audit_log
   where table_name = 'talent_contact' and record_id = v_tid and created_at = now()
     and changed_fields = array['email', 'mobile'] and old_values is null and new_values is null;
  v_out := v_out || format(E'3e %s  audit row, no values in it: %s\n', case when v_n = 1 then 'PASS' else 'FAIL' end, v_n);
  update public.talent_contact set email = v_email, mobile = v_mobile where talent_id = v_tid;

  -- 4 -- refuse
  perform public.request_contact_change(v_uid, 'new@example.com', v_mobile, v_h1);
  perform public.resolve_contact_change(v_h1, 'refuse');
  select count(*) into v_n from public.talent_contact_changes where talent_id = v_tid;
  select email into v_s from public.talent_contact where talent_id = v_tid;
  v_out := v_out || format(E'4  %s  refuse keeps the old details and clears the change\n',
    case when v_n = 0 and v_s = v_email then 'PASS' else 'FAIL' end);

  -- 5 -- one-minute gap, and a replaced link stops working
  perform public.request_contact_change(v_uid, 'one@example.com', v_mobile, v_h1);
  v_r := public.request_contact_change(v_uid, 'two@example.com', v_mobile, v_h2);
  v_out := v_out || format(E'5a %s  second request inside a minute: %s\n',
    case when v_r->>'outcome' = 'too_soon' then 'PASS' else 'FAIL' end, v_r->>'outcome');
  update public.talent_contact_changes set sent_at = now() - interval '2 minutes' where talent_id = v_tid;
  perform public.request_contact_change(v_uid, 'two@example.com', v_mobile, v_h2);
  v_r := public.resolve_contact_change(v_h1, 'confirm');
  v_out := v_out || format(E'5b %s  replaced link is dead: %s\n',
    case when v_r->>'outcome' = 'invalid' then 'PASS' else 'FAIL' end, v_r->>'outcome');

  -- 6 -- expired link, and the nightly clear-up
  update public.talent_contact_changes set expires_at = now() - interval '1 second' where talent_id = v_tid;
  v_r := public.resolve_contact_change(v_h2, 'confirm');
  perform public.purge_expired_contact_changes();
  select count(*) into v_n from public.talent_contact_changes where talent_id = v_tid;
  v_out := v_out || format(E'6  %s  expired link: %s, rows left %s\n',
    case when v_r->>'outcome' = 'invalid' and v_n = 0 then 'PASS' else 'FAIL' end, v_r->>'outcome', v_n);

  -- 7 -- an admin correction in between voids the link
  perform public.request_contact_change(v_uid, 'new@example.com', v_mobile, v_h1);
  update public.talent_contact set email = 'admin-set@example.com' where talent_id = v_tid;
  v_r := public.resolve_contact_change(v_h1, 'confirm');
  v_out := v_out || format(E'7  %s  link after an admin change: %s\n',
    case when v_r->>'outcome' = 'invalid' then 'PASS' else 'FAIL' end, v_r->>'outcome');
  update public.talent_contact set email = v_email where talent_id = v_tid;

  -- 8 -- the performer sees and cancels their own, but never the token hash
  begin
    set local role authenticated;
    select count(talent_id) into v_n from public.talent_contact_changes;
    begin
      perform token_hash from public.talent_contact_changes;
      v_s := 'readable';
    exception when insufficient_privilege then v_s := 'hidden';
    end;
    delete from public.talent_contact_changes where talent_id = v_tid;
    reset role;
    v_out := v_out || format(E'8a %s  own rows=%s, token hash %s\n', case when v_n = 1 and v_s = 'hidden' then 'PASS' else 'FAIL' end, v_n, v_s);
  exception when others then
    reset role; v_out := v_out || format(E'8a FAIL  %s %s\n', sqlstate, sqlerrm);
  end;
  select count(*) into v_n from public.talent_contact_changes where talent_id = v_tid;
  v_out := v_out || format(E'8b %s  cancel removed it\n', case when v_n = 0 then 'PASS' else 'FAIL' end);

  -- 9 -- another signed-in user sees nothing and removes nothing
  perform public.request_contact_change(v_uid, 'new@example.com', v_mobile, v_h1);
  perform set_config('request.jwt.claims',
    json_build_object('sub', gen_random_uuid(), 'role', 'authenticated')::text, true);
  begin
    set local role authenticated;
    select count(talent_id) into v_n from public.talent_contact_changes;
    delete from public.talent_contact_changes where talent_id = v_tid;
    reset role;
  exception when others then reset role; v_n := -1;
  end;
  v_s := (select count(*)::text from public.talent_contact_changes where talent_id = v_tid);
  v_out := v_out || format(E'9  %s  stranger sees %s, row survives %s\n', case when v_n = 0 and v_s = '1' then 'PASS' else 'FAIL' end, v_n, v_s);

  -- 10 -- five emails a day, and cancelling does not reset the count
  delete from public.talent_contact_changes where talent_id = v_tid;
  insert into public.email_deliveries (resend_id, template, recipient, sent_at, last_event_at)
  select 'behaviour-' || g, 'contact_change_confirm', v_email, now(), now() from generate_series(1, 5) g;
  v_r := public.request_contact_change(v_uid, 'new@example.com', v_mobile, v_h1);
  v_out := v_out || format(E'10 %s  sixth in a day: %s\n', case when v_r->>'outcome' = 'too_many' then 'PASS' else 'FAIL' end, v_r->>'outcome');

  -- 11 -- browser roles cannot call the functions
  select count(*) into v_n
    from unnest(array['anon', 'authenticated']) r,
         unnest(array['public.request_contact_change(uuid,text,text,text)',
                      'public.resolve_contact_change(text,text)',
                      'public.purge_expired_contact_changes()']) f
   where has_function_privilege(r, f, 'execute');
  v_out := v_out || format(E'11 %s  functions callable from a browser: %s\n', case when v_n = 0 then 'PASS' else 'FAIL' end, v_n);

  -- 12 -- erasing the contact row takes a waiting change with it
  delete from public.email_deliveries where resend_id like 'behaviour-%';
  perform public.request_contact_change(v_uid, 'new@example.com', v_mobile, v_h1);
  delete from public.talent_contact where talent_id = v_tid;
  select count(*) into v_n from public.talent_contact_changes where talent_id = v_tid;
  v_out := v_out || format(E'12 %s  erasure clears a waiting change\n', case when v_n = 0 then 'PASS' else 'FAIL' end);

  raise exception E'RESULTS\n%', v_out;
end $$;
