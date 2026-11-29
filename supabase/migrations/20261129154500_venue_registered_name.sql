-- The BR certificate carries three identifiers: registered name, BR number and
-- registered address. 20261129153000 added the last two and missed the first.
--
-- Until now the signup form's "Registered Name (as per BR)" field — the legal
-- entity name — was written to contact_person, which is meant for a human. The
-- form collected no actual contact person, so an approved venue would have had
-- a company in the contact field and no one to telephone. contact_person is now
-- prefilled from profiles_clients.full_name and stays editable, because a
-- venue's booking contact is often a manager rather than the owner who applied.

alter table public.profiles_venues
  add column if not exists registered_name text not null default '';

comment on column public.profiles_venues.registered_name is
  'Legal entity name exactly as printed on the BR certificate. Distinct from name_of_venue, which is the public trading name. Declared by the venue; Directus cannot edit it.';

comment on column public.profiles_venues.contact_person is
  'A human to contact about bookings. Prefilled from profiles_clients.full_name at application time and editable by the venue — never the legal entity name, which is registered_name.';
