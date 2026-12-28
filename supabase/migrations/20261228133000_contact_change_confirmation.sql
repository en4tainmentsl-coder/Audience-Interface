-- Contact email and mobile changes are confirmed from the OLD email address.
-- Todoist 6j4gJ3F4v6fq53VX. Decided 2026-11-24 and 2026-12-28.
--
-- Before this, anyone holding a performer's session could repoint their contact
-- details and nobody was told. Now:
--
--   * once a profile has left 'draft', a performer cannot write email or mobile
--     on talent_contact at all. The trigger below refuses it, so the rule holds
--     for a direct PostgREST call as well as for the form
--   * the change waits in talent_contact_changes until the link sent to the old
--     email address is used
--
-- 'draft' is exempt on purpose: a mistyped first address would otherwise send
-- the link somewhere its owner cannot read. A performer cannot return to draft,
-- because enforce_talent_trust_fields only allows draft/rejected ->
-- pending_approval, so the exemption cannot be re-entered.
--
-- An SMS provider would let an email change be confirmed from the mobile
-- instead (6hJ8MpCMjHxH2C5X).

begin;

-- One open change per performer. Resolved changes are deleted, not kept: the
-- audit_log row records that a change happened, without the values.
-- The key references talent_contact, so anonymise_talent, which deletes the
-- talent_contact row, takes a waiting change with it.
create table public.talent_contact_changes (
  talent_id   uuid primary key references public.talent_contact (talent_id) on delete cascade,
  old_email   text not null,
  old_mobile  text,
  new_email   text not null,
  new_mobile  text not null,
  -- SHA-256 of the token in the link. The token itself is never stored.
  token_hash  text not null unique,
  sent_at     timestamptz not null default now(),
  expires_at  timestamptz not null default now() + interval '24 hours',
  constraint talent_contact_changes_token_hash_format check (token_hash ~ '^[0-9a-f]{64}$'),
  constraint talent_contact_changes_email_format      check (new_email ~ '^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]+$' and length(new_email) <= 254),
  constraint talent_contact_changes_mobile_length     check (length(new_mobile) between 8 and 30)
);

comment on table public.talent_contact_changes is
  'A contact email or mobile change waiting to be confirmed from the old email address. One per performer; deleted when confirmed, refused, cancelled or expired.';

alter table public.talent_contact_changes enable row level security;

revoke all on public.talent_contact_changes from public, anon, authenticated;
grant all on public.talent_contact_changes to service_role;
-- The performer may see and cancel their own. token_hash is left out.
grant select (talent_id, old_email, new_email, new_mobile, sent_at, expires_at)
  on public.talent_contact_changes to authenticated;
grant delete on public.talent_contact_changes to authenticated;

create policy talent_contact_changes_service_role_all
  on public.talent_contact_changes for all to service_role
  using (true) with check (true);

create policy talent_contact_changes_own_select
  on public.talent_contact_changes for select to authenticated
  using (exists (select 1 from public.profiles_talent t
                 where t.id = talent_contact_changes.talent_id and t.user_id = (select auth.uid())));

create policy talent_contact_changes_own_delete
  on public.talent_contact_changes for delete to authenticated
  using (exists (select 1 from public.profiles_talent t
                 where t.id = talent_contact_changes.talent_id and t.user_id = (select auth.uid())));

-- SECURITY INVOKER is essential: current_user has to be the caller. Inside
-- resolve_contact_change (SECURITY DEFINER) it is the owner, which is how a
-- confirmed change gets through.
create function public.guard_talent_contact_change()
returns trigger
language plpgsql
security invoker
set search_path = ''
as $$
begin
  if current_user <> 'authenticated' then
    return new;
  end if;

  if new.talent_id is distinct from old.talent_id then
    raise exception 'Contact details cannot be moved to another profile.'
      using errcode = '42501';
  end if;

  if (new.email is distinct from old.email or new.mobile is distinct from old.mobile)
     and not exists (select 1 from public.profiles_talent t
                      where t.id = old.talent_id and t.approval_status = 'draft') then
    raise exception 'A change to your email or mobile has to be confirmed from your current email address.'
      using errcode = '42501';
  end if;

  return new;
end;
$$;

revoke all on function public.guard_talent_contact_change() from public, anon, authenticated;

create trigger guard_talent_contact_change
  before update on public.talent_contact
  for each row execute function public.guard_talent_contact_change();

-- Opens a change, replacing any earlier one. Called only by the contact-change
-- Edge Function, which makes the token and sends the email.
-- outcome: ok | unchanged | too_soon | too_many
create function public.request_contact_change(
  p_user_id uuid, p_email text, p_mobile text, p_token_hash text)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_t public.profiles_talent;
  v_c public.talent_contact;
  v_email  text := btrim(coalesce(p_email, ''));
  v_mobile text := btrim(coalesce(p_mobile, ''));
