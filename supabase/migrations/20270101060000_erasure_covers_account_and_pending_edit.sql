-- Erasure reaches the account, the pending edit and the email records.
--
-- Found 2026-12-31 by reading the live function and the one account already
-- erased. After an erasure these survived:
--   * profiles_users: sign-in email, phone, date of birth
--   * auth.users and auth.identities: email, Google identity, and a working
--     sign-in (closed by erase-talent, which this tells when it may)
--   * talent_profile_edits: the proposed new details, and its photos in Cloudinary
--   * email_deliveries: the address on every message sent
--   * notifications, and reviewers' free-text notes about the person
--
-- It also broke D-035 sub-decision 1. Signing in again with the same Google
-- account landed on the erased profile instead of starting a new one.
--
-- RETAINED, and now named in the audit record: messages (two-party, policy s.8),
-- user_consents (proof of what was agreed) and sensitive_asset_access_log (who
-- opened a NIC image; three years). auth.users is still never hard-deleted.
--
-- Also closes a hole this change would otherwise have widened. A talent session
-- may insert its own pending edit, and could name ANOTHER performer's photo in
-- it. Withdrawing, rejecting or erasing that edit then destroys the other
-- performer's photo. process-upload (service_role) is the only legitimate writer
-- of those keys; the app inserts text fields only.

-- ── 1. Photos cannot be named in an edit from a browser session ────────────
create or replace function public.pin_talent_profile_edit_on_insert()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if auth.uid() is not null
     and new.proposed ?| array['profile_photo_url', 'profile_photo_public_id',
                               'cover_photo_url', 'cover_photo_public_id'] then
    raise exception 'Profile and cover photos are set by uploading them.'
      using errcode = '42501';
  end if;

  new.id               := pg_catalog.gen_random_uuid();
  new.submitted_at     := now();
  new.status           := 'pending';
  new.rejection_reason := null;
  new.rejection_note   := null;
  return new;
end;
$$;

-- ── 2. Edit decisions take the same bypass as talent_approvals ─────────────
-- Used only by the erasure below, to blank the note.
create or replace function public.talent_edit_decisions_no_update()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if coalesce(current_setting('en4.admin_override', true), '') = 'on' then
    return new;
  end if;
  raise exception
    'talent_edit_decisions is append-only; a recorded decision cannot be changed.'
    using errcode = '42501',
          hint = 'Withdraw the edit and resubmit it to start a fresh round.';
end;
$$;

-- ── 3. The erasure ─────────────────────────────────────────────────────────
-- Dropped because the result gains a column. Everything not described above is
-- the definition from 20261222013000, unchanged.
drop function if exists public.anonymise_talent(uuid, uuid, text);

CREATE FUNCTION public.anonymise_talent(p_talent_id uuid, p_performed_by uuid DEFAULT NULL::uuid, p_reason text DEFAULT 'PDPA s.16 erasure request'::text)
 RETURNS TABLE(talent_id uuid, user_id uuid, objects_queued integer, kyc_retained boolean, account_erasable boolean)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  v_user_id uuid;
  v_hold    boolean := false;
  v_queued  integer := 0;
  v_n       integer;
  v_emails   text[];
  v_account  boolean := false;
  v_override text := coalesce(current_setting('en4.admin_override', true), '');
