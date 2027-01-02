import React, { useState, useEffect } from 'react';
import { useSearchParams, Link } from 'react-router';
import { Button } from '../components/Button';
import { supabase } from '../services/supabase';
import { TownAutocomplete, type TownPick } from '../components/TownAutocomplete';
import { CheckCircle, Music, MapPin, Calendar, Clock, AlertCircle } from 'lucide-react';
import type { Database } from '../database.types';
import { EVENT_TYPES } from '../constants/eventTypes';
import { AUDIENCE_CAPACITY_BANDS, type AudienceCapacityBand } from '../constants/audienceCapacity';
import { SignInModal } from '../components/SignInModal';
import { ClientOnboarding } from '../components/ClientOnboarding';

type EventType = Database['public']['Enums']['events_type'];

interface TalentOption {
  id: string;
  stage_name: string | null;
}

interface VenueOption {
  id: string;
  name_of_venue: string;
  address_city: string;
  latitude: number | null;
  longitude: number | null;
}

// Mirrors the live `events_type` Postgres enum. Verified against the live DB
// 2026-08-24 — exact match. Keep in sync manually if the enum is ever altered;
// there is no runtime introspection of it here.
// Sri Lanka is UTC+05:30 year-round and observes no DST, so a fixed offset is
// correct and avoids the browser-timezone bug: constructing `new Date(date+time)`
// interprets the input in the *viewer's* zone, which would place an event booked
// from London 5.5 hours off the intended local time.
const LK_UTC_OFFSET = '+05:30';

interface QuoteFormData {
  date: string;
  startTime: string;
  endTime: string;
  location: string;
  eventAddress: string;
  townLabel: string;
  townId: number | null;
  townLatitude: number | null;
  townLongitude: number | null;
  venueId: string;
  talentId: string;
  eventType: EventType | '';
  audienceCapacity: AudienceCapacityBand | '';
  notes: string;
}

// Advance a YYYY-MM-DD string by one day. Deliberately uses UTC arithmetic on a
// date-only value so the result cannot drift across a local midnight boundary.
const addOneDay = (isoDate: string): string => {
  const dt = new Date(`${isoDate}T00:00:00Z`);
  dt.setUTCDate(dt.getUTCDate() + 1);
  return dt.toISOString().slice(0, 10);
};

// Minimum lead time, mirroring the `quote_requests_set_responds_by` trigger,
// which rejects any request whose event starts inside 120 hours with a 23514.
// The database stays the authority; this exists so a client learns the rule
// before filling in the whole form instead of from a raw error afterwards.
const LEAD_TIME_HOURS = 120;

// Earliest event date a client may pick, as YYYY-MM-DD in Sri Lanka local terms.
// Shifts into LK time before taking the date part so the boundary is the Sri
// Lankan calendar day and not the viewer's - same reasoning as LK_UTC_OFFSET.
// Coarse by design: a date exactly five days out can still fail the precise
// timestamp check in handleSubmit when the start time is early in the day.
const earliestEventDate = (): string => {
  const cutoffUtcMs = Date.now() + LEAD_TIME_HOURS * 3_600_000;
  const lkShifted = new Date(cutoffUtcMs + 5.5 * 3_600_000);
  return lkShifted.toISOString().slice(0, 10);
};

