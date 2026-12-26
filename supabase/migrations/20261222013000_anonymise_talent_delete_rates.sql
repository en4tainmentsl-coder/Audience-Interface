-- talent_rates is deleted by anonymise_talent, and the audit record says so.
--
-- Found 2026-12-20 when the first production erasure left 7 talent_rates rows
-- behind on the erased talent. It was in neither list: not deleted, and not
-- named in the audit record's `retained` array either, so its survival had
-- never actually been decided.
--
-- Decided 2026-12-22: DELETE. Two facts settled it. Nothing in the schema has
-- a foreign key to talent_rates, so removing the rows breaks no quote,
-- booking, contract or payment. And it holds no transaction history --
-- id, talent_id, category, amount, rate_updated_at, created_at -- it is a
-- current price list, while historical money lives on quotes and bookings,
-- which snapshot their own amounts and are retained deliberately.
--
-- The privacy argument runs the same way: talent_id survives an erasure and
-- links through user_id to a retained auth.users row, so a kept rate card
-- leaves "what this person charged for weddings" attached to an identifiable
-- individual after a s.16 request, with nothing needing it.
--
-- This also matches the existing pattern exactly. The four tables already
-- deleted -- talent_contact, talent_media, talent_unavailability,
-- talent_favourites -- are all current-state. The retained list is all
-- historical. talent_rates belongs with the former.
--
-- Only two lines of the function change: the delete, and 'talent_rates' in
-- rows_deleted_from. Everything else is the live definition as of
-- 20261220133000, reproduced unchanged.

CREATE OR REPLACE FUNCTION public.anonymise_talent(p_talent_id uuid, p_performed_by uuid DEFAULT NULL::uuid, p_reason text DEFAULT 'PDPA s.16 erasure request'::text)
 RETURNS TABLE(talent_id uuid, user_id uuid, objects_queued integer, kyc_retained boolean)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  v_user_id uuid;
  v_hold    boolean := false;
  v_queued  integer := 0;
  v_n       integer;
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
          'optional_location_3','optional_location_4','en4tainment_profile_id'],
    jsonb_build_object(
      'reason',           p_reason,
      'kyc_retained',     v_hold,
      'objects_queued',   v_queued,
      'rows_deleted_from', array['talent_contact','talent_media',
                                 'talent_unavailability','talent_favourites',
                                 'talent_rates'],
      'retained',         array['bookings','contracts','payments',
                                'talent_payout_accounts',
                                'talent_payout_transactions','quotes',
                                'quote_requests','reviews_star'],
      'base_town_id_retained',        true,
      'base_coordinates_follow_town', true
    )
  );

  return query select p_talent_id, v_user_id, v_queued, v_hold;
end;
$function$
