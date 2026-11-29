-- ═══════════════════════════════════════════════════════════════════════════
-- PDPA s.16 erasure — anonymise in place.
--
-- DECIDED 2026-11-29: erasure anonymises, it does not delete. Both privacy
-- policies promise booking, payment and payout records are kept for the period
-- Sri Lankan tax and accounting law requires (generally not less than five
-- years), and the talent policy says reviews are retained permanently as part
-- of the public rating record. A hard delete cannot honour either.
--
-- WHY auth.users IS NEVER DELETED HERE
-- profiles_users.id references auth.users ON DELETE CASCADE, and from
-- profiles_users the cascade runs on to payments.payer_user_id,
-- talent_payout_transactions.initiated_by, reviews_star.reviewer_user_id,
-- quote_requests.client_user_id, messages.sender_id and documents. Deleting the
-- auth row would therefore destroy the financial records the policies promise
-- to retain. bookings.client_user_id has no delete rule and would block the
-- statement for anyone holding a booking, which hides the problem rather than
-- preventing it: a user with no bookings loses their payments silently.
-- Sign-in is disabled by the caller through the auth admin API instead.
--
-- WHY A DELETION QUEUE
-- A Postgres function cannot reach R2 or Cloudinary. If this function cleared
-- the object keys and the caller then failed to delete the objects, a NIC image
-- would remain in R2 with nothing left pointing at it — undiscoverable and
-- undeletable. The keys are therefore written here first and cleared only once
-- the object is confirmed gone, which turns an invisible orphan into one a
-- query can find.
-- ═══════════════════════════════════════════════════════════════════════════

begin;

create table if not exists public.pending_object_deletions (
  id            bigint generated always as identity primary key,
  store         text        not null check (store in ('r2', 'cloudinary')),
  object_key    text        not null,
  bucket        text,
  resource_type text,
  subject_kind  text        not null,
  subject_id    uuid        not null,
  reason        text        not null,
  requested_at  timestamptz not null default now(),
  deleted_at    timestamptz,
  attempts      integer     not null default 0,
  last_error    text
);

comment on table public.pending_object_deletions is
  'Objects in R2 or Cloudinary that must be destroyed to complete an erasure. A row is written BEFORE the database key is cleared and is stamped deleted_at only once the object is confirmed gone. Rows with deleted_at IS NULL and a rising attempts count are erasures that have not actually finished.';

-- The queue is only ever read and written by the service role.
alter table public.pending_object_deletions enable row level security;
revoke all on public.pending_object_deletions from public, anon, authenticated;

create policy service_role_full_access on public.pending_object_deletions
  for all to service_role using (true) with check (true);

create index if not exists pending_object_deletions_outstanding_idx
  on public.pending_object_deletions (requested_at)
  where deleted_at is null;

create or replace view public.erasure_health as
select count(*) filter (where deleted_at is null)                          as outstanding,
       count(*) filter (where deleted_at is null and attempts >= 3)        as stuck,
       min(requested_at) filter (where deleted_at is null)                 as oldest_outstanding,
       count(*) filter (where deleted_at is not null)                      as completed
from public.pending_object_deletions;

revoke all on public.erasure_health from public, anon, authenticated;

comment on view public.erasure_health is
  'Whether erasures are actually finishing. outstanding > 0 for more than a few minutes, or any stuck rows, means personal data still exists in object storage after the database said it was erased.';

commit;

-- Run outside a transaction block: PostgreSQL permits ADD VALUE inside one but
-- forbids USING the new value in that same transaction, and keeping it separate
-- avoids depending on that distinction.
alter type public.audit_action add value if not exists 'erase';

begin;

-- ═══════════════════════════════════════════════════════════════════════════
-- anonymise_talent — the act of erasure itself.
--
-- What survives, and why:
--   bookings, contracts, payments, payout accounts and transactions, quotes and
--   quote requests  — the five-year tax and accounting obligation both policies
--   state, and the legal-hold carve-out they both reserve.
--   reviews_star — the talent policy says reviews are retained permanently as
--   part of the public rating record; the profile they point at is anonymous
--   after this runs, so the review survives without naming anyone.
--
-- What cannot be cleared:
--   base_town_id is NOT NULL, so an erased profile keeps a town. A town
--   centroid identifies nobody on its own and every talent shares one with
--   thousands of people, but it is a residue and it is recorded here rather
--   than left for someone to find and wonder about.
--
-- The audit row deliberately records WHICH fields were cleared and never their
-- values. Writing the old profile into audit_log.old_values would preserve a
-- verbatim copy of the data inside the record of erasing it.
-- ═══════════════════════════════════════════════════════════════════════════
create or replace function public.anonymise_talent(
  p_talent_id    uuid,
  p_performed_by uuid default null,
  p_reason       text default 'PDPA s.16 erasure request'
)
returns table (
  talent_id      uuid,
  user_id        uuid,
  objects_queued integer,
  kyc_retained   boolean
)
language plpgsql
security definer
set search_path to 'public'
as $$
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

  -- ── Queue every object BEFORE any key is cleared ────────────────────────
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

  -- ── Anonymise ───────────────────────────────────────────────────────────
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
         base_latitude              = null,
         base_longitude             = null,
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
          'optional_location_3','optional_location_4','base_latitude',
          'base_longitude','en4tainment_profile_id'],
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
      'base_town_id_retained', true
    )
  );

  return query select p_talent_id, v_user_id, v_queued, v_hold;
end;
$$;

revoke execute on function public.anonymise_talent(uuid, uuid, text)
  from public, anon, authenticated;
grant execute on function public.anonymise_talent(uuid, uuid, text) to service_role;

comment on function public.anonymise_talent(uuid, uuid, text) is
  'PDPA s.16 erasure. Anonymises a talent in place and queues their R2 and Cloudinary objects for destruction. Does NOT delete auth.users: profiles_users cascades to payments, payout transactions, reviews and quote requests, so deleting the auth row would destroy records the privacy policies promise to retain. Disable sign-in through the auth admin API instead. Honours talent_identity.kyc_legal_hold, which leaves the KYC set untouched and reports kyc_retained = true.';

commit;

begin;

-- audit_log.action is constrained TWICE: by the audit_action enum and by
-- chk_audit_action, which restates the same list. Adding a value to the enum is
-- therefore not enough — the CHECK rejects it, and does so at INSERT time, which
-- is the middle of an erasure. The constraint is extended rather than dropped
-- because the project documents its CHECK constraints deliberately
-- (CHECK_Constraints_Reference), but it is worth recording that the second
-- enforcement adds nothing the enum does not already give and is now a second
-- place to remember.
alter table public.audit_log drop constraint if exists chk_audit_action;

alter table public.audit_log add constraint chk_audit_action
  check (action = any (array[
    'insert'::audit_action,
    'update'::audit_action,
    'delete'::audit_action,
    'login'::audit_action,
    'approve'::audit_action,
    'reject'::audit_action,
    'erase'::audit_action
  ]));

commit;
