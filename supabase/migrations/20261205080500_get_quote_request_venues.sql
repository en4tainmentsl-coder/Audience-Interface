-- Expose a quote request's venue name and street address to the parties who
-- can already read that quote request.
--
-- Why a SECURITY DEFINER function and not an RLS policy on profiles_venues:
-- that table also holds contact_person, contact_email, contact_phone,
-- contact_mobile, br_number, registered_name and registered_address. RLS is
-- row-level, so any policy wide enough to show a venue's name would also
-- disclose its contact details and business registration. This function
-- returns three columns and nothing else.
--
-- Why it is needed at all: CHECK quote_requests_address_for_non_venue allows
-- event_address to be NULL whenever venue_id is set, so on a venue booking the
-- venue row is the ONLY place the location exists. Without this, a talent sees
-- no location for a venue gig and decides whether to quote without knowing
-- where they would be playing.
--
-- Mirrors get_quote_request_client_names(), which solves the same problem for
-- the client's name, and is deliberately keyed by quote request rather than by
-- booking so it serves the Requests page at quote time as well as the Bookings
-- page afterwards.
--
-- Visibility rule: exactly the two SELECT policies on quote_requests —
-- quote_requests_owner_select (the raising client, which is the venue's own
-- user on a venue-originated request) and qr_talent_select_targeted (the
-- targeted talent). It therefore discloses nothing to anyone who could not
-- already read the row.
--
-- Uses search_path = '' with fully-qualified names rather than the sibling
-- function's search_path = public, matching the stricter convention of the
-- newer append-only guards. Deliberate, not drift.

create or replace function public.get_quote_request_venues()
returns table (
  quote_request_id uuid,
  name_of_venue text,
  address_row_1 text,
  address_city text
)
language sql
stable
security definer
set search_path = ''
as $$
  select qr.id, pv.name_of_venue, pv.address_row_1, pv.address_city
  from public.quote_requests qr
  join public.profiles_venues pv on pv.id = qr.venue_id
  where auth.uid() = qr.client_user_id
     or auth.uid() in (
       select pt.user_id
       from public.profiles_talent pt
       where pt.id = qr.talent_id
     );
$$;

-- REVOKE FROM PUBLIC does NOT remove the EXECUTE that Supabase's default
-- privileges grant to anon and authenticated BY NAME — they must be named
-- explicitly. This was caught on rate_config_at, which was briefly callable
-- by anonymous visitors because only PUBLIC was revoked.
revoke all on function public.get_quote_request_venues() from public;
revoke all on function public.get_quote_request_venues() from anon;
revoke all on function public.get_quote_request_venues() from authenticated;

grant execute on function public.get_quote_request_venues() to authenticated;
grant execute on function public.get_quote_request_venues() to service_role;