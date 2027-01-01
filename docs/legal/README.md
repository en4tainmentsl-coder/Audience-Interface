# Legal documents

The public-facing legal documents for Clients and Venues, on the website.

The Talent documents moved to
[`Talent_Interface/docs/legal/`](https://github.com/en4tainmentsl-coder/Talent_Interface/tree/main/docs/legal)
on 2026-12-06 — each set now lives in the repo whose behaviour it describes, so
a change to that behaviour and the document describing it can ride in one PR.
Their history before that date is in this repo.

**Nothing in this folder is published.** See Status below.

## The files

| File | Audience | Surface |
|---|---|---|
| [`client-venue-privacy-policy.md`](./client-venue-privacy-policy.md) | Clients and Venues | www.en4tainment.com |
| [`client-venue-cookie-policy.md`](./client-venue-cookie-policy.md) | Clients and Venues | www.en4tainment.com |
| [`client-venue-terms.md`](./client-venue-terms.md) | Clients and Venues | www.en4tainment.com |

All three are `PDPA_Revised` drafts, converted 2026-11-01. The earlier `.txt`
originals are deliberately **not** here. Keeping both versions is how the
Talent calendar disclosure was silently dropped during the last revision — two
sources, one of them stale, and nothing to say which was current.

There is no Talent cookie policy. En410 is a PWA using local storage rather
than cookies; that is covered in the Talent privacy policy instead.

---

## ⚠️ Changes that must be made in BOTH repos

These sections say the same thing here and in the Talent documents. Changing
one and not the other is how the calendar disclosure was lost once already.
**When you change any of these, open a PR in both repos in the same sitting.**

| What changes | Here | Twin in Talent_Interface |
|---|---|---|
| Controller identity — registered name, number, address, and the `[REGISTERED ADDRESS]` / `[REGISTRATION NUMBER]` / `[CITY]` placeholders | all three files | `talent-privacy-policy.md`, `talent-terms.md` |
| Sub-processor list | `client-venue-privacy-policy.md` | `talent-privacy-policy.md` §6.2 |
| Cross-border transfer basis (Supabase Mumbai, Cloudinary, Cloudflare EU, RackNerd USA) | `client-venue-privacy-policy.md` | `talent-privacy-policy.md` §7 |
| Retention periods, including the cron-job figures | `client-venue-privacy-policy.md` | `talent-privacy-policy.md` §8 |
| Security claims | `client-venue-privacy-policy.md` | `talent-privacy-policy.md` §9 |
| Rights procedure and the right to complain to the Authority | `client-venue-privacy-policy.md` | `talent-privacy-policy.md` §10 |
| Contact addresses (`privacy@`, `info@`) and response times | `client-venue-privacy-policy.md` | `talent-privacy-policy.md` §15 |
| Changes-to-policy and re-consent mechanism | `client-venue-privacy-policy.md` | `talent-privacy-policy.md` §14 |

Client/Venue-only, with no twin: cookies and the cookie banner, venue Business
Registration documents, and the client payment path.

## Status

**Draft. Not published. Not lawyer-reviewed.**

Verified live 2026-10-19 and still true: there is no privacy policy in either
repo and the domain is not indexed. If a policy is hosted anywhere it is
outside these repos.

Lawyer review before publication was settled 2026-09-20. Professional
trilingual translation comes after the English is final — do not commission it
before then.

### Why publishing is blocked, and what it blocks in turn

Publishing is not just a compliance chore. It sits on the critical path for
two separate things:

- **Google OAuth verification** (`6hh4WRMmQchrv9g5`). The consent screen is
  stuck in Testing mode because no privacy policy URL exists. Testing caps the
  app at **100 users over its lifetime** — not concurrent — so every test
  sign-in permanently burns a slot. That in turn blocks the whole Google
  Calendar sync group (`6hh269xcJCQvh3H5` and its five subtasks).
- **PDPA compliance** generally, and the `privacy@` mailbox the policy must
  name (`6hcq3VPRxr59mvjX`), which needs a real owner because the 21-working-day
  response clock starts when mail lands there.

Tracked in `6hXQ3qjxFh98chW5`.

## How to change these files

The rules in [`../README.md`](../README.md) apply here in full. Two matter most:

**Rule 2 — register changes ride with the code PR that implements them.** If a
PR changes behaviour a document describes, the document changes in the same
PR. This is the entire reason these files are in the repo. A document that
describes last month's system is a liability, not a record.

**Rule 4 — a claim about live behaviour carries the date it was verified.**
Especially security claims. One of the inaccuracies below is a security claim
that outran reality by weeks.

Two rules specific to this folder:

**Never publish around a known inaccuracy.** Fix it or remove the claim.
A policy that describes a feature you do not have is worse than silence —
silence is an omission, a false claim is a misrepresentation.

**Keep the status banner at the top of each file** until that document is
published. It is the only thing standing between a draft and someone pasting
it onto a live page.

**No HTML comments in these documents.** `react-markdown` does not render raw
HTML and does not drop it either — it passes it through as text, so a comment
is printed on the page. A `<!-- STATUS BANNER -->` marker did exactly that at
`/agreement` on 2026-12-06. The visible blockquote banner is the marker.

## Known inaccuracies

**Talent-document items moved** to
[`Talent_Interface/docs/legal/README.md`](https://github.com/en4tainmentsl-coder/Talent_Interface/tree/main/docs/legal)
on 2026-12-06 — sub-ratings, the RackNerd naming, retention figures and the
48-hour timing rule all have a Talent twin and are tracked there too. Items
below apply to the Client/Venue documents.

Found in the audit of 2026-10-19. Items marked **[VERIFIED LIVE]** were
queried against the database, not inferred. **These must be resolved before
publication.**

### 1. ~~The calendar disclosure is in the wrong document~~ — RESOLVED 2026-12-06

**Resolved.** The four calendar statements are out of
`client-venue-privacy-policy.md` — clients and venues have no calendar
integration, `SignInModal.tsx` requests no scopes, and there is no calendar
code in Audience-Interface at all, so all four described something that does
not exist for that audience. A new section 3.7 in `talent-privacy-policy.md`
now carries the disclosure, with supporting changes to sections 4, 5, 6.2
and 8.

⚠️ **This item's own instruction was wrong, and following it would have put a
false claim into a privacy policy.** It said the replacement text must be
written against the **import-on-demand** design (`6hpJg4VVQmqGpHgX`), "not the
old passive 7-day read". Verified live 2026-12-06 against `Talent_Interface`
`main`: import-on-demand **is not built**. The passive read is what exists —
`CalendarPreview.tsx` fetches the Talent's primary calendar automatically from
a `useEffect` on mount, and `Dashboard.tsx` renders it at `/`, the landing
route after sign-in. So the app reads their diary on every sign-in, and the
text had to describe that.

Settled by Praveen 2026-12-06: keep the automatic read, disclose it in full,
and widen it from 7 days to **one month**, with the Talent able to switch
their *view* between 7 days and the month. The month is fetched once and both
views filter from it in the browser, so the disclosure is a single read, not a
conditional one. Shipped in `Talent_Interface` (`feat/calendar-month-view`).

The disclosure's load-bearing claim is that calendar contents never reach
En4tainment's servers: `CalendarPreview.tsx` calls `googleapis.com` directly
from the client and holds the result in component state, and nothing writes it
to Supabase. **If anything ever caches those events server-side, section 3.7
becomes false.**

Still open and NOT resolved by this: En410 requests
`https://www.googleapis.com/auth/calendar.events` at sign-in
(`src/App.tsx:248`), which is a sensitive scope. While the Google project is in
Testing that means only allow-listed test users can sign in to En410 at all,
capped at 100, with authorisations expiring 7 days after consent. Audience is
unaffected — it requests no scopes. See `6hh4WRMmQchrv9g5`.

### 2. Review sub-ratings — moved

Talent-only, and resolved 2026-12-06 in
[`Talent_Interface/docs/legal/README.md`](https://github.com/en4tainmentsl-coder/Talent_Interface/tree/main/docs/legal).
The Client/Venue documents never carried the claim.

**Praveen 2026-10-19: delete the claim. Do not build the feature.**

### 3. "RLS is enforced on every database table" was false when written

The claim appeared while `talent_favourites` carried `rh_select_public` —
SELECT to `public` USING `true`, exposing `user_id` and client `notes` to
anyone with the anon key.

**Fixed 2026-10-20** by migration `20261020175354`, so the claim is now true.
It is listed here as a standing warning rather than an open item: a security
claim was published-ready for weeks while being false. Re-verify every security
sentence in these documents against live state before publication, and date the
verification.

### 4. The payment processor is named wrong in all five documents

~~Every draft names **Payable.lk**.~~ **RESOLVED 2026-11-29.** The processor is PayHere (Praveen 2026-10-19). It is now named ONCE per privacy policy, in the sub-processor list, and every other reference reads "our payment processor"; the terms and the cookie policy do not name it at all. Reasoning: PDPA Schedule V 1(g) requires disclosure of "recipients or third parties with whom such personal data may be shared" and, unlike GDPR, offers no "categories of recipients" alternative - so the privacy policies name it. The terms carry no such requirement. Naming it in one place per policy means the next processor change is two edits, not eleven across four documents.

`client_payment_methods` stores a generic `gateway_token`, so the schema never
contradicted either name — nothing would have caught this but reading.

### 5. ~~Sub-processors that are built and disclosed nowhere~~ — PARTLY RESOLVED 2026-12-06

Resend was already named. **RackNerd LLC is now named**, with the agreed
wording and no product name, version, hostname, IP or file path, and appears
in the cross-border section as United States.

**No encryption claim was written about the backups.** R2 encrypts stored
objects at rest with AES-256 — confirmed from Cloudflare's documentation on
2026-12-06 — but the dump is produced on the VPS before upload, and nobody has
checked whether that local file persists, or persists unencrypted. Check the
VPS side before any such sentence is added. Item 3 above is already one
security claim that outran reality.

**Still undisclosed, still open:** `talent_profile_view`, `subscriptions`,
`talent_contact`, `sensitive_asset_access_log`, `client_approvals`,
`revenue_ledger`, and the `towns` location model.

### 6. ~~Retention periods are vague where real figures exist~~ — RESOLVED 2026-12-06

**[VERIFIED LIVE 2026-12-06]** against `cron.job` and the function bodies, not
from recollection:

| Job | Schedule (UTC) | Effect |
|---|---|---|
| `expire-quote-requests` | hourly at :05 | sets `open` → `expired`. **Deletes nothing** |
| `purge-contact-submissions` | daily 19:30 | deletes `contact_submissions` after **6 months** |
| `purge-email-deliveries` | daily 19:45 | deletes `email_deliveries` after **12 months** |
| `prune-cron-history` | daily 20:00 | deletes `cron.job_run_details` after **30 days** |

All four are active. The real figures are now in the retention sections of
both privacy policies.

Also verified the same day: `email_deliveries` has no `opened_at` or
`clicked_at` column, so the statement that opens and clicks are not recorded
is true by construction rather than by policy.

### 7. ~~Timing rules in the T&Cs do not match the system~~ — RESOLVED 2026-12-06

The 48-hour cancellation notice described nothing. Cancellation is **flat, not
tiered by notice period** (settled 2026-10-25): a Client or Venue who cancels
receives 80% of the performance charges back whenever they cancel, and a
Talent cancellation gives the Client a full refund with REAP Holdings bearing
the payment processing fee. No 48-hour rule exists anywhere, and
`cancel-booking` is unbuilt.

Item 12 now states the 0.80 identity in the form settled for the T&Cs, rather
than the itemised formula.

**Also fixed:** items 11 and 12 both referred to the "Artist Performance
Agreement", which was deleted on 2026-12-06 when `ARTIST_AGREEMENT` was
retired. Both references now point to the Quote and the generated contract.

The 120-hour minimum lead time enforced by `set_request_responds_by` is a
*quote request* rule, not a cancellation rule. The README previously ran the
two together. They are unrelated.

### 8. ~~Commission is described as a deduction, not a markup~~ — RESOLVED 2026-11-29

**Resolved.** The client-side wording was corrected and the term renamed to "En4tainment Service Fee" across both document sets; see the 29 November change log entries in each. Original note kept below for context.

The drafts describe Commission as a percentage "retained from the gross
booking amount". The money model settled since then is a two-sided
commission — see D-003 and D-008 in [`../decisions.md`](../decisions.md).
Reconcile the wording with what the system now charges.

## Still to add before publication

Beyond fixing the above:

- The full **Schedule V** disclosure list in the privacy policies: controller
  identity, purposes, lawful bases, withdrawal mechanism, recipients,
  cross-border basis, retention per s.9, Part II rights procedure, right to
  complain to the Authority, whether provision is a statutory or contractual
  requirement and the consequences of not providing, and automated
  decision-making.
- A **cookie consent mechanism**, not just a cookie policy. The document
  describes a banner that does not exist.
- The **self-billing authority** for En4 to raise invoices in the Talent's
  name.
- The **abandoned-signup 7-day purge** disclosure.
- Band-member **name and likeness consent** (a V2 feature, but the clause can
  land now).
- Placeholders throughout: `[REGISTERED ADDRESS]`, `[REGISTRATION NUMBER]`,
  `[CITY]`, `[DATE]`. None can be filled from the repo.

---

## Provenance

All three documents were converted from their `PDPA_Revised` .docx sources on
2026-11-01, superseding the earlier `.txt` originals:

| File | Converted from |
|---|---|
| `client-venue-privacy-policy.md` | `Web_Venue_Privacy_Policy_PDPA_Revised.docx` |
| `client-venue-terms.md` | `Web_Venue_Terms_and_Conditions_PDPA_Revised.docx` |
| `client-venue-cookie-policy.md` | `Web_Venue_Cookie_Policy_PDPA_Revised.docx` |

The `.txt` originals are deliberately **not** in the repo. Keeping both
versions is how the calendar disclosure was silently lost during the last
revision — two sources, one of them stale, and nothing to say which was
current.

Each document carries a change log recording the PDPA alignment revision made
before conversion. Changes after 2026-11-01 are in git history.

The Talent documents moved to Talent_Interface on 2026-12-06; their history up
to that date is in this repo.

This section used to sit at the foot of each document. On the Talent side that
meant `/agreement` rendered engineering notes to Artists, which is what prompted
moving it. The Client/Venue documents are not yet served anywhere, so this is a
pre-emptive fix rather than a live one.