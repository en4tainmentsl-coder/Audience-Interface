-- Records that a user accepted a specific version of a specific legal
-- document. PDPA Schedule III(a) requires the controller to be able to
-- DEMONSTRATE that consent was given; nothing in the database could do that
-- before this table existed.
--
-- One row per document per version, not one row per signup event. A user who
-- accepted v1.0 of the terms and later v1.1 has two rows, and the history of
-- what they agreed to and when is intact. Settled by Praveen 2026-12-06.
--
-- The document text itself is NOT stored here. The documents live in the repo
-- (settled 2026-08-27), so git history is the immutable record of what each
-- version said. This table records which version, not what it contained.

create type public.consent_document as enum (
  'talent_privacy_policy',
  'talent_terms',
  'client_venue_privacy_policy',
  'client_venue_terms',
  'client_venue_cookie_policy'
);

create table public.user_consents (
  id               uuid primary key default gen_random_uuid(),
  user_id          uuid not null references auth.users(id) on delete cascade,
  document         public.consent_document not null,
  -- Semantic, e.g. v1.0. A minor bump is a clarification; a major bump is a
  -- material change and forces re-consent.
  document_version text not null,
  accepted_at      timestamptz not null default now(),
  -- Captured server-side by the record-consent Edge Function from the request
  -- headers. Never supplied by the client: evidence the client controls is not
  -- evidence. Matches contact_submissions.submitter_ip, which is also inet.
  ip_address       inet,
  user_agent       text,

  constraint user_consents_version_format
    check (document_version ~ '^v[0-9]+\.[0-9]+$'),
  -- Accepting the same version twice is a no-op, not a second fact.
  constraint user_consents_one_per_version
    unique (user_id, document, document_version)
);

comment on table public.user_consents is
  'Evidence of consent per user, per document, per version. Append-only: '
  'updates are blocked by a trigger. Deletes are permitted so that account '
  'erasure cascades.';

-- "Which version is this user currently on, per document" is the query the
-- re-consent gate runs on every sign-in.
create index user_consents_latest_idx
  on public.user_consents (user_id, document, accepted_at desc);

alter table public.user_consents enable row level security;
alter table public.user_consents force row level security;

-- A user may read their own consent history — they are entitled to know what
-- they agreed to. Nobody writes through PostgREST: inserts come from the
-- Edge Function as service_role, so the IP and user agent cannot be forged.
create policy user_consents_own_read
  on public.user_consents
  for select
  to authenticated
  using (auth.uid() = user_id);

create policy service_role_full_access
  on public.user_consents
  for all
  to service_role
  using (true)
  with check (true);

-- Append-only. A consent record that can be edited after the fact is not
-- evidence of anything. DELETE is deliberately NOT blocked, so that deleting
-- an auth.users row cascades — once a person is erased, the record naming
-- them has no subject left to prove consent for.
create or replace function public.user_consents_no_update()
returns trigger
language plpgsql
security invoker
set search_path = ''
as $$
begin
  raise exception 'user_consents is append-only; a consent record cannot be changed.'
    using errcode = '23514';
end;
$$;

create trigger user_consents_no_update
  before update on public.user_consents
  for each row execute function public.user_consents_no_update();

revoke all on function public.user_consents_no_update() from public;
revoke all on function public.user_consents_no_update() from anon;
revoke all on function public.user_consents_no_update() from authenticated;

-- Supabase enforces strict default privileges on new tables since 30 Oct 2026,
-- so grants must be explicit. anon gets nothing.
grant select on public.user_consents to authenticated;
grant all    on public.user_consents to service_role;