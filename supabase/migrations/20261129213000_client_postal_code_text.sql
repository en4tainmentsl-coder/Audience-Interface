-- profiles_clients.address_postal_code is smallint, which caps at 32767.
--
-- Sri Lankan postal codes run well past that — Jaffna 40000, Badulla 90000 —
-- so those inserts fail outright with a numeric overflow. Codes also carry
-- meaningful leading zeros: Colombo 00100 stores as 100 and comes back wrong.
--
-- profiles_venues.address_postal_code is already text, so this brings the two
-- address-bearing profile tables into agreement rather than inventing a shape.
--
-- Safe: 2 rows in profiles_clients, both with a null postal code, and the
-- column is referenced nowhere in the frontend of either repo. Nothing to
-- convert and nothing to lose.
--
-- Left nullable with no default, matching the column as it stands.
-- profiles_venues uses NOT NULL DEFAULT '' — deliberately not copied here, as
-- an empty string is not a postal code; that pattern is itself under review.

alter table public.profiles_clients
  alter column address_postal_code type text
  using address_postal_code::text;

comment on column public.profiles_clients.address_postal_code is
  'Postal code as text. Sri Lankan codes exceed the smallint ceiling of 32767 (Jaffna 40000, Badulla 90000) and carry meaningful leading zeros (Colombo 00100), so a numeric type cannot hold them correctly.';
