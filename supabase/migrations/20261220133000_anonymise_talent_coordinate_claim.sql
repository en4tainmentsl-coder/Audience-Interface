-- anonymise_talent: stop claiming to clear base_latitude / base_longitude.
--
-- Found 2026-12-20 by verifying the row after the first real PDPA s.16
-- erasure (talent 02bee6de, Todoist 6jCfPc825pxvWq95).
--
-- The function set both columns to null and listed both in the audit_log
-- changed_fields array. Neither ever cleared. set_talent_base_coordinates is
-- a BEFORE INSERT OR UPDATE OF base_town_id, base_latitude, base_longitude
-- trigger on profiles_talent, and whenever base_town_id is non-null it
-- re-derives both from public.towns in the same statement:
--
--   IF NEW.base_town_id IS NULL THEN
--     NEW.base_latitude := NULL; NEW.base_longitude := NULL;
--   ELSE
--     SELECT t.latitude, t.longitude INTO NEW.base_latitude, NEW.base_longitude
--       FROM public.towns t WHERE t.id = NEW.base_town_id;
--   END IF;
--
-- base_town_id is retained deliberately -- the audit record says so itself
-- with base_town_id_retained: true -- so the nulls are overwritten every
-- time. The erased row still carried 6.935480 / 79.848680 afterwards.
--
-- WHY THIS IS THE FIX RATHER THAN CLEARING base_town_id TOO
--   The coordinates are the town centroid, not the person's address, and the
--   town is retained on purpose. Clearing them would reveal nothing that
--   retaining base_town_id does not already reveal, so there is no privacy
--   gain to chase. What was wrong was the RECORD: a PDPA s.16 erasure entry
--   that names two fields as cleared when they are still populated. The
--   remedy is to make the record describe what actually happens.
--
-- CHANGES, and nothing else:
--   1. base_latitude and base_longitude removed from the UPDATE
--   2. 'base_latitude' and 'base_longitude' removed from changed_fields
--   3. base_coordinates_follow_town added to new_values, so the audit entry
--      states positively why they are absent rather than leaving a reader to
--      wonder whether they were missed
--
-- Behaviour is otherwise byte-identical to the version this replaces.

create or replace function public.anonymise_talent(
  p_talent_id    uuid,
  p_performed_by uuid default null::uuid,
  p_reason       text default 'PDPA s.16 erasure request'::text
)
returns table(talent_id uuid, user_id uuid, objects_queued integer, kyc_retained boolean)
language plpgsql
security definer
set search_path to 'public'
as $function$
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
                                 'talent_unavailability','talent_favourites'],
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
$function$;
