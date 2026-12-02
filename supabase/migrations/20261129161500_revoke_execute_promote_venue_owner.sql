-- promote_venue_owner_on_approval (20261129153000) came up carrying the default
-- PUBLIC EXECUTE grant that CREATE FUNCTION hands out — exactly what
-- 20261019023840 warned would keep happening to trigger functions created by
-- later migrations, since a migration only runs at its own timestamp position.
--
-- It is SECURITY DEFINER, and its ACL on the live database read:
--   =X/postgres | postgres=X/postgres | anon=X/postgres | authenticated=X/postgres
-- a grant to PUBLIC, anon and authenticated. enforce_venue_trust_fields on the
-- same table reads postgres=X/postgres | service_role=X/postgres, which is the
-- shape every trigger function here is meant to have.
--
-- Safe: EXECUTE is checked when a trigger is CREATED, not when it fires, so
-- revoking does not disable or break the attached trigger.
-- Idempotent: revoking an absent grant is a no-op.

revoke execute on function public.promote_venue_owner_on_approval()
  from public, anon, authenticated;

-- Post-condition, matching 20261019023840: fail the migration rather than let a
-- rebuilt database come up quietly wrong. NULL proacl counts as exposed — it
-- means default privileges, which include PUBLIC. The test unnests and looks
-- for an element beginning with '=' (empty grantee) rather than pattern
-- matching, which would also match 'postgres=X/postgres'.
DO $$
DECLARE
  n_exposed int;
BEGIN
  SELECT count(*) INTO n_exposed
  FROM pg_proc p
  JOIN pg_namespace n ON n.oid = p.pronamespace
  WHERE n.nspname = 'public'
    AND p.prorettype = 'trigger'::regtype
    AND (
      p.proacl IS NULL
      OR EXISTS (
        SELECT 1 FROM unnest(p.proacl::text[]) a
        WHERE a LIKE '=%' OR split_part(a, '=', 1) IN ('anon', 'authenticated')
      )
    );

  IF n_exposed > 0 THEN
    RAISE EXCEPTION
      'REVOKE incomplete: % trigger function(s) in public still executable by PUBLIC, anon or authenticated',
      n_exposed;
  END IF;
END
$$;