export const RequestQuote: React.FC = () => {
  const [searchParams] = useSearchParams();
  const preSelectedTalentId: string | null = searchParams.get('artistId');

  const [formData, setFormData] = useState<QuoteFormData>({
    date: '',
    startTime: '',
    endTime: '',
    location: '',
    eventAddress: '',
    townLabel: '',
    townId: null,
    townLatitude: null,
    townLongitude: null,
    venueId: '',
    talentId: preSelectedTalentId || '',
    eventType: '',
    audienceCapacity: '',
    notes: ''
  });

  const [talentOptions, setTalentOptions] = useState<TalentOption[]>([]);
  const [talentLoading, setTalentLoading] = useState<boolean>(true);

  const [needsOnboarding, setNeedsOnboarding] = useState(false);
  const [authEmail, setAuthEmail] = useState<string | null>(null);
  const [suggestedName, setSuggestedName] = useState('');

  const [venueOptions, setVenueOptions] = useState<VenueOption[]>([]);

  const [authChecked, setAuthChecked] = useState<boolean>(false);
  const [isLoggedIn, setIsLoggedIn] = useState<boolean>(false);
  const [showSignIn, setShowSignIn] = useState(false);
  const [userRole, setUserRole] = useState<string | null>(null);
  const [userId, setUserId] = useState<string | null>(null);

  const [isSubmitted, setIsSubmitted] = useState<boolean>(false);
  const [loading, setLoading] = useState<boolean>(false);
  const [errorMessage, setErrorMessage] = useState<string | null>(null);

  // Auth gate — login is required to submit a quote request.
  useEffect(() => {
    async function checkAuth() {
      const { data: { user } } = await supabase.auth.getUser();
      setIsLoggedIn(!!user);
      if (user) {
        setUserId(user.id);
        setAuthEmail(user.email ?? null);
        setSuggestedName(
          (user.user_metadata?.full_name as string | undefined) ?? ''
        );
        const { data: profile } = await supabase
          .from('profiles_users')
          .select('role')
          .eq('id', user.id)
          .maybeSingle();
        setUserRole(profile?.role || null);
        setNeedsOnboarding(!profile);
      }
      setAuthChecked(true);
    }
    checkAuth();
  }, []);

    // Which event types each public talent takes. From talent_offered_event_types,
  // which exposes THAT a talent does weddings but never WHAT they charge —
  // talent_rates is private (D-046), so this view is the only way the picker can
  // filter at all.
  const [offeredBy, setOfferedBy] = useState<Record<string, string[]>>({});

  useEffect(() => {
    async function loadTalent() {
      setTalentLoading(true);

      const [{ data: talent, error }, { data: offered }] = await Promise.all([
        supabase.from('talent_public_profiles').select('id, stage_name').eq('is_public', true).order('stage_name'),
        supabase.from('talent_offered_event_types').select('talent_id, event_type'),
      ]);

      if (!error && talent) {
        // View columns are typed as nullable; id never is.
        setTalentOptions(talent.flatMap(t => (t.id ? [{ id: t.id, stage_name: t.stage_name }] : [])));
        // No auto-selection. Picking someone on the client's behalf is a choice
        // they did not make, and with filtering it would silently land on
        // whoever sorts first among those offering the category.
      }

            // View columns arrive as nullable: Postgres reports no NOT NULL metadata
      // for a view, so the generated types widen every column. Neither is ever
      // null in practice — both come from NOT NULL base columns.
      const map: Record<string, string[]> = {};
      for (const row of offered ?? []) {
        if (!row.talent_id || !row.event_type) continue;
        (map[row.talent_id] ??= []).push(row.event_type as string);
      }
      setOfferedBy(map);

      setTalentLoading(false);
    }
    loadTalent();
  }, []);

  // The package for the chosen event type, so the client sees what they are
  // choosing a window against.
  const [packageLabel, setPackageLabel] = useState<string | null>(null);

  useEffect(() => {
    if (!formData.eventType) { setPackageLabel(null); return; }
    let cancelled = false;
    supabase
      .from('event_type_packages')
      .select('label')
      .eq('event_type', formData.eventType)
      .maybeSingle()
      .then(({ data }) => { if (!cancelled) setPackageLabel(data?.label ?? null); });
    return () => { cancelled = true; };
  }, [formData.eventType]);

  // Journey A: arrived from an artist page, talent fixed, event type variable.
  // Journey B: arrived directly, event type first, then a filtered picker.
  const talentIsFixed = !!preSelectedTalentId;

  const selectableTalent = formData.eventType
    ? talentOptions.filter(t => (offeredBy[t.id] ?? []).includes(formData.eventType))
    : talentOptions;

  const fixedTalentTakesThis =
    !preSelectedTalentId || !formData.eventType ||
    (offeredBy[preSelectedTalentId] ?? []).includes(formData.eventType);

  // Venue options depend on WHO is asking, so this waits for the role rather
  // than firing on mount.
  //
  // Clients: any approved venue, as the event location. venue_id stays optional
  // and the town selection carries the location when none is chosen.
  //
  // Venue-role users: ONLY their own approved venues. D-020 rejects a
  // venue-role insert with venue_id NULL at the RLS layer, so the picker is
  // preselected and locked. A venue user whose venue is not yet approved gets
  // zero rows and cannot file at all — that is deliberate: nothing can be
  // booked at a venue until the venue is approved.
  useEffect(() => {
    if (!authChecked || !isLoggedIn) return;
    async function loadVenues() {
      let q = supabase
        .from('profiles_venues')
        .select('id, name_of_venue, address_city, latitude, longitude')
        .eq('approval_status', 'approved');

      if (userRole === 'venue' && userId) q = q.eq('user_id', userId);

      const { data, error } = await q.order('name_of_venue');
      if (!error && data) {
        setVenueOptions(data as VenueOption[]);
        if (userRole === 'venue' && data.length > 0) {
          setFormData(prev => ({ ...prev, venueId: prev.venueId || data[0].id }));
        }
      }
    }
    loadVenues();
  }, [authChecked, isLoggedIn, userRole, userId]);

  useEffect(() => {
    if (preSelectedTalentId) {
      setFormData(prev => ({ ...prev, talentId: preSelectedTalentId }));
    }
  }, [preSelectedTalentId]);

  const handleChange = (e: React.ChangeEvent<HTMLInputElement | HTMLSelectElement | HTMLTextAreaElement>): void => {
    const { name, value } = e.target;
    setFormData(prev => ({ ...prev, [name]: value }));
  };

  const handleSubmit = async (e: React.FormEvent): Promise<void> => {
    e.preventDefault();

    if (!formData.talentId) {
      setErrorMessage("Please select a talent before submitting.");
      return;
    }

    if (!formData.eventType) {
      setErrorMessage("Please select an event type before submitting.");
      return;
    }

    if (!formData.audienceCapacity) {
      setErrorMessage("Please tell us roughly how many guests are expected.");
      return;
    }

    if (!formData.townId) {
      setErrorMessage("Please choose the town where the event will take place, from the list.");
      return;
    }

    if (!formData.date || !formData.startTime || !formData.endTime) {
      setErrorMessage("Please provide the event date, start time and end time.");
      return;
    }

    setLoading(true);
    setErrorMessage(null);

    try {
      const { data: { user } } = await supabase.auth.getUser();

      if (!user) {
        setLoading(false);
        setErrorMessage("Your session has expired. Please sign in again to submit a quote request.");
        setIsLoggedIn(false);
        return;
      }

      // `starts_at` / `ends_at` are timestamptz and NOT NULL. `duration_hours`
      // is a GENERATED column — writing to it raises an error, so it is omitted.
      // An end time at or before the start time means the event runs past
      // midnight (an 8pm–1am wedding), so the end date rolls forward a day.
      const endsOnNextDay = formData.endTime <= formData.startTime;
      const endDate = endsOnNextDay ? addOneDay(formData.date) : formData.date;

      const startsAt = `${formData.date}T${formData.startTime}:00${LK_UTC_OFFSET}`;
      const endsAt = `${endDate}T${formData.endTime}:00${LK_UTC_OFFSET}`;

      // Mirrors `quote_requests_set_responds_by`. Checked on the full timestamp
      // rather than the date alone: a date five days out with an early start
      // time is still inside the 120-hour window, which the `min` attribute on
      // the date input cannot catch.
      if (new Date(startsAt).getTime() - Date.now() < LEAD_TIME_HOURS * 3_600_000) {
        setLoading(false);
        setErrorMessage(
          `Requests must be made at least 5 days before the event — ${earliestEventDate()} at the earliest. Please choose a later date or start time.`
        );
        return;
      }

      // Satisfies quote_requests_has_location. The chosen town's centroid is
      // written as the floor; a selected venue's own coordinates override it
      // when present. Note venue lat/lng are nullable, so venue_id alone would
      // satisfy the CHECK while leaving distance_km with nothing to compute -
      // hence the town value is never omitted. Travel is charged per km on this
      // distance, so the town replaced a district centroid that could be tens
      // of kilometres out.
      const venue = venueOptions.find(v => v.id === formData.venueId);

      let eventLatitude: number | null = formData.townLatitude;
      let eventLongitude: number | null = formData.townLongitude;

      if (venue && venue.latitude !== null && venue.longitude !== null) {
        eventLatitude = Number(venue.latitude);
        eventLongitude = Number(venue.longitude);
      }

      const { error } = await supabase.from('quote_requests').insert({
        client_user_id: user.id,
        talent_id: formData.talentId,
        event_type: formData.eventType,
        audience_capacity: formData.audienceCapacity,
        starts_at: startsAt,
        ends_at: endsAt,
        venue_id: formData.venueId || null,
        location: formData.location,
        event_address: formData.venueId ? null : (formData.eventAddress.trim() || null),
        event_latitude: eventLatitude,
        event_longitude: eventLongitude,
        special_requirements: formData.notes,
        status: 'open'
      });

      if (error) throw error;

      setLoading(false);
      setIsSubmitted(true);
    } catch (error: any) {
      console.error('Quote Request Error:', error);
      setLoading(false);
      setErrorMessage("Something went wrong. Please try again or check your parameters.");
    }
  };

  if (isSubmitted) {
    return (
      <div className="pt-32 pb-20 min-h-screen bg-brand-dark flex items-center justify-center px-4" id="quote-success-screen">
        <div className="max-w-md w-full text-center bg-brand-surface p-12 rounded-3xl border border-brand-lime/30 shadow-2xl animate-in zoom-in-95 duration-500">
          <div className="w-24 h-24 bg-brand-lime/20 rounded-full flex items-center justify-center mx-auto mb-8 text-brand-lime">
            <CheckCircle size={48} />
          </div>
          <h1 className="text-4xl font-black text-white mb-4 uppercase italic">Success!</h1>
          <p className="text-gray-400 text-lg mb-10">
            Your quotation request has been sent directly to the talent you selected. You'll be notified as soon as they respond.
          </p>
          <Link to="/">
            <Button variant="primary" size="lg" className="w-full">Back to Home</Button>
          </Link>
        </div>
      </div>
    );
  }
    if (authChecked && isLoggedIn && needsOnboarding && userId) {
    return (
      <ClientOnboarding
        userId={userId}
        email={authEmail}
        suggestedName={suggestedName}
        onComplete={() => {
          setNeedsOnboarding(false);
          setUserRole('client');
        }}
      />
    );
  }

  // Auth gate: don't render the form (or let anyone fill it out) until we
  // know there's a valid session. Avoids a confusing failure at submit time.
  if (authChecked && !isLoggedIn) {
    return (
      <div className="pt-32 pb-20 min-h-screen bg-brand-dark flex items-center justify-center px-4" id="request-quote-auth-gate">
        <div className="max-w-md w-full text-center bg-brand-surface p-12 rounded-3xl border border-white/10 shadow-2xl">
          <h1 className="text-3xl font-black text-white mb-4 uppercase italic">Sign In Required</h1>
          <p className="text-gray-400 text-lg mb-6">
            Three quick steps before you can send a request.
          </p>
          <ol className="text-left text-gray-400 text-sm space-y-3 mb-10">
            <li><span className="text-brand-lime font-black">1.</span> Sign in with Google</li>
            <li><span className="text-brand-lime font-black">2.</span> Confirm your date of birth and contact number</li>
            <li><span className="text-brand-lime font-black">3.</span> Tell us about your event</li>
          </ol>
          <Button variant="primary" size="lg" className="w-full" onClick={() => setShowSignIn(true)}>
            Sign In
          </Button>
          <SignInModal
            open={showSignIn}
            onClose={() => setShowSignIn(false)}
            reason="Sign in to request a quote from this artist."
          />
        </div>
      </div>
    );
  }

  return (
    <div className="pt-32 pb-20 min-h-screen bg-brand-dark flex items-center justify-center px-4" id="request-quote-page">
      <div className="max-w-5xl w-full bg-brand-surface border border-white/10 rounded-3xl shadow-2xl overflow-hidden flex flex-col lg:flex-row">

        <div className="lg:w-2/5 bg-linear-to-br from-brand-purple via-brand-pink to-brand-indigo p-12 text-white flex flex-col justify-between relative overflow-hidden text-left animate-fade-in">
          <div className="relative z-10">
            <Music className="w-16 h-16 mb-10 text-brand-lime animate-pulse" />
            <h2 className="text-5xl font-black mb-6 uppercase tracking-tighter italic">Book the Future.</h2>
            <p className="text-white/80 text-lg leading-relaxed mb-8">
              Tell us your vision, and send your request directly to the talent you want.
            </p>
            <ul className="space-y-6">
              <li className="flex items-center gap-4 text-white/90 font-bold uppercase tracking-widest text-sm">
                <div className="bg-white/20 p-2 rounded-lg"><MapPin size={18} /></div>
                Island-wide Coverage
              </li>
              <li className="flex items-center gap-4 text-white/90 font-bold uppercase tracking-widest text-sm">
                <div className="bg-white/20 p-2 rounded-lg"><Calendar size={18} /></div>
                Custom Availability
              </li>
              <li className="flex items-center gap-4 text-white/90 font-bold uppercase tracking-widest text-sm">
                <div className="bg-white/20 p-2 rounded-lg"><Clock size={18} /></div>
                Tailored Sessions
              </li>
            </ul>
          </div>

          <div className="absolute -bottom-20 -right-20 opacity-20 transform rotate-12">
            <svg width="400" height="400" viewBox="0 0 100 100">
               <path d="M10,90 L50,10 L90,90 Z" fill="none" stroke="currentColor" strokeWidth="2" />
               <circle cx="50" cy="50" r="30" fill="none" stroke="currentColor" strokeWidth="2" />
            </svg>
          </div>
        </div>

        <div className="lg:w-3/5 p-10 md:p-14 bg-brand-surface text-left">
          <div className="mb-10">
            <h1 className="text-3xl font-black text-white mb-2 uppercase italic">Get a Quote</h1>
            <p className="text-gray-400">Fill out the details below to send a request directly to your chosen talent.</p>
          </div>

          {errorMessage && (
            <div className="mb-6 p-4 bg-red-500/10 border border-red-500/20 rounded-xl flex items-center gap-3 text-red-500 animate-in fade-in" id="quote-error-banner">
              <AlertCircle size={20} />
              <p className="text-sm">{errorMessage}</p>
            </div>
          )}

          {userRole === 'venue' && venueOptions.length === 0 && (
            <div className="mb-6 rounded-xl border border-amber-500/40 bg-amber-500/10 px-4 py-3 text-amber-200">
              <p className="text-sm">
                Your venue is not approved yet. Quote requests can only be filed
                once your venue has been approved.
              </p>
            </div>
          )}

          <form onSubmit={handleSubmit} className="space-y-6">
            <div className="grid grid-cols-1 md:grid-cols-2 gap-6">
              <div className="space-y-2">
                <label className="text-xs font-black text-brand-lime uppercase tracking-widest">Town</label>
                <TownAutocomplete
                  value={formData.townLabel}
                  townId={formData.townId}
                  onChange={(pick: TownPick | null, text: string) =>
                    setFormData((prev) => ({
                      ...prev,
                      townLabel: text,
                      townId: pick ? pick.id : null,
                      townLatitude: pick ? pick.latitude : null,
                      townLongitude: pick ? pick.longitude : null,
                    }))
                  }
                />
              </div>

            <div className="space-y-2">
              <label className="text-xs font-black text-brand-lime uppercase tracking-widest">
                  {userRole === 'venue' ? 'Your Venue' : 'Listed Venue (optional)'}
                </label>
                <select
                  name="venueId"
                  value={formData.venueId}
                  onChange={handleChange}
                  required={userRole === 'venue'}
                  disabled={venueOptions.length === 0 || userRole === 'venue'}
                  className="w-full bg-brand-dark/50 border border-white/10 rounded-xl px-4 py-3 text-white focus:ring-2 focus:ring-brand-purple focus:border-transparent outline-hidden transition-all appearance-none cursor-pointer disabled:opacity-50"
                >
                  {userRole !== 'venue' && (
                    <option value="">
                      {venueOptions.length === 0 ? 'No listed venues yet' : 'Not at a listed venue'}
                    </option>
                  )}
                  {venueOptions.map((v) => (
                    <option key={v.id} value={v.id}>{v.name_of_venue} — {v.address_city}</option>
                  ))}
                </select>
              </div>

              {/* Only for non-venue bookings: a venue already carries its own
                  address, and asking again would collect a second copy free to
                  disagree with the first. */}
              {!formData.venueId && (
                <div className="space-y-2">
                  <label className="text-xs font-black text-brand-lime uppercase tracking-widest">Event Address</label>
                  <input
                    type="text"
                    name="eventAddress"
                    required
                    value={formData.eventAddress}
                    onChange={handleChange}
                    placeholder="Street address the performer should come to"
                    className="w-full bg-brand-dark/50 border border-white/10 rounded-xl px-4 py-3 text-white placeholder-white/30 focus:ring-2 focus:ring-brand-purple focus:border-transparent outline-hidden transition-all"
                  />
                  <p className="text-xs text-white/50">
                    Coordinates decide the travel fee; this is how the performer finds the door.
                  </p>
                </div>
              )}
            </div>

            <div className="space-y-2">
              <label className="text-xs font-black text-brand-lime uppercase tracking-widest">Venue / Location Details</label>
              <input
                type="text"
                name="location"
                required
                value={formData.location}
                onChange={handleChange}
                placeholder="Hotel name, hall, or address"
                className="w-full bg-brand-dark/50 border border-white/10 rounded-xl px-4 py-3 text-white focus:ring-2 focus:ring-brand-purple focus:border-transparent outline-hidden transition-all placeholder:text-gray-600"
              />
            </div>

            <div className="grid grid-cols-1 md:grid-cols-3 gap-6">
              <div className="space-y-2">
                <label className="text-xs font-black text-brand-lime uppercase tracking-widest">Event Date</label>
                <input
                  type="date"
                  name="date"
                  required
                  min={earliestEventDate()}
                  value={formData.date}
                  onChange={handleChange}
                  className="w-full bg-brand-dark/50 border border-white/10 rounded-xl px-4 py-3 text-white focus:ring-2 focus:ring-brand-purple focus:border-transparent outline-hidden transition-all"
                />
              </div>
              <div className="space-y-2">
                <label className="text-xs font-black text-brand-lime uppercase tracking-widest">Start Time</label>
                <input
                  type="time"
                  name="startTime"
                  required
                  value={formData.startTime}
                  onChange={handleChange}
                  className="w-full bg-brand-dark/50 border border-white/10 rounded-xl px-4 py-3 text-white focus:ring-2 focus:ring-brand-purple focus:border-transparent outline-hidden transition-all"
                />
              </div>
              <div className="space-y-2">
                <label className="text-xs font-black text-brand-lime uppercase tracking-widest">End Time</label>
                <input
                  type="time"
                  name="endTime"
                  required
                  value={formData.endTime}
                  onChange={handleChange}
                  className="w-full bg-brand-dark/50 border border-white/10 rounded-xl px-4 py-3 text-white focus:ring-2 focus:ring-brand-purple focus:border-transparent outline-hidden transition-all"
                />
              </div>
            </div>

            {formData.startTime && formData.endTime && formData.endTime <= formData.startTime && (
              <p className="text-xs text-brand-lime/80 -mt-2">
                Ends after midnight — the event will be recorded as finishing the following day.
              </p>
            )}

            {packageLabel && (
              <p className="text-xs text-white/60 -mt-2">
                {EVENT_TYPES.find(e => e.value === formData.eventType)?.label} bookings are a set package:{' '}
                <span className="text-brand-lime">{packageLabel}</span>. A shorter window is fine — the fee is the same.
              </p>
            )}

            <div className="space-y-2">
              <label className="text-xs font-black text-brand-lime uppercase tracking-widest">Event Type</label>
              <select
                name="eventType"
                required
                value={formData.eventType}
                onChange={handleChange}
                className="w-full bg-brand-dark/50 border border-white/10 rounded-xl px-4 py-3 text-white focus:ring-2 focus:ring-brand-purple focus:border-transparent outline-hidden transition-all appearance-none cursor-pointer"
              >
                <option value="">Select an event type...</option>
                {EVENT_TYPES.map((et) => (
                  <option key={et.value} value={et.value}>{et.label}</option>
                ))}
              </select>
              {!fixedTalentTakesThis && (
                <p className="text-xs text-amber-400" role="alert">
                  This performer doesn't take {EVENT_TYPES.find(e => e.value === formData.eventType)?.label.toLowerCase()} bookings.{' '}
                  <Link to="/artists" className="underline">Browse performers who do</Link>.
                </p>
              )}
            </div>

            <div className="space-y-2">
              <label className="text-xs font-black text-brand-lime uppercase tracking-widest">Expected Guests</label>
              <select
                name="audienceCapacity"
                required
                value={formData.audienceCapacity}
                onChange={handleChange}
                className="w-full bg-brand-dark/50 border border-white/10 rounded-xl px-4 py-3 text-white focus:ring-2 focus:ring-brand-purple focus:border-transparent outline-hidden transition-all appearance-none cursor-pointer"
              >
                <option value="">Roughly how many people?</option>
                {AUDIENCE_CAPACITY_BANDS.map((b) => (
                  <option key={b.value} value={b.value}>{b.label}</option>
                ))}
              </select>
            </div>

            {!talentIsFixed && (
              <div className="space-y-2">
                <label className="text-xs font-black text-brand-lime uppercase tracking-widest">Select Talent</label>
                <select
                  name="talentId"
                  required
                  value={formData.talentId}
                  onChange={handleChange}
                  disabled={talentLoading || !formData.eventType || selectableTalent.length === 0}
                  className="w-full bg-brand-dark/50 border border-white/10 rounded-xl px-4 py-3 text-white focus:ring-2 focus:ring-brand-purple focus:border-transparent outline-hidden transition-all appearance-none cursor-pointer disabled:opacity-50"
                >
                  <option value="">
                    {talentLoading ? 'Loading talent...'
                      : !formData.eventType ? 'Choose an event type first'
                      : selectableTalent.length === 0 ? 'No performers take this kind of booking yet'
                      : 'Select a performer...'}
                  </option>
                  {!talentLoading && formData.eventType && selectableTalent.map((talent) => (
                    <option key={talent.id} value={talent.id}>{talent.stage_name || 'Unnamed artist'}</option>
                  ))}
                </select>
              </div>
            )}

            <div className="space-y-2">
              <label className="text-xs font-black text-brand-lime uppercase tracking-widest">Extra Vibes / Notes</label>
              <textarea
                name="notes"
                rows={3}
                value={formData.notes}
                onChange={handleChange}
                placeholder="Tell us about the event atmosphere..."
                className="w-full bg-brand-dark/50 border border-white/10 rounded-xl px-4 py-3 text-white focus:ring-2 focus:ring-brand-purple focus:border-transparent outline-hidden resize-none transition-all placeholder:text-gray-600"
              ></textarea>
            </div>

            <div className="pt-6">
              <Button
                type="submit"
                variant="primary"
                className="w-full py-5 text-lg"
                disabled={loading || talentLoading || !formData.talentId || !formData.eventType || !formData.townId || !fixedTalentTakesThis}
              >
                {loading ? 'Processing...' : 'Submit Quote Request'}
              </Button>
            </div>
          </form>
        </div>
      </div>
    </div>
  );
};
