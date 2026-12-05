-- Let a booking's participants record the Google Calendar event they created
-- for it, without granting them UPDATE on public.bookings.
--
-- Why a function and not an RLS policy: enforce_booking_provenance freezes the
-- money and provenance columns on UPDATE, but booking_status, completed_at,
-- auto_completed, payment_advanced and the cancellation columns are NOT frozen.
-- An UPDATE policy wide enough to save a calendar link would also let a talent
-- mark their own booking completed or paid. This function writes exactly two
-- columns.
--
-- Until now there was no UPDATE policy on bookings for authenticated at all, so
-- En410's calendar sync wrote nothing: the link survived in local state and
-- vanished on reload. It had never been exercised, because the page that calls
-- it could not load any bookings to begin with.
--
-- State rule: pending and confirmed only. A pending booking is synced as a
-- visually distinct event (its own colourId, shown as Free rather than Busy,
-- and prefixed in the title) so an unconfirmed gig never reads as settled and
-- never blocks the talent's availability. Cancelled, completed and disputed
-- bookings are refused.
--
-- google_calendar_event_id is stored alongside the link because the id is what
-- a later update or deletion needs — recolouring the event when the booking is
-- confirmed, and removing it on cancellation at the talent's next sign-in.
-- Nothing has ever written that column before.

create or replace function public.set_booking_calendar_event(
  p_booking_id uuid,
  p_event_link text,
  p_event_id   text
)
returns void
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_status  public.booking_status;
  v_allowed boolean;
begin
  -- Participant test mirrors the bookings_participant_read policy exactly.
  select b.booking_status,
         (
           auth.uid() = b.client_user_id
           or exists (
             select 1 from public.profiles_talent pt
              where pt.id = b.talent_id and pt.user_id = auth.uid()
           )
           or exists (
             select 1 from public.profiles_venues pv
              where pv.id = b.venue_id and pv.user_id = auth.uid()
           )
         )
    into v_status, v_allowed
    from public.bookings b
   where b.id = p_booking_id;

  if not found then
    raise exception 'Booking % does not exist.', p_booking_id
      using errcode = '23503';
  end if;

  if not v_allowed then
    raise exception 'You are not a participant in booking %.', p_booking_id
      using errcode = '42501';
  end if;

  if v_status not in ('pending', 'confirmed') then
    raise exception
      'A calendar event cannot be saved against a % booking.', v_status
      using errcode = '42501';
  end if;

  update public.bookings
     set google_calendar_event_link = p_event_link,
         google_calendar_event_id   = p_event_id
   where id = p_booking_id;
end;
$$;

-- REVOKE FROM PUBLIC does not remove the EXECUTE that Supabase's default
-- privileges grant to anon and authenticated by name.
revoke all on function public.set_booking_calendar_event(uuid, text, text) from public;
revoke all on function public.set_booking_calendar_event(uuid, text, text) from anon;
revoke all on function public.set_booking_calendar_event(uuid, text, text) from authenticated;

grant execute on function public.set_booking_calendar_event(uuid, text, text) to authenticated;
grant execute on function public.set_booking_calendar_event(uuid, text, text) to service_role;