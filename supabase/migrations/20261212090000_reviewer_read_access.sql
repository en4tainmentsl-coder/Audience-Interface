-- A named reviewer can read what they are being asked to review.
--
-- THE GAP. After Task 5, talent_media_public_read requires approved_at IS NOT
-- NULL and talent_media_manage_own requires ownership. A reviewer is neither,
-- so a pending image was invisible to the only person whose job is to look at
-- it. profiles_talent has the same shape: talent_select_public requires
-- is_public AND approved, so an approved-but-paused profile would show the
-- review panel a diff with no "before" side.
--
-- THE PREDICATE: named reviewer, not role = 'admin'. D-059 makes that
-- distinction deliberately -- record_talent_review_as refuses an admin who is
-- not a named reviewer. talent_profile_edits_admin_select currently keys on
-- role = 'admin', which lets admin@en4tainment.com read pending edits while
-- being unable to decide them. That is exposure with no purpose, so it is
-- re-keyed here and the whole review surface now agrees on who a reviewer is.
--
-- Through a SECURITY DEFINER helper rather than an inline subquery: a policy
-- expression runs as the caller, so a direct read of public.reviewers would
-- depend on that table's own RLS and fail closed in a way nothing would
-- explain.

create or replace function public.is_named_reviewer()
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (
    select 1 from public.reviewers r
     where r.user_id = auth.uid()
       and r.revoked_at is null
  );
$$;

comment on function public.is_named_reviewer() is
  'True when the caller is an unrevoked row in public.reviewers. For RLS on the review surface. Named reviewer is not the same as profiles_users.role = admin (D-059).';

revoke all on function public.is_named_reviewer() from public;
revoke all on function public.is_named_reviewer() from anon;
grant execute on function public.is_named_reviewer() to authenticated;

-- ── Pending images ────────────────────────────────────────────────────────
-- Read only. A reviewer never writes talent_media; approval goes through
-- record_talent_edit_review under the service role.
create policy talent_media_reviewer_read
  on public.talent_media
  for select to authenticated
  using (public.is_named_reviewer());

-- ── The profile behind the edit ───────────────────────────────────────────
-- So the panel can show what each changed field is changing FROM.
create policy talent_profile_reviewer_read
  on public.profiles_talent
  for select to authenticated
  using (public.is_named_reviewer());

-- ── The edits themselves ──────────────────────────────────────────────────
-- Re-keyed from role = 'admin' to named reviewer, per the header above.
drop policy talent_profile_edits_admin_select on public.talent_profile_edits;

create policy talent_profile_edits_reviewer_select
  on public.talent_profile_edits
  for select to authenticated
  using (public.is_named_reviewer());