-- Correct the grants on user_consents.
--
-- The table was created expecting Supabase's strict default privileges, which
-- this project never opted into (6hQXWh7WcMJxf9jX). The permissive default had
-- already granted INSERT, SELECT, UPDATE, DELETE, TRUNCATE, REFERENCES and
-- TRIGGER to anon and authenticated, so the GRANT SELECT in the creating
-- migration was redundant and nothing was taken away.
--
-- RLS refuses the write paths, since no INSERT, UPDATE or DELETE policy exists
-- for those roles. TRUNCATE is the exception: row-level security does not apply
-- to TRUNCATE, so the privilege stands on its own. On a table whose entire
-- purpose is to be evidence, a truncate privilege held by anon is wrong even if
-- nothing can currently reach it.
--
-- Same lesson as rate_config_at: REVOKE FROM PUBLIC does not remove what is
-- granted to anon and authenticated BY NAME. Name them.

revoke all on public.user_consents from anon;
revoke all on public.user_consents from authenticated;

-- A user may read their own consent history; RLS narrows that to their rows.
grant select on public.user_consents to authenticated;