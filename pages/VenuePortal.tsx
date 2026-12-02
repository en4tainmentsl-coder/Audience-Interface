import React, { useEffect, useState } from 'react';
import { motion } from 'framer-motion';
import {
  Building2, MapPin, CheckCircle, AlertCircle, Upload, Info, Clock, XCircle,
} from 'lucide-react';
import { Button } from '../components/Button';
import { supabase } from '../services/supabase';
import { SignInModal } from '../components/SignInModal';
import { ClientOnboarding } from '../components/ClientOnboarding';
import { TownAutocomplete, type TownPick } from '../components/TownAutocomplete';
import { uploadToR2 } from '../services/uploadToR2';
import { toE164 } from '../utils/phone';

// ═══════════════════════════════════════════════════════════════════════════
// VenuePortal — apply to register a venue.
//
// WHAT THIS PAGE USED TO BE
// A second front door. It carried the only signInWithPassword and the only
// auth.signUp() anywhere in the product, created profiles_users with role
// 'venue' directly, and uploaded the BR certificate to a Supabase Storage
// bucket named `documents`. That bucket never existed — all four Storage
// buckets were deleted on 2026-08-27 and R2 is the only object store — so
// every upload failed, `if (!uploadError)` swallowed the error, the URL was
// written to url_venue_photo (the venue's *public* image field), and the
// venue was told registration had succeeded. It also discarded br_number,
// registered_address and the coordinates, and its "Pin Location" button
// hardcoded Colombo Fort for every venue in the country.
//
// WHAT IT IS NOW (decided 2026-11-29)
// An application form for an already signed-in client. Everyone signs in once
// through SignInModal — Google or an emailed link — and a client may then
// apply to register a venue. That deletes the parallel password system and
// the four-step non-atomic signup that could orphan an auth.users row and
// lock an email out for good. It also means the applicant already holds a
// JWT, which is exactly what upload-document needs to resolve ownership.
//
// WHY THE ORDER IS draft -> attach -> submit
// upload-document resolves the venue from profiles_venues via the JWT, so the
// venue row must exist before its certificate can be attached. The row is
// created as `draft`, the certificate is attached, and only then does the
// application move to `pending_approval` — so a venue never reaches the review
// queue without the document the reviewer needs. enforce_venue_trust_fields
// permits exactly that transition and nothing beyond it: is_verified is forced
// false, only an admin can set `approved`, and on approval
// promote_venue_owner_on_approval moves the owner's role from client to venue.
//
// WHY THE TOWN PICKER, NOT A MAP PIN
// latitude/longitude here are read by RequestQuote to price travel per
// kilometre. TownAutocomplete's own notes record a booking about 1 km away
// priced at 16.62 km and Rs 4,986 on 2026-11-21 under the old district
// centroids. A single hardcoded coordinate would do that to every venue
// permanently, and a wrong coordinate is worse than a missing one because
// nothing detects it. The pick also supplies address_city, which clients see
// in the venue dropdown as "Venue name — City".
// ═══════════════════════════════════════════════════════════════════════════

interface InfoTooltipProps {
  text: string;
}

const InfoTooltip: React.FC<InfoTooltipProps> = ({ text }) => {
  const [show, setShow] = useState<boolean>(false);

  return (
    <div className="relative inline-block ml-1 align-middle">
      <button
        type="button"
        aria-label="More information"
        onClick={() => setShow(!show)}
        onMouseEnter={() => setShow(true)}
        onMouseLeave={() => setShow(false)}
        className="text-gray-500 hover:text-brand-purple transition-colors p-2 -m-2"
      >
        <Info size={14} />
      </button>
      {show && (
        <div className="absolute z-50 bottom-full left-1/2 -translate-x-1/2 mb-2 w-64 p-3 bg-brand-surface border border-white/10 rounded-lg shadow-2xl text-xs text-gray-300 leading-relaxed animate-fade-in text-left">
          {text}
          <div className="absolute top-full left-1/2 -translate-x-1/2 border-8 border-transparent border-t-brand-surface" />
        </div>
      )}
    </div>
  );
};