begin
  select * into v_t from public.profiles_talent where user_id = p_user_id;
  if not found or v_t.deletion_requested_at is not null then
    raise exception 'Your contact details cannot be changed right now.' using errcode = '42501';
  end if;
  if v_t.approval_status = 'draft' then
    raise exception 'Your profile has not been submitted yet, so save the change directly.' using errcode = '42501';
  end if;

  select * into v_c from public.talent_contact where talent_id = v_t.id for update;
  if not found or coalesce(btrim(v_c.email), '') = '' then
    raise exception 'There is no current email address to confirm from. Please contact support@en4tainment.com.'
      using errcode = '42501';
  end if;

  if v_email = v_c.email and v_mobile = coalesce(v_c.mobile, '') then
    return jsonb_build_object('outcome', 'unchanged');
  end if;

  -- Each request emails the old address, so both limits protect that inbox.
  -- The daily one counts sent mail, so cancelling does not reset it.
  if exists (select 1 from public.talent_contact_changes ch
              where ch.talent_id = v_t.id and ch.sent_at > now() - interval '1 minute') then
    return jsonb_build_object('outcome', 'too_soon');
  end if;
  if (select count(*) from public.email_deliveries d
       where d.template = 'contact_change_confirm' and d.recipient = v_c.email
         and d.sent_at > now() - interval '24 hours') >= 5 then
    return jsonb_build_object('outcome', 'too_many');
  end if;

  insert into public.talent_contact_changes as ch
    (talent_id, old_email, old_mobile, new_email, new_mobile, token_hash)
  values (v_t.id, v_c.email, v_c.mobile, v_email, v_mobile, p_token_hash)
  on conflict (talent_id) do update
    set old_email = excluded.old_email, old_mobile = excluded.old_mobile,
        new_email = excluded.new_email, new_mobile = excluded.new_mobile,
        token_hash = excluded.token_hash,
        sent_at = now(), expires_at = now() + interval '24 hours';

  return jsonb_build_object(
    'outcome', 'ok', 'talent_id', v_t.id, 'stage_name', v_t.stage_name,
    'old_email', v_c.email, 'old_mobile', v_c.mobile,
    'new_email', v_email, 'new_mobile', v_mobile);
end;
$$;

-- Reads, confirms or refuses a change by its token. Possession of the token is
-- the proof, so there is no user id here: whoever opens the old inbox may not
-- be signed in.
-- outcome: ok | invalid. 'invalid' covers wrong, used, replaced and expired
-- links alike, and a change whose starting address has since moved.
create function public.resolve_contact_change(p_token_hash text, p_decision text)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_ch public.talent_contact_changes;
  v_c  public.talent_contact;
  v_t  public.profiles_talent;
  v_talent_id uuid;
begin
  if p_decision is null or p_decision not in ('view', 'confirm', 'refuse') then
    raise exception 'Unknown decision.' using errcode = '22023';
  end if;

  select talent_id into v_talent_id
    from public.talent_contact_changes where token_hash = p_token_hash;
  if not found then
    return jsonb_build_object('outcome', 'invalid');
  end if;

  -- talent_contact first, the same order request_contact_change locks in. Then
  -- re-read the change under that lock: it may have been replaced or used.
  select * into v_c from public.talent_contact where talent_id = v_talent_id for update;
  select * into v_ch from public.talent_contact_changes
   where token_hash = p_token_hash and expires_at > now() for update;
  if not found or v_c.email is distinct from v_ch.old_email then
    return jsonb_build_object('outcome', 'invalid');
  end if;

  select * into v_t from public.profiles_talent where id = v_ch.talent_id;

  if p_decision = 'confirm' then
    update public.talent_contact
       set email = v_ch.new_email, mobile = v_ch.new_mobile
     where talent_id = v_ch.talent_id;
    -- Records that it happened, not the old or new values.
    insert into public.audit_log (performed_by, table_name, record_id, action, changed_fields)
    values (v_t.user_id, 'talent_contact', v_ch.talent_id, 'update',
            array_remove(array[
              case when v_ch.new_email is distinct from v_ch.old_email then 'email' end,
              case when v_ch.new_mobile is distinct from v_ch.old_mobile then 'mobile' end], null));
  end if;

  if p_decision in ('confirm', 'refuse') then
    delete from public.talent_contact_changes where talent_id = v_ch.talent_id;
  end if;

  return jsonb_build_object(
    'outcome', 'ok', 'talent_id', v_ch.talent_id, 'stage_name', v_t.stage_name,
    'old_email', v_ch.old_email, 'old_mobile', v_ch.old_mobile,
    'new_email', v_ch.new_email, 'new_mobile', v_ch.new_mobile);
end;
$$;

create function public.purge_expired_contact_changes()
returns integer
language plpgsql
security definer
set search_path = ''
as $$
declare v_n integer;
begin
  delete from public.talent_contact_changes where expires_at < now();
  get diagnostics v_n = row_count;
  return v_n;
end;
$$;

-- Supabase's default privileges grant EXECUTE to these roles by name, so each
-- one is named here.
revoke all on function public.request_contact_change(uuid, text, text, text) from public, anon, authenticated;
revoke all on function public.resolve_contact_change(text, text)             from public, anon, authenticated;
revoke all on function public.purge_expired_contact_changes()                from public, anon, authenticated, service_role;
grant execute on function public.request_contact_change(uuid, text, text, text) to service_role;
grant execute on function public.resolve_contact_change(text, text)             to service_role;

select cron.schedule('purge-expired-contact-changes', '25 20 * * *',
  $$select public.purge_expired_contact_changes();$$);

commit;