begin
  select t.user_id into v_user_id
    from public.profiles_talent t where t.id = p_talent_id;

  if v_user_id is null then
    raise exception 'No talent profile with id %.', p_talent_id using errcode = '42501';
  end if;

  select coalesce(ti.kyc_legal_hold, false) into v_hold
    from public.talent_identity ti where ti.talent_id = p_talent_id;
  v_hold := coalesce(v_hold, false);

  insert into public.pending_object_deletions
    (store, object_key, resource_type, subject_kind, subject_id, reason)
  select 'cloudinary', k, 'image', 'talent', p_talent_id, p_reason
    from public.profiles_talent t,
         unnest(array[t.profile_photo_public_id, t.cover_photo_public_id]) as k
   where t.id = p_talent_id and k is not null and k <> '';
  get diagnostics v_n = row_count;
  v_queued := v_queued + v_n;

  insert into public.pending_object_deletions
    (store, object_key, resource_type, subject_kind, subject_id, reason)
  select 'cloudinary', m.cloudinary_public_id, coalesce(m.resource_type, 'image'),
         'talent', p_talent_id, p_reason
    from public.talent_media m
   where m.talent_id = p_talent_id
     and m.cloudinary_public_id is not null and m.cloudinary_public_id <> '';
  get diagnostics v_n = row_count;
  v_queued := v_queued + v_n;

  -- Photos on an edit still awaiting review. erase-talent destroys these first
  -- and removes the keys that are confirmed gone, so what is left here failed.
  insert into public.pending_object_deletions
    (store, object_key, resource_type, subject_kind, subject_id, reason)
  select distinct 'cloudinary', k, 'image', 'talent', p_talent_id, p_reason
    from public.talent_profile_edits e,
         unnest(array[e.proposed ->> 'profile_photo_public_id',
                      e.proposed ->> 'cover_photo_public_id']) as k
   where e.talent_id = p_talent_id and k is not null and k <> ''
  on conflict do nothing;
  get diagnostics v_n = row_count;
  v_queued := v_queued + v_n;

  if not v_hold then
    insert into public.pending_object_deletions
      (store, object_key, bucket, subject_kind, subject_id, reason)
    select 'r2', k, ti.nic_storage_bucket, 'talent', p_talent_id, p_reason
      from public.talent_identity ti,
           unnest(array[ti.nic_front_public_id, ti.nic_back_public_id]) as k
     where ti.talent_id = p_talent_id and k is not null and k <> '';
    get diagnostics v_n = row_count;
    v_queued := v_queued + v_n;
  end if;

  -- base_latitude and base_longitude are deliberately NOT set here. They are
  -- derived from base_town_id by set_talent_base_coordinates, which is a
  -- BEFORE UPDATE OF trigger on those very columns, so any null written here
  -- is replaced by the town's coordinates before the row lands. base_town_id
  -- is retained by design; the coordinates follow it. Do not re-add them --
  -- it reads as erasure and does nothing.
  update public.profiles_talent
     set stage_name                 = 'Deleted user',
         full_name                  = '',
         bio                        = null,
         short_bio                  = null,
         profile_photo_url          = null,
         profile_photo_public_id    = null,
         cover_photo_url            = null,
         cover_photo_public_id      = null,
         url_trailer_video          = null,
         url_live_performance_video = null,
         date_of_birth              = null,
         -- Not null: chk_rejection_reason_needs_note needs text for some reasons.
         rejection_note             = case when rejection_note is null then null else '[erased]' end,
         primary_location           = null,
         optional_location_1        = null,
         optional_location_2        = null,
         optional_location_3        = null,
         optional_location_4        = null,
         en4tainment_profile_id     = null,
         is_public                  = false,
         is_featured                = false,
         updated_at                 = now()
   where id = p_talent_id;

  -- Every address this person used here, read before the rows holding them go.
  -- An address another account or performer still uses is left alone.
  select array_agg(distinct lower(a.email)) into v_emails
    from (
      select u.email from auth.users u            where u.id = v_user_id
      union all
      select u.email from public.profiles_users u where u.id = v_user_id
      union all
      select c.email from public.talent_contact c where c.talent_id = p_talent_id
      union all
      select unnest(array[x.old_email, x.new_email])
        from public.talent_contact_changes x      where x.talent_id = p_talent_id
    ) a
   where coalesce(a.email, '') <> ''
     and not exists (select 1 from public.profiles_users o
                      where o.id <> v_user_id and lower(o.email) = lower(a.email))
     and not exists (select 1 from public.talent_contact o
                      where o.talent_id <> p_talent_id and lower(o.email) = lower(a.email));

  -- The outcome of each message is kept, without the address. bounce_reason
  -- goes too: mail servers quote the address in it.
  update public.email_deliveries d
     set recipient = null, bounce_reason = null
   where lower(d.recipient) = any (v_emails);

  -- Aliased deliberately. RETURNS TABLE declares talent_id and user_id as
  -- plpgsql variables, so a bare `where talent_id = ...` is ambiguous between
  -- the output variable and the column. Do not 'tidy' these aliases away.
  delete from public.talent_contact        tc where tc.talent_id = p_talent_id;
  delete from public.talent_media          tm where tm.talent_id = p_talent_id;
  delete from public.talent_unavailability tu where tu.talent_id = p_talent_id;
  delete from public.talent_favourites     tf where tf.talent_id = p_talent_id
                                              or tf.user_id = v_user_id;
  -- Rate card: current prices, not a transaction record. Nothing has a foreign
  -- key to talent_rates, and historical money lives on quotes and bookings,
  -- which snapshot their own amounts. Decided 2026-12-22.
  delete from public.talent_rates          tr where tr.talent_id = p_talent_id;
  delete from public.talent_profile_edits  te where te.talent_id = p_talent_id;
  delete from public.notifications         nt where nt.user_id = v_user_id;

  -- Who decided what, and when, is the record of the review and stays. The free
  -- text written about the person does not.
  perform set_config('en4.admin_override', 'on', true);
  update public.talent_approvals      ta set note = null
   where ta.talent_id = p_talent_id and ta.note is not null;
  update public.talent_edit_decisions td set note = null
   where td.talent_id = p_talent_id and td.note is not null;
  perform set_config('en4.admin_override', v_override, true);

  -- The account, but only where it exists for this talent profile alone. The
  -- caller closes the sign-in through the auth admin API when this is true.
  select u.role = 'talent'
         and not exists (select 1 from public.reviewers        o where o.user_id = u.id)
         and not exists (select 1 from public.profiles_admin   o where o.user_id = u.id)
         and not exists (select 1 from public.profiles_clients o where o.user_id = u.id)
         and not exists (select 1 from public.profiles_venues  o where o.user_id = u.id)
    into v_account
    from public.profiles_users u where u.id = v_user_id;
  v_account := coalesce(v_account, false);

  if v_account then
    -- email is NOT NULL and UNIQUE. Freeing the real address is what lets the
    -- person sign up again (D-035, sub-decision 1).
    update public.profiles_users u
       set email         = 'erased-' || u.id || '@erased.invalid',
           phone         = null,
           date_of_birth = null
     where u.id = v_user_id;
  end if;

  if not v_hold then
    update public.talent_identity ti
       set nic_front_public_id        = null,
           nic_back_public_id         = null,
           nic_hash                   = null,
           nic_last_four              = null,
           kyc_deletion_requested_at  = now(),
           updated_at                 = now()
     where ti.talent_id = p_talent_id;
  end if;

  insert into public.audit_log
    (performed_by, table_name, record_id, action, changed_fields, new_values)
  values (
    p_performed_by, 'profiles_talent', p_talent_id, 'erase',
    array['stage_name','full_name','bio','short_bio','profile_photo_url',
          'profile_photo_public_id','cover_photo_url','cover_photo_public_id',
          'url_trailer_video','url_live_performance_video','date_of_birth',
          'primary_location','optional_location_1','optional_location_2',
          'optional_location_3','optional_location_4','en4tainment_profile_id',
          'rejection_note'],
    jsonb_build_object(
      'reason',           p_reason,
      'kyc_retained',     v_hold,
      'objects_queued',   v_queued,
      'rows_deleted_from', array['talent_contact','talent_media',
                                 'talent_unavailability','talent_favourites',
                                 'talent_rates','talent_profile_edits',
                                 'talent_contact_changes','notifications'],
      'blanked_in',       array['email_deliveries','talent_approvals.note',
                                'talent_edit_decisions.note'],
      'account_erased',   v_account,
      'retained',         array['bookings','contracts','payments',
                                'talent_payout_accounts',
                                'talent_payout_transactions','quotes',
                                'quote_requests','reviews_star','messages',
                                'user_consents','sensitive_asset_access_log'],
      'base_town_id_retained',        true,
      'base_coordinates_follow_town', true
    )
  );

  return query select p_talent_id, v_user_id, v_queued, v_hold, v_account;
end;
$function$;

revoke all on function public.anonymise_talent(uuid, uuid, text) from public, anon, authenticated;
grant execute on function public.anonymise_talent(uuid, uuid, text) to service_role;

comment on function public.anonymise_talent(uuid, uuid, text) is
  'PDPA s.16 erasure of a talent, in place. Called by erase-talent after the files are destroyed. account_erasable = true tells the caller to close the sign-in with auth.admin.deleteUser(id, true): a SOFT delete, because a hard one cascades to payments and reviews.';
