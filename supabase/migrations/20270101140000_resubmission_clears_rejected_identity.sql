-- A resubmitted profile goes back to an identity that is awaiting review.
--
-- Rejecting for documents_unclear or identity_mismatch sets kyc_status to
-- 'rejected', and nothing ever moved it on. Found 2027-01-01 by rejecting and
-- resubmitting a test performer: with a new NIC photo saved and the profile back
-- under review, the performer and the reviewers still saw REJECTED.
--
-- upload-document and submit-nic clear it when the performer replaces a document
-- (same change, Talent_Interface). This covers every other way back into review:
-- an identity_mismatch fixed by correcting the name or date of birth, and
-- "Send back for review" in Directus.
--
-- SECURITY DEFINER because a talent session, which is what submits a profile, has
-- no UPDATE policy on talent_identity. It moves one status one way and nothing
-- else. AFTER, so a submission refused by the completeness gate changes nothing.

create or replace function public.reopen_rejected_identity_on_submit()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  update public.talent_identity ti
     set kyc_status = 'submitted'
   where ti.talent_id = new.id
     and ti.kyc_status = 'rejected';
  return null;
end;
$$;

revoke all on function public.reopen_rejected_identity_on_submit() from public, anon, authenticated;

drop trigger if exists zz_reopen_rejected_identity on public.profiles_talent;
create trigger zz_reopen_rejected_identity
  after update on public.profiles_talent
  for each row
  when (new.approval_status = 'pending_approval'
        and old.approval_status is distinct from new.approval_status)
  execute function public.reopen_rejected_identity_on_submit();

-- Profiles already back under review.
update public.talent_identity ti
   set kyc_status = 'submitted'
  from public.profiles_talent t
 where t.id = ti.talent_id
   and t.approval_status = 'pending_approval'
   and ti.kyc_status = 'rejected';
