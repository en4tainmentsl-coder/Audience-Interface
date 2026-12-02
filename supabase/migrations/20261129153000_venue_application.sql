-- ═══════════════════════════════════════════════════════════════════════════
-- Venue application: the two fields the old signup form collected and threw
-- away, plus the role promotion that sends an approved venue to the right
-- dashboard.
--
-- CONTEXT (decided 2026-11-29)
-- There is no separate venue signup. Everyone signs in as a client — Google
-- OAuth or email OTP via SignInModal — and a client may then apply to register
-- a venue. VenuePortal's signInWithPassword/signUp pair was the only password
-- auth anywhere in the product and is removed in the same change as this
-- migration.
--
-- A venue account is a BUSINESS account: on approval the owner's role moves
-- client -> venue, so Navbar routes them to the venue dashboard and
-- RequestQuote locks the venue field to their own venue.
-- ═══════════════════════════════════════════════════════════════════════════

alter table public.profiles_venues
  add column if not exists br_number         text not null default '',
  add column if not exists registered_address text not null default '';

comment on column public.profiles_venues.br_number is
  'Business Registration number as issued. Declared by the venue. Directus cannot edit it — z_directus_column_scope allows only approval_status, is_verified, updated_at.';

comment on column public.profiles_venues.registered_address is
  'Legal entity address as printed on the BR certificate. Deliberately distinct from the venue''s physical address, which lives in address_row_1 .. address_postal_code.';

-- ── Role promotion on approval ───────────────────────────────────────────────
-- SECURITY DEFINER is required, not cosmetic. profiles_users carries RLS whose
-- only non-service policy is users_update_own (auth.uid() = id), so an admin
-- approving someone else's venue through an authenticated session would be
-- blocked from updating that someone's row. Running as the definer bypasses it.
--
-- enforce_user_trust_fields() freezes profiles_users.role on self-update, but
-- passes when auth.uid() IS NULL (Directus) or the caller is admin — which is
-- every real approval path, and none of the paths a venue could drive itself.
--
-- The role = 'client' guard means this only ever promotes a client. A talent
-- who registers a venue keeps role 'talent' and is not silently demoted; that
-- case needs a product decision, and failing closed is the safe default.
create or replace function public.promote_venue_owner_on_approval()
returns trigger
language plpgsql
security definer
set search_path to 'public'
as $$
begin
  if new.approval_status = 'approved'
     and old.approval_status is distinct from 'approved' then
    update public.profiles_users
       set role = 'venue'
     where id = new.user_id
       and role = 'client';
  end if;
  return new;
end;
$$;

create trigger z_promote_venue_owner_on_approval
  after update of approval_status on public.profiles_venues
  for each row
  execute function public.promote_venue_owner_on_approval();