type ApprovalStatus = 'draft' | 'pending_approval' | 'approved' | 'rejected';

type VenueRow = {
  id: string;
  name_of_venue: string;
  approval_status: ApprovalStatus;
};

export const VenuePortal: React.FC = () => {
  // ── Session and profile ──────────────────────────────────────────────────
  const [authChecked, setAuthChecked] = useState<boolean>(false);
  const [isLoggedIn, setIsLoggedIn] = useState<boolean>(false);
  const [userId, setUserId] = useState<string | null>(null);
  const [authEmail, setAuthEmail] = useState<string | null>(null);
  const [suggestedName, setSuggestedName] = useState<string>('');
  const [needsOnboarding, setNeedsOnboarding] = useState<boolean>(false);
  const [userRole, setUserRole] = useState<string | null>(null);
  const [venues, setVenues] = useState<VenueRow[]>([]);
  const [loadError, setLoadError] = useState<string | null>(null);
  const [showSignIn, setShowSignIn] = useState<boolean>(false);

  // ── Application form ─────────────────────────────────────────────────────
  const [form, setForm] = useState({
    name: '',
    registeredName: '',
    brNumber: '',
    brFile: null as File | null,
    contactPerson: '',
    registeredAddress: '',
    streetAddress: '',
    townLabel: '',
    townId: null as number | null,
    townLatitude: null as number | null,
    townLongitude: null as number | null,
    registeredPhone: '',
    mobileNumber: '',
  });

  const [submitting, setSubmitting] = useState<boolean>(false);
  const [submitError, setSubmitError] = useState<string | null>(null);
  const [submitted, setSubmitted] = useState<boolean>(false);

  // Attaching a certificate to a draft that was saved but never completed.
  const [resumeFile, setResumeFile] = useState<File | null>(null);
  const [resumeBusy, setResumeBusy] = useState<boolean>(false);
  const [resumeError, setResumeError] = useState<string | null>(null);

  // Loading, error and empty are three separate outcomes here. A failed query
  // must never render as "you have no venue yet" and then offer a form that
  // would create a duplicate application. An empty state standing in for an
  // error is the most expensive failure mode on this project, because it looks
  // like correct behaviour and so survives review.
  useEffect(() => {
    let cancelled = false;

    async function load(): Promise<void> {
      const { data: { user } } = await supabase.auth.getUser();
      if (cancelled) return;

      if (!user) {
        setIsLoggedIn(false);
        setAuthChecked(true);
        return;
      }

      setIsLoggedIn(true);
      setUserId(user.id);
      setAuthEmail(user.email ?? null);
      setSuggestedName((user.user_metadata?.full_name as string | undefined) ?? '');

      const { data: profile, error: profileError } = await supabase
        .from('profiles_users')
        .select('role')
        .eq('id', user.id)
        .maybeSingle();
      if (cancelled) return;

      if (profileError) {
        setLoadError('We could not load your account. Please refresh and try again.');
        setAuthChecked(true);
        return;
      }

      setNeedsOnboarding(!profile);
      setUserRole(profile?.role ?? null);

      const { data: venueRows, error: venueError } = await supabase
        .from('profiles_venues')
        .select('id, name_of_venue, approval_status')
        .eq('user_id', user.id)
        .order('created_at', { ascending: true });
      if (cancelled) return;

      if (venueError) {
        setLoadError('We could not check whether you already have a venue application. Please refresh and try again.');
        setAuthChecked(true);
        return;
      }

      setVenues((venueRows ?? []) as VenueRow[]);

      // Prefill the contact person from the name given at onboarding. Only a
      // convenience, so a failure here is not worth blocking the page for.
      const { data: client } = await supabase
        .from('profiles_clients')
        .select('full_name')
        .eq('user_id', user.id)
        .maybeSingle();
      if (cancelled) return;

      if (client?.full_name) {
        setForm((prev) => ({ ...prev, contactPerson: client.full_name as string }));
      }

      setAuthChecked(true);
    }

    load();
    return () => { cancelled = true; };
  }, []);

  const townPicked = form.townLatitude !== null && form.townLongitude !== null;

  // profiles_venues has no UNIQUE on user_id, so the database would happily
  // accept a second application. Block it in the one place a person can make
  // one, rather than discovering duplicates in the review queue.
  const hasOpenApplication = venues.some(
    (v) => v.approval_status === 'draft'
        || v.approval_status === 'pending_approval'
        || v.approval_status === 'approved',
  );

  const draftVenue = venues.find((v) => v.approval_status === 'draft') ?? null;

  // Attach the certificate, then submit for review. Shared by a first
  // application and by resuming a saved draft so the two paths cannot drift.
  //
  // uploadToR2 posts to the upload-document Edge Function, which checks the
  // size against the bytes actually received, verifies the file by its magic
  // bytes rather than its declared MIME type, confirms from the JWT that the
  // caller owns this venue, writes to the private R2 bucket, records a row in
  // the documents table, and rolls the R2 object back if that write fails.
  // There is deliberately no fallback: a silent fake success on an identity
  // document is worse than a visible error, which is what this page did for
  // three months.
  async function attachAndSubmit(
    venueId: string,
    file: File,
  ): Promise<{ ok: true } | { ok: false; message: string }> {
    const upload = await uploadToR2({
      file,
      assetType: 'venue_document',
      venueId,
    });

    if (!upload.success) {
      return {
        ok: false,
        message: upload.error ?? 'The certificate could not be uploaded. Please try again.',
      };
    }

    const { error: statusError } = await supabase
      .from('profiles_venues')
      .update({ approval_status: 'pending_approval' })
      .eq('id', venueId);

    if (statusError) {
      return {
        ok: false,
        message: 'Your certificate was uploaded but the application was not submitted for review. Please try again.',
      };
    }

    return { ok: true };
  }

  async function handleSubmit(e: React.FormEvent): Promise<void> {
    e.preventDefault();
    setSubmitError(null);

    if (!userId) {
      setSubmitError('Your session has ended. Please sign in again.');
      return;
    }
    if (!townPicked) {
      setSubmitError('Please choose your town from the list. We use it to work out travel distances for artists.');
      return;
    }
    if (!form.brFile) {
      setSubmitError('Please attach a copy of your BR certificate.');
      return;
    }

    setSubmitting(true);

    // Created as draft, never straight to pending_approval: the review queue
    // should not hold an application whose certificate is not attached yet.
    const { data: inserted, error: insertError } = await supabase
      .from('profiles_venues')
      .insert({
        user_id: userId,
        name_of_venue: form.name.trim(),
        name_of_location: form.townLabel,
        registered_name: form.registeredName.trim(),
        br_number: form.brNumber.trim(),
        registered_address: form.registeredAddress.trim(),
        address_row_1: form.streetAddress.trim(),
        address_city: form.townLabel,
        address_country: 'Sri Lanka',
        latitude: form.townLatitude,
        longitude: form.townLongitude,
        contact_person: form.contactPerson.trim(),
        contact_email: authEmail,
        contact_phone: toE164(form.registeredPhone),
        contact_mobile: toE164(form.mobileNumber),
        approval_status: 'draft',
      })
      .select('id, name_of_venue, approval_status')
      .single();

    if (insertError || !inserted) {
      setSubmitting(false);
      setSubmitError(
        insertError?.message ?? 'We could not save your application. Please try again.',
      );
      return;
    }

    const draft = inserted as VenueRow;
    const result = await attachAndSubmit(draft.id, form.brFile);
    setSubmitting(false);

    if (!result.ok) {
      // The draft stays. Everything typed is saved and the page offers to
      // attach the certificate without filling the form in again. Deleting the
      // row instead would lose the lot and invite a duplicate application.
      setVenues((prev) => [...prev, draft]);
      setSubmitError(
        result.message + ' Your details have been saved — you can attach the certificate below without filling this in again.',
      );
      return;
    }

    setVenues((prev) => [...prev, { ...draft, approval_status: 'pending_approval' }]);
    setSubmitted(true);
  }

  async function handleResume(e: React.FormEvent): Promise<void> {
    e.preventDefault();
    setResumeError(null);

    if (!draftVenue) return;
    if (!resumeFile) {
      setResumeError('Please choose the file to upload.');
      return;
    }

    setResumeBusy(true);
    const result = await attachAndSubmit(draftVenue.id, resumeFile);
    setResumeBusy(false);

    if (!result.ok) {
      setResumeError(result.message);
      return;
    }

    setVenues((prev) =>
      prev.map((v) =>
        v.id === draftVenue.id ? { ...v, approval_status: 'pending_approval' } : v,
      ),
    );
    setResumeFile(null);
    setSubmitted(true);
  }

  // ── 1. Still checking ────────────────────────────────────────────────────
  if (!authChecked) {
    return (
      <div className="min-h-screen pt-24 pb-12 px-4 bg-brand-dark" id="venue-portal-loading">
        <div className="max-w-md mx-auto bg-brand-surface rounded-2xl border border-white/5 p-10 text-center">
          <div className="h-10 w-10 mx-auto mb-5 rounded-full border-2 border-white/10 border-t-brand-purple animate-spin" />
          <p className="text-gray-400">Checking your account…</p>
        </div>
      </div>
    );
  }

  // ── 2. A query failed ────────────────────────────────────────────────────
  if (loadError) {
    return (
      <div className="min-h-screen pt-24 pb-12 px-4 bg-brand-dark" id="venue-portal-error">
        <div className="max-w-md mx-auto bg-brand-surface rounded-2xl border border-white/5 p-10 text-center">
          <AlertCircle className="w-12 h-12 text-red-500 mx-auto mb-4" />
          <h2 className="text-xl font-bold text-white mb-2">Something went wrong</h2>
          <p className="text-gray-400 mb-6">{loadError}</p>
          <Button variant="outline" onClick={() => window.location.reload()}>
            Try again
          </Button>
        </div>
      </div>
    );
  }

  // ── 3. Not signed in ─────────────────────────────────────────────────────
  // Registering a venue is not a separate account. Sign in the way everyone
  // else does, then apply.
  if (!isLoggedIn) {
    return (
      <div className="min-h-screen pt-24 pb-12 px-4 bg-brand-dark" id="venue-portal-signin">
        <div className="max-w-md mx-auto bg-brand-surface rounded-2xl border border-white/5 p-10 text-center">
          <Building2 className="w-12 h-12 text-brand-purple mx-auto mb-4" />
          <h2 className="text-2xl font-bold text-white mb-2">List your venue</h2>
          <p className="text-gray-400 mb-8">
            Sign in first, then tell us about your venue. We will review your
            Business Registration and come back to you.
          </p>
          <Button size="lg" className="w-full" onClick={() => setShowSignIn(true)}>
            Sign in to continue
          </Button>
        </div>
        <SignInModal
          open={showSignIn}
          onClose={() => setShowSignIn(false)}
          reason="You need an account before you can register a venue."
        />
      </div>
    );
  }

  // ── 4. Signed in, but no profile yet ─────────────────────────────────────
  if (needsOnboarding && userId) {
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

  // ── 5. Signed in as someone who cannot register a venue ──────────────────
  if (userRole === 'talent' || userRole === 'admin') {
    return (
      <div className="min-h-screen pt-24 pb-12 px-4 bg-brand-dark" id="venue-portal-wrong-role">
        <div className="max-w-md mx-auto bg-brand-surface rounded-2xl border border-white/5 p-10 text-center">
          <AlertCircle className="w-12 h-12 text-amber-400 mx-auto mb-4" />
          <h2 className="text-xl font-bold text-white mb-2">
            This is not available on your account
          </h2>
          <p className="text-gray-400">
            Venues are registered from a client account. Yours is
            {userRole === 'talent' ? ' an artist account' : ' an admin account'}.
            Please get in touch if you need a venue registered.
          </p>
        </div>
      </div>
    );
  }

  // ── 6. An application already exists ─────────────────────────────────────
  if (submitted || hasOpenApplication) {
    return (
      <div className="min-h-screen pt-24 pb-12 px-4 bg-brand-dark" id="venue-portal-status">
        <motion.div
          initial={{ opacity: 0, y: 20 }}
          animate={{ opacity: 1, y: 0 }}
          className="max-w-xl mx-auto bg-brand-surface rounded-2xl border border-white/5 p-8 md:p-10"
        >
          <h2 className="text-2xl font-bold text-white mb-6 text-center">Your venue</h2>

          <ul className="space-y-4">
            {venues.map((v) => (
              <li
                key={v.id}
                className="flex items-start gap-4 rounded-xl border border-white/10 bg-brand-dark/50 p-5 text-left"
              >
                {v.approval_status === 'approved' && <CheckCircle className="w-6 h-6 text-brand-lime shrink-0" />}
                {v.approval_status === 'pending_approval' && <Clock className="w-6 h-6 text-amber-400 shrink-0" />}
                {v.approval_status === 'rejected' && <XCircle className="w-6 h-6 text-red-500 shrink-0" />}
                {v.approval_status === 'draft' && <Upload className="w-6 h-6 text-gray-400 shrink-0" />}
                <div>
                  <p className="font-bold text-white">{v.name_of_venue || 'Unnamed venue'}</p>
                  <p className="text-sm text-gray-400">
                    {v.approval_status === 'approved' && 'Approved. You can book artists for this venue.'}
                    {v.approval_status === 'pending_approval' && 'With us for review. We will be in touch.'}
                    {v.approval_status === 'rejected' && 'Not approved. Please get in touch and we will talk it through.'}
                    {v.approval_status === 'draft' && 'Saved, but not submitted — the BR certificate is still needed.'}
                  </p>
                </div>
              </li>
            ))}
          </ul>

          {draftVenue && (
            <form onSubmit={handleResume} className="mt-8 pt-8 border-t border-white/10 text-left">
              <h3 className="font-bold text-white mb-1">Attach your BR certificate</h3>
              <p className="text-sm text-gray-400 mb-4">
                Everything else you typed is saved. Add the certificate and we
                will start the review. JPG, PNG, WEBP or PDF, up to 2MB.
              </p>

              {resumeError && (
                <div className="mb-4 flex items-start gap-2 text-red-500 text-sm bg-red-500/10 border border-red-500/20 p-3 rounded-lg" role="alert">
                  <AlertCircle className="w-4 h-4 shrink-0 mt-0.5" />
                  <span>{resumeError}</span>
                </div>
              )}

              <label htmlFor="resume-br-upload" className="block text-sm font-medium text-gray-400 mb-1">
                BR certificate
              </label>
              <input
                id="resume-br-upload"
                type="file"
                accept="image/jpeg,image/png,image/webp,application/pdf"
                onChange={(e) => setResumeFile(e.target.files?.[0] ?? null)}
                className="w-full text-sm text-gray-400 mb-4 file:mr-4 file:rounded-full file:border-0 file:bg-brand-purple file:px-4 file:py-2 file:text-white file:font-bold"
              />

              <Button type="submit" className="w-full" disabled={resumeBusy}>
                {resumeBusy ? 'Uploading…' : 'Submit for review'}
              </Button>
            </form>
          )}
        </motion.div>
      </div>
    );
  }

  // ── 7. The application form ──────────────────────────────────────────────
  return (
    <div className="min-h-screen pt-24 pb-12 px-4 bg-brand-dark">
      <div className="max-w-4xl mx-auto">
        <motion.div
          initial={{ opacity: 0, y: 20 }}
          animate={{ opacity: 1, y: 0 }}
          className="bg-brand-surface rounded-2xl border border-white/5 overflow-hidden shadow-2xl"
        >
          <div className="p-6 md:p-10">
            <div className="text-center mb-10">
              <Building2 className="w-12 h-12 text-brand-purple mx-auto mb-4" />
              <h1 className="text-2xl md:text-3xl font-bold text-white mb-2">
                Register your venue
              </h1>
              <p className="text-gray-400 text-sm md:text-base">
                Signed in as {authEmail ?? 'your account'}. Tell us about the venue
                and attach your Business Registration certificate — we will review
                it and come back to you.
              </p>
            </div>

            <form onSubmit={handleSubmit} className="grid grid-cols-1 md:grid-cols-2 gap-8">

              <div className="space-y-5 text-left">
                <h2 className="text-lg font-semibold text-brand-purple flex items-center gap-2">
                  <Building2 className="w-5 h-5" /> The business
                </h2>

                <div>
                  <label htmlFor="venue-name" className="block text-sm font-medium text-gray-400 mb-1">
                    Name of venue
                    <InfoTooltip text="The trading name of your venue — the name your clients and guests know you by. This is what we show publicly on your venue profile." />
                  </label>
                  <input
                    id="venue-name"
                    type="text"
                    required
                    className="w-full bg-brand-dark border border-white/10 rounded-lg py-3 px-4 text-white focus:outline-hidden focus:border-brand-purple"
                    value={form.name}
                    onChange={(e) => setForm({ ...form, name: e.target.value })}
                  />
                </div>

                <div>
                  <label htmlFor="venue-registered-name" className="block text-sm font-medium text-gray-400 mb-1">
                    Registered name (as per BR)
                    <InfoTooltip text="The full legal name of your business exactly as it appears on your Business Registration certificate. It must match your official documents for us to complete verification, and it may differ from your trading name." />
                  </label>
                  <input
                    id="venue-registered-name"
                    type="text"
                    required
                    className="w-full bg-brand-dark border border-white/10 rounded-lg py-3 px-4 text-white focus:outline-hidden focus:border-brand-purple"
                    value={form.registeredName}
                    onChange={(e) => setForm({ ...form, registeredName: e.target.value })}
                  />
                </div>

                <div>
                  <label htmlFor="venue-br-number" className="block text-sm font-medium text-gray-400 mb-1">
                    BR number
                    <InfoTooltip text="Your Business Registration number as issued by the relevant authority. We use it to verify that your venue is a registered business." />
                  </label>
                  <input
                    id="venue-br-number"
                    type="text"
                    required
                    className="w-full bg-brand-dark border border-white/10 rounded-lg py-3 px-4 text-white focus:outline-hidden focus:border-brand-purple"
                    value={form.brNumber}
                    onChange={(e) => setForm({ ...form, brNumber: e.target.value })}
                  />
                </div>

                <div>
                  <label htmlFor="venue-br-upload" className="block text-sm font-medium text-gray-400 mb-1">
                    BR certificate
                    <InfoTooltip text="A clear, readable copy of your Business Registration certificate. It is stored privately, never shown on your public profile, and only our review team can open it." />
                  </label>
                  <input
                    id="venue-br-upload"
                    type="file"
                    required
                    accept="image/jpeg,image/png,image/webp,application/pdf"
                    onChange={(e) => setForm({ ...form, brFile: e.target.files?.[0] ?? null })}
                    className="w-full text-sm text-gray-400 file:mr-4 file:rounded-full file:border-0 file:bg-brand-purple file:px-4 file:py-2 file:text-white file:font-bold"
                  />
                  <p className="mt-2 text-xs text-gray-500">
                    JPG, PNG, WEBP or PDF, up to 2MB.
                  </p>
                </div>
              </div>

              <div className="space-y-5 text-left">
                <h2 className="text-lg font-semibold text-brand-purple flex items-center gap-2">
                  <MapPin className="w-5 h-5" /> Location and contact
                </h2>

                <div>
                  <label htmlFor="venue-registered-address" className="block text-sm font-medium text-gray-400 mb-1">
                    Registered address (as per BR)
                    <InfoTooltip text="The official address of your business as stated on your Business Registration certificate. This is often not the same as where the venue itself is, which is why we ask for both." />
                  </label>
                  <textarea
                    id="venue-registered-address"
                    required
                    className="w-full bg-brand-dark border border-white/10 rounded-lg py-3 px-4 text-white focus:outline-hidden focus:border-brand-purple h-20"
                    value={form.registeredAddress}
                    onChange={(e) => setForm({ ...form, registeredAddress: e.target.value })}
                  />
                </div>

                <div>
                  <label className="block text-sm font-medium text-gray-400 mb-1">
                    Town the venue is in
                    <InfoTooltip text="Choose your town from the list. Artists are paid for travel by the kilometre, so this is what we measure from — a town we cannot place would mean a wrong travel charge on every booking." />
                  </label>
                  <TownAutocomplete
                    value={form.townLabel}
                    townId={form.townId}
                    invalid={!!submitError && !townPicked}
                    onChange={(pick: TownPick | null, text: string) =>
                      setForm((prev) => ({
                        ...prev,
                        townLabel: text,
                        townId: pick ? pick.id : null,
                        townLatitude: pick ? pick.latitude : null,
                        townLongitude: pick ? pick.longitude : null,
                      }))
                    }
                  />
                </div>

                <div>
                  <label htmlFor="venue-street" className="block text-sm font-medium text-gray-400 mb-1">
                    Street address of the venue
                    <InfoTooltip text="The street address artists will use to find you on the night. Number, street and area — the town is already captured above." />
                  </label>
                  <input
                    id="venue-street"
                    type="text"
                    required
                    className="w-full bg-brand-dark border border-white/10 rounded-lg py-3 px-4 text-white focus:outline-hidden focus:border-brand-purple"
                    value={form.streetAddress}
                    onChange={(e) => setForm({ ...form, streetAddress: e.target.value })}
                  />
                </div>

                <div>
                  <label htmlFor="venue-contact-person" className="block text-sm font-medium text-gray-400 mb-1">
                    Contact person
                    <InfoTooltip text="Who an artist or our team should ask for about a booking. We have filled in your own name — change it if someone else handles bookings for the venue." />
                  </label>
                  <input
                    id="venue-contact-person"
                    type="text"
                    required
                    className="w-full bg-brand-dark border border-white/10 rounded-lg py-3 px-4 text-white focus:outline-hidden focus:border-brand-purple"
                    value={form.contactPerson}
                    onChange={(e) => setForm({ ...form, contactPerson: e.target.value })}
                  />
                </div>

                <div className="grid grid-cols-1 sm:grid-cols-2 gap-4">
                  <div>
                    <label htmlFor="venue-phone" className="block text-sm font-medium text-gray-400 mb-1">
                      Landline
                      <InfoTooltip text="The official phone number registered under your business. Used for formal communication and verification." />
                    </label>
                    <input
                      id="venue-phone"
                      type="tel"
                      required
                      placeholder="011 234 5678"
                      className="w-full bg-brand-dark border border-white/10 rounded-lg py-3 px-4 text-white focus:outline-hidden focus:border-brand-purple"
                      value={form.registeredPhone}
                      onChange={(e) => setForm({ ...form, registeredPhone: e.target.value })}
                    />
                  </div>
                  <div>
                    <label htmlFor="venue-mobile" className="block text-sm font-medium text-gray-400 mb-1">
                      Mobile
                      <InfoTooltip text="A mobile number for the person managing bookings, so an artist can reach the venue on the day of a performance." />
                    </label>
                    <input
                      id="venue-mobile"
                      type="tel"
                      required
                      placeholder="077 123 4567"
                      className="w-full bg-brand-dark border border-white/10 rounded-lg py-3 px-4 text-white focus:outline-hidden focus:border-brand-purple"
                      value={form.mobileNumber}
                      onChange={(e) => setForm({ ...form, mobileNumber: e.target.value })}
                    />
                  </div>
                </div>
              </div>

              {submitError && (
                <div
                  className="md:col-span-2 flex items-start gap-2 text-red-500 text-sm bg-red-500/10 border border-red-500/20 p-4 rounded-lg"
                  role="alert"
                  id="venue-application-error"
                >
                  <AlertCircle className="w-4 h-4 shrink-0 mt-0.5" />
                  <span>{submitError}</span>
                </div>
              )}

              <div className="md:col-span-2 pt-2">
                <Button type="submit" size="lg" className="w-full" disabled={submitting}>
                  {submitting ? 'Submitting…' : 'Submit for review'}
                </Button>
                <p className="mt-3 text-xs text-gray-500 text-center">
                  We will check your Business Registration and be in touch. You
                  can book artists for the venue once it has been approved.
                </p>
              </div>
            </form>
          </div>
        </motion.div>
      </div>
    </div>
  );
};
