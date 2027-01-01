-- Behavioural test: nothing changes under review, and photo access.
-- Migration: 20270101040000_freeze_profile_under_review_and_photo_access.sql
--
-- Sixteen cases, one transaction, always rolled back. A successful run reports
-- ERROR: P0001: RESULTS followed by sixteen PASS lines.
--
-- Needs one approved, public talent, and one other talent with a NIC on file
-- and at least one gallery photo. The second one's status is set here, inside
-- the transaction, so it does not matter what it is today.

do $$
declare
  a_id uuid;
  b_id uuid; b_user uuid; b_photo text;
  m_a uuid; m_b uuid;
  out_text text := E'\n';
  v_n integer; v_txt text;
begin
  select t.id into a_id from public.profiles_talent t
   where t.approval_status = 'approved' and t.is_public
     and exists (select 1 from public.talent_media m
                  where m.talent_id = t.id and m.approved_at is not null)
   order by t.created_at limit 1;

  select t.id, t.user_id, t.profile_photo_public_id into b_id, b_user, b_photo
    from public.profiles_talent t
    join public.talent_identity ti on ti.talent_id = t.id
   where t.id is distinct from a_id and ti.nic_hash is not null
     and exists (select 1 from public.talent_media m where m.talent_id = t.id)
   order by t.created_at limit 1;

  if a_id is null or b_id is null then
    raise exception 'RESULTS skipped: needs one public approved talent and one other with a NIC and a gallery photo.';
  end if;

  select id into m_a from public.talent_media
   where talent_id = a_id and approved_at is not null limit 1;
  select id into m_b from public.talent_media where talent_id = b_id limit 1;

  perform set_config('en4.admin_override', 'on', true);
  update public.talent_media set approved_at = now() where id = m_b;
  update public.profiles_talent
     set approval_status = 'pending_approval', is_public = false where id = b_id;
  perform set_config('en4.admin_override', '', true);

  -- ── Under review, as the talent ──────────────────────────────────────────
  execute format('set local request.jwt.claims = %L',
    json_build_object('sub', b_user, 'role', 'authenticated')::text);
  set local role authenticated;

  begin
    update public.profiles_talent set bio = 'changed between approvals' where id = b_id;
    out_text := out_text || '1 bio_under_review_refused: FAIL (accepted)' || E'\n';
  exception when insufficient_privilege then
    out_text := out_text || '1 bio_under_review_refused: PASS ' || sqlstate || E'\n';
  end;

  begin
    update public.profiles_talent set full_name = 'Someone Else' where id = b_id;
    out_text := out_text || '2 name_under_review_refused: FAIL (accepted)' || E'\n';
  exception when insufficient_privilege then
    out_text := out_text || '2 name_under_review_refused: PASS ' || sqlstate || E'\n';
  end;

  -- An old tab saving unchanged values must not get an error.
  begin
    update public.profiles_talent set bio = bio, updated_at = now() where id = b_id;
    out_text := out_text || '3 unchanged_save_allowed: PASS' || E'\n';
  exception when others then
    out_text := out_text || '3 unchanged_save_allowed: FAIL ' || sqlstate || E'\n';
  end;

  -- ── Under review, as the Edge Functions ──────────────────────────────────
  reset role;
  set local request.jwt.claims = '{}';
  set local role service_role;

  begin
    update public.talent_identity set nic_hash = 'probe-hash' where talent_id = b_id;
    out_text := out_text || '4 nic_number_under_review_refused: FAIL (accepted)' || E'\n';
  exception when insufficient_privilege then
    out_text := out_text || '4 nic_number_under_review_refused: PASS ' || sqlstate || E'\n';
  end;

  begin
    update public.talent_identity set nic_front_public_id = 'probe/key' where talent_id = b_id;
    out_text := out_text || '5 nic_photo_under_review_refused: FAIL (accepted)' || E'\n';
  exception when insufficient_privilege then
    out_text := out_text || '5 nic_photo_under_review_refused: PASS ' || sqlstate || E'\n';
  end;

  begin
    update public.profiles_talent set profile_photo_public_id = 'probe/photo' where id = b_id;
    out_text := out_text || '6 avatar_under_review_refused: FAIL (accepted)' || E'\n';
  exception when insufficient_privilege then
    out_text := out_text || '6 avatar_under_review_refused: PASS ' || sqlstate || E'\n';
  end;

  begin
    insert into public.talent_media (talent_id, cloudinary_public_id, resource_type, media_type, sort_order)
    values (b_id, 'harness/under-review', 'image', 'gallery', 95);
    out_text := out_text || '7 gallery_under_review_refused: FAIL (accepted)' || E'\n';
  exception when insufficient_privilege then
    out_text := out_text || '7 gallery_under_review_refused: PASS ' || sqlstate || E'\n';
  end;

  -- ── Photo reads ──────────────────────────────────────────────────────────
  reset role;
  set local role anon;
  select count(*) into v_n from public.talent_media where talent_id = b_id;
  out_text := out_text || '8 anon_cannot_read_hidden_gallery: '
    || case when v_n = 0 then 'PASS' else 'FAIL rows ' || v_n end || E'\n';
  select count(*) into v_n from public.talent_media where id = m_a;
  out_text := out_text || '9 anon_reads_public_gallery: '
    || case when v_n = 1 then 'PASS' else 'FAIL rows ' || v_n end || E'\n';

  reset role;
  execute format('set local request.jwt.claims = %L',
    json_build_object('sub', b_user, 'role', 'authenticated')::text);
  set local role authenticated;
  select count(*) into v_n from public.talent_media where id = m_b;
  out_text := out_text || '10 owner_reads_own_hidden_gallery: '
    || case when v_n = 1 then 'PASS' else 'FAIL rows ' || v_n end || E'\n';

  -- ── Direct photo writes ──────────────────────────────────────────────────
  begin
    update public.talent_media set cloudinary_secure_url = 'https://example.com/x.jpg' where id = m_b;
    out_text := out_text || '11 talent_cannot_swap_gallery_photo: FAIL (accepted)' || E'\n';
  exception when insufficient_privilege then
    out_text := out_text || '11 talent_cannot_swap_gallery_photo: PASS ' || sqlstate || E'\n';
  end;

  -- ── Back to draft: editing works again, photo columns still do not ───────
  --    Claims are cleared first: enforce_talent_trust_fields pins the status
  --    for a talent session whatever the override says.
  reset role;
  set local request.jwt.claims = '{}';
  perform set_config('en4.admin_override', 'on', true);
  update public.profiles_talent set approval_status = 'draft' where id = b_id;
  perform set_config('en4.admin_override', '', true);
  execute format('set local request.jwt.claims = %L',
    json_build_object('sub', b_user, 'role', 'authenticated')::text);
  set local role authenticated;

  begin
    update public.profiles_talent set bio = 'fixing my draft' where id = b_id;
    select bio into v_txt from public.profiles_talent where id = b_id;
    out_text := out_text || '12 draft_still_editable: '
      || case when v_txt = 'fixing my draft' then 'PASS' else 'FAIL not written' end || E'\n';
  exception when others then
    out_text := out_text || '12 draft_still_editable: FAIL ' || sqlstate || E'\n';
  end;

  begin
    update public.profiles_talent set profile_photo_public_id = 'someone/elses-photo' where id = b_id;
    out_text := out_text || '13 talent_cannot_claim_a_photo: FAIL (accepted)' || E'\n';
  exception when insufficient_privilege then
    out_text := out_text || '13 talent_cannot_claim_a_photo: PASS ' || sqlstate || E'\n';
  end;

  reset role;
  set local request.jwt.claims = '{}';
  set local role service_role;
  begin
    update public.profiles_talent set profile_photo_public_id = 'probe/photo' where id = b_id;
    update public.talent_identity set nic_front_public_id = 'probe/key' where talent_id = b_id;
    insert into public.talent_media (talent_id, cloudinary_public_id, resource_type, media_type, sort_order)
    values (b_id, 'harness/draft', 'image', 'gallery', 96);
    out_text := out_text || '14 draft_uploads_still_work: PASS' || E'\n';
  exception when others then
    out_text := out_text || '14 draft_uploads_still_work: FAIL ' || sqlstate || ' ' || sqlerrm || E'\n';
  end;

  -- ── Submitting, and erasing someone who is under review ──────────────────
  reset role;
  execute format('set local request.jwt.claims = %L',
    json_build_object('sub', b_user, 'role', 'authenticated')::text);
  set local role authenticated;
  begin
    update public.profiles_talent set approval_status = 'pending_approval' where id = b_id;
    select approval_status::text into v_txt from public.profiles_talent where id = b_id;
    out_text := out_text || '15 submit_still_works: '
      || case when v_txt = 'pending_approval' then 'PASS' else 'FAIL is ' || v_txt end || E'\n';
  exception when others then
    out_text := out_text || '15 submit_still_works: FAIL ' || sqlstate || ' ' || sqlerrm || E'\n';
  end;

  reset role;
  set local request.jwt.claims = '{}';
  begin
    perform * from public.anonymise_talent(b_id, null, 'harness');
    out_text := out_text || '16 erasure_under_review_works: PASS' || E'\n';
  exception when others then
    out_text := out_text || '16 erasure_under_review_works: FAIL ' || sqlstate || ' ' || sqlerrm || E'\n';
  end;

  raise exception 'RESULTS %', out_text;
end $$;
