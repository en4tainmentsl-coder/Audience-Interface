# Behavioural tests

SQL scripts that prove a migration's *behaviour*, not its shape. Reading a
policy or a trigger definition tells you what it says; these tell you what it
does. They exist because this project has no JavaScript test runner, so they
are the only executable regression tests it has.

## How to run one

Paste it into the Supabase SQL editor and run it. Each script:

- runs inside a single implicit transaction and **always rolls back**, because
  it ends by raising an exception deliberately. Nothing it writes persists.
- carries its results out through that exception message, which is why a
  successful run reports `ERROR: P0001: RESULTS` followed by one line per case.
  **`P0001 RESULTS` is a pass, not a failure.** Read the lines under it.
- resolves its own fixtures from live data rather than hardcoding row ids, and
  says so if the data it needs is not there.
- **Copy from the editor tab, not from `cat` output.** These files are long and
the last line is always `end $$;`. Copying from a terminal risks losing it to
the shell prompt, and the error you get back — `unterminated dollar-quoted
string` — points at the top of the file rather than the missing end.

## Why not `supabase/tests/`

That path is reserved by the Supabase CLI for pgTAP, and `supabase test db`
would try to execute these and report the deliberate `RAISE` as a failure.
`supabase/drift/` was the existing precedent for SQL that is not a migration.

## Rules that make these trustworthy

- **Every expected rejection asserts its `SQLSTATE` explicitly.** A handler that
  catches any error produces false passes: a foreign-key violation and a check
  violation are indistinguishable otherwise.
- **An expected-rejection case must trigger the thing it claims to test.** An
  insert using another talent's id is refused by the RLS policy with `42501`
  before any CHECK can fire, so a case meaning to test a CHECK must use the
  session's own id.
- **Test RLS as a real role.** `execute_sql` and the SQL editor run as
  `postgres` with `BYPASSRLS`, so policy bugs are invisible unless the script
  does `set local role authenticated` with a `request.jwt.claims` setting.
- **Results accumulate in a text variable, not a temp table.** A switched role
  has no privileges on a temp table the session owner created.
A new file created in the editor usually has no trailing newline. Add one before committing, or `cat` will run the final `end $$;` into the shell prompt and Postgres will report `42601: unterminated dollar-quoted string`.
