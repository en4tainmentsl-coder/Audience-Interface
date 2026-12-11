-- Pending profile edits — enforcing D-033 point 4 at last.
--
-- The rule, settled 2026-09-21: editing an approved profile sends the edit to
-- review, and THE LAST APPROVED VERSION STAYS LIVE while it is reviewed.
-- Nothing enforced it. Verified live on production 2026-11-21: two gallery
-- images were added to an approved, public profile and neither the approval
-- status nor updated_at moved.
--
-- Why a separate table rather than demoting the live row. talent_select_public
-- requires approval_status = 'approved', so demoting a profile HIDES it rather
-- than reverting it. Holding the edit off the live row keeps the profile
-- approved throughout — which is the assumption D-033 itself closes on:
-- "an approved talent stays approved during review, so requiring approval
-- never removes a live profile on edit."
--
-- ONE ROW PER TALENT, enforced by the primary key. Praveen decided 2026-12-10
-- that a pending edit is frozen until reviewed: no queue, no stacking, and no
-- changes once submitted. The primary key IS that rule, so there is no
-- application logic to get wrong.
--
-- Which columns may appear as keys of `proposed` is deliberately NOT checked
-- here. The tier map is D-060 and it is enforced at apply time by
-- record_talent_edit_review, which raises on an unknown key rather than
-- silently dropping it. A CHECK here could not see that list.

create table public.talent_profile_edits (
  talent_id        uuid primary key
                     references public.profiles_talent(id) on delete cascade,

  -- Proposed values for review-tier columns, keyed by column name.
  proposed         jsonb       not null,

  -- Stamped by trigger, never taken from the caller. See the trigger comment.
  submitted_at     timestamptz not null default now(),

  status           text        not null default 'pending',
  rejection_reason public.talent_rejection_reason,
  rejection_note   text,

  constraint talent_profile_edits_status_check
    check (status in ('pending', 'rejected')),

  -- An object with at least one key. An empty edit is not a thing to review.
  constraint talent_profile_edits_proposed_shape
    check (jsonb_typeof(proposed) = 'object' and proposed <> '{}'::jsonb),

  -- A rejection carries its reason; a pending edit carries neither.
  constraint talent_profile_edits_rejection_shape
    check (
      (status = 'pending'  and rejection_reason is null and rejection_note is null)
      or
      (status = 'rejected' and rejection_reason is not null)
    )
);

comment on table public.talent_profile_edits is
  'One pending edit per talent, held off the live profile row until two reviewers approve it. D-060 says which columns may appear in proposed; D-033 point 4 is the rule this enforces.';

-- ── The pin ────────────────────────────────────────────────────────────────
-- submitted_at is the key each reviewer decision is recorded against: the
-- decisions table (its own migration) is unique on
-- (talent_id, approver_id, submitted_at). If the caller could choose it, a
-- talent could withdraw an edit that already carried one approval and insert a
-- replacement bearing the SAME submitted_at, inheriting a signature for
-- content that reviewer never saw. So it is stamped here.
--
-- status and the rejection columns are pinned for the same reason: an edit is
-- always born pending, whoever inserts it — including the service role, which
-- inserts avatar and cover changes from process-upload.
--
-- INSERT ONLY. record_talent_edit_review sets status and reason on UPDATE and
-- must not be fought by this trigger.
create or replace function public.pin_talent_profile_edit_on_insert()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  new.submitted_at     := now();
  new.status           := 'pending';
  new.rejection_reason := null;
  new.rejection_note   := null;
  return new;
end;
$$;

revoke all on function public.pin_talent_profile_edit_on_insert() from public;
revoke all on function public.pin_talent_profile_edit_on_insert() from anon;
revoke all on function public.pin_talent_profile_edit_on_insert() from authenticated;

create trigger a_pin_talent_profile_edit
  before insert on public.talent_profile_edits
  for each row execute function public.pin_talent_profile_edit_on_insert();

-- ── RLS ────────────────────────────────────────────────────────────────────
alter table public.talent_profile_edits enable row level security;
alter table public.talent_profile_edits force  row level security;

create policy service_role_full_access
  on public.talent_profile_edits
  for all to service_role
  using (true) with check (true);

-- The talent may see, submit and withdraw their own pending edit.
create policy talent_profile_edits_own_select
  on public.talent_profile_edits
  for select to authenticated
  using (exists (select 1 from public.profiles_talent t
                  where t.id = talent_profile_edits.talent_id
                    and t.user_id = auth.uid()));

create policy talent_profile_edits_own_insert
  on public.talent_profile_edits
  for insert to authenticated
  with check (exists (select 1 from public.profiles_talent t
                       where t.id = talent_profile_edits.talent_id
                         and t.user_id = auth.uid()));

create policy talent_profile_edits_own_delete
  on public.talent_profile_edits
  for delete to authenticated
  using (exists (select 1 from public.profiles_talent t
                  where t.id = talent_profile_edits.talent_id
                    and t.user_id = auth.uid()));

-- Reviewers read through role = 'admin', matching talent_approvals_admin_select.
create policy talent_profile_edits_admin_select
  on public.talent_profile_edits
  for select to authenticated
  using (exists (select 1 from public.profiles_users u
                  where u.id = auth.uid() and u.role = 'admin'));

-- NO UPDATE POLICY FOR authenticated, DELIBERATELY. "No changes to an edit
-- pending review" (Praveen 2026-12-10) is enforced by its absence. Withdraw
-- and resubmit is the path, and that is what the DELETE policy is for.

-- ── Grants ─────────────────────────────────────────────────────────────────
-- This project never opted into Supabase's strict default privileges, so anon
-- and authenticated are already granted everything by name. REVOKE FROM PUBLIC
-- would not touch that — name them. Same lesson as rate_config_at and
-- user_consents.
revoke all on public.talent_profile_edits from anon;
revoke all on public.talent_profile_edits from authenticated;

-- No UPDATE grant: a second layer under the missing UPDATE policy, so the
-- freeze survives someone adding a policy later without thinking it through.
grant select, insert, delete on public.talent_profile_edits to authenticated;

-- Directus (nocobase_admin) holds all four privileges on every table in public
-- through default privileges, and it has BYPASSRLS, so RLS does not constrain
-- it. The column-scope trigger that protects the profile tables is not on this
-- one. Left alone, a Directus user could edit `proposed` after a reviewer had
-- signed it, or mark an edit rejected without going through the function that
-- records who decided. The panel only needs to READ this table; decisions go
-- through review-talent-edit with the reviewer's own session.
revoke insert, update, delete on public.talent_profile_edits from nocobase_admin;