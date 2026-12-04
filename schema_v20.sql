-- Par Value schema v20 — medium-risk fixes from the 2026-11-29 audit
--   6. Verification codes and photos are visible only to the seller and admins
--   7. Photo uploads are limited to images of 10 MB or less, and a set number per listing
--   8. Listing views are logged by the database (one per viewer per day) and only admins can read them
--   9. The old Pierogi Open tables are read-only and out of Realtime (scores are kept)

-- ═══ 6. Verification codes and photos ════════════════════════════════════
create table if not exists public.listing_verifications (
  listing_id uuid primary key references public.listings(id) on delete cascade,
  code       text not null check (char_length(code) between 1 and 12),
  photo_path text,
  updated_at timestamptz not null default now()
);
alter table public.listing_verifications enable row level security;
revoke all on public.listing_verifications from anon, authenticated;
grant select, insert on public.listing_verifications to authenticated;
grant update (photo_path, updated_at) on public.listing_verifications to authenticated;

drop policy if exists "Seller and admins can view verification" on public.listing_verifications;
create policy "Seller and admins can view verification" on public.listing_verifications
  for select to authenticated using (
    public.is_admin() or exists (
      select 1 from public.listings l where l.id = listing_id and l.user_id = auth.uid()));

drop policy if exists "Seller adds verification before approval" on public.listing_verifications;
create policy "Seller adds verification before approval" on public.listing_verifications
  for insert to authenticated with check (
    exists (select 1 from public.listings l
            where l.id = listing_id and l.user_id = auth.uid() and l.status in ('draft', 'under_review')));

drop policy if exists "Seller replaces verification photo before approval" on public.listing_verifications;
create policy "Seller replaces verification photo before approval" on public.listing_verifications
  for update to authenticated
  using (public.is_admin() or exists (
    select 1 from public.listings l
    where l.id = listing_id and l.user_id = auth.uid() and l.status in ('draft', 'under_review')))
  with check (public.is_admin() or exists (
    select 1 from public.listings l
    where l.id = listing_id and l.user_id = auth.uid() and l.status in ('draft', 'under_review')));

insert into public.listing_verifications (listing_id, code)
select id, verification_code from public.listings where verification_code is not null
on conflict (listing_id) do nothing;

-- The approval guard no longer needs to protect the old column
create or replace function public.guard_listing_approval()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  -- Admins, and trusted server-side access (no signed-in user), are unrestricted
  if auth.role() is distinct from 'authenticated' and auth.role() is distinct from 'anon' then
    return new;
  end if;
  if public.is_admin() then
    return new;
  end if;

  if tg_op = 'INSERT' then
    if new.status not in ('draft', 'under_review') then
      raise exception 'Only an admin can approve listings.';
    end if;
    return new;
  end if;

  if new.user_id is distinct from old.user_id
     or new.listing_number is distinct from old.listing_number
     or new.rejection_reason is distinct from old.rejection_reason then
    raise exception 'That listing detail can only be changed by an admin.';
  end if;

  if new.status is distinct from old.status then
    if new.status = 'active' then
      raise exception 'Only an admin can approve listings.';
    end if;
    if new.status = 'sold' and old.status <> 'active' then
      raise exception 'Only a live listing can be marked sold.';
    end if;
  end if;

  -- Editing what an admin approved sends the listing back for review (price may change freely)
  if old.status in ('active', 'sold') and new.status in ('active', 'sold') and
     row(new.title, new.brand, new.model, new.category, new.condition, new.year, new.loft, new.flex,
         new.hand, new.shaft, new.grip, new.description, new.location)
     is distinct from
     row(old.title, old.brand, old.model, old.category, old.condition, old.year, old.loft, old.flex,
         old.hand, old.shaft, old.grip, old.description, old.location) then
    new.status := 'under_review';
  end if;

  return new;
end $$;

alter table public.listings drop column if exists verification_code;

-- Private bucket: files can only be opened with a short-lived link made for the seller or an admin
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('listing-verification', 'listing-verification', false, 10485760, array['image/jpeg', 'image/png', 'image/webp', 'image/heic', 'image/heif'])
on conflict (id) do update
  set public = false, file_size_limit = excluded.file_size_limit, allowed_mime_types = excluded.allowed_mime_types;

-- Counts the files in one listing's folder (used by the upload rules below)
create or replace function public.listing_file_count(p_bucket text, p_listing text)
returns int language sql stable security definer set search_path = public, storage as $$
  select count(*)::int from storage.objects where bucket_id = p_bucket and name like p_listing || '/%'
$$;
revoke execute on function public.listing_file_count(text, text) from public, anon;
grant execute on function public.listing_file_count(text, text) to authenticated;

drop policy if exists "Seller and admins view verification photos" on storage.objects;
create policy "Seller and admins view verification photos" on storage.objects
  for select to authenticated using (
    bucket_id = 'listing-verification' and (
      public.is_admin() or exists (
        select 1 from public.listings l
        where l.id::text = (storage.foldername(objects.name))[1] and l.user_id = auth.uid())));

drop policy if exists "Seller uploads verification photos before approval" on storage.objects;
create policy "Seller uploads verification photos before approval" on storage.objects
  for insert to authenticated with check (
    bucket_id = 'listing-verification' and (
      public.is_admin() or (
        exists (select 1 from public.listings l
                where l.id::text = (storage.foldername(objects.name))[1]
                  and l.user_id = auth.uid() and l.status in ('draft', 'under_review'))
        and public.listing_file_count('listing-verification', (storage.foldername(objects.name))[1]) < 3)));

drop policy if exists "Seller deletes verification photos before approval" on storage.objects;
create policy "Seller deletes verification photos before approval" on storage.objects
  for delete to authenticated using (
    bucket_id = 'listing-verification' and (
      public.is_admin() or exists (
        select 1 from public.listings l
        where l.id::text = (storage.foldername(objects.name))[1]
          and l.user_id = auth.uid() and l.status in ('draft', 'under_review'))));

-- Listing photos are visible only when their listing is (live, or to its seller and admins)
drop policy if exists "Listing images viewable by everyone" on public.listing_images;
drop policy if exists "Listing images follow their listing" on public.listing_images;
create policy "Listing images follow their listing" on public.listing_images
  for select using (exists (select 1 from public.listings l where l.id = listing_images.listing_id));

-- Account deletion also returns verification photo paths so the admin page can remove them
create or replace function public.admin_delete_account(p_user uuid, p_confirm_email text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v_email text;
  v_profile profiles%rowtype;
  v_summary jsonb;
  v_photos jsonb;
  v_verify jsonb;
begin
  if not public.is_admin() then
    raise exception 'Only admins can delete accounts.';
  end if;
  if p_user = auth.uid() then
    raise exception 'You cannot delete your own account.';
  end if;

  select email into v_email from auth.users where id = p_user for update;
  if not found then
    raise exception 'Account not found.';
  end if;
  select * into v_profile from profiles where id = p_user;
  if v_profile.is_owner then
    raise exception 'The owner account cannot be deleted.';
  end if;
  if v_profile.is_admin then
    raise exception 'Remove admin access before deleting this account.';
  end if;
  if lower(btrim(coalesce(p_confirm_email, ''))) <> lower(coalesce(v_email, '')) then
    raise exception 'The email you typed does not match this account.';
  end if;

  v_summary := admin_account_summary(p_user);
  select coalesce(jsonb_agg(i.url), '[]'::jsonb) into v_photos
  from listing_images i join listings l on l.id = i.listing_id where l.user_id = p_user;
  select coalesce(jsonb_agg(v.photo_path), '[]'::jsonb) into v_verify
  from listing_verifications v join listings l on l.id = v.listing_id
  where l.user_id = p_user and v.photo_path is not null;

  insert into admin_actions (admin_id, action, target_id, target_email, details)
  values (auth.uid(), 'delete_account', p_user, v_email,
          v_summary || jsonb_build_object(
            'full_name', v_profile.full_name,
            'account_code', (select code from account_ids where user_id = p_user)));

  -- Cascades to the profile, listings, offers, messages, watchlist and support threads
  delete from auth.users where id = p_user;

  return jsonb_build_object('photos', v_photos, 'verification_photos', v_verify);
end $$;

-- ═══ 7. Photo upload limits ══════════════════════════════════════════════
update storage.buckets
set file_size_limit = 10485760, allowed_mime_types = array['image/jpeg', 'image/png', 'image/webp', 'image/heic', 'image/heif']
where id = 'listing-images';

drop policy if exists "Authenticated upload listing images" on storage.objects;
create policy "Authenticated upload listing images" on storage.objects
  for insert to authenticated with check (
    bucket_id = 'listing-images' and (
      public.is_admin() or (
        exists (select 1 from public.listings l
                where l.id::text = (storage.foldername(objects.name))[1]
                  and l.user_id = auth.uid() and l.status in ('draft', 'under_review'))
        and public.listing_file_count('listing-images', (storage.foldername(objects.name))[1]) < 20)));

-- ═══ 8. Listing views ════════════════════════════════════════════════════
alter table public.listing_views add column if not exists viewer_key text;
create index if not exists listing_views_dedupe on public.listing_views (listing_id, viewer_key, viewed_at);

drop policy if exists "Anyone can log a view" on public.listing_views;
drop policy if exists "Authenticated users can read views" on public.listing_views;
drop policy if exists "Admins can read views" on public.listing_views;
create policy "Admins can read views" on public.listing_views
  for select to authenticated using (public.is_admin());
revoke all on public.listing_views from anon;
revoke insert, update, delete, truncate, references, trigger on public.listing_views from authenticated;

-- Logs a view of a live listing: once per viewer per day, never the seller's own views.
-- Signed-out visitors are told apart by a one-way hash of their IP address and the listing (the IP is not stored).
create or replace function public.log_listing_view(p_listing uuid)
returns void language plpgsql security definer set search_path = public as $$
declare
  v_headers json := coalesce(nullif(current_setting('request.headers', true), ''), '{}')::json;
  v_ip text;
  v_key text;
begin
  if not exists (select 1 from listings where id = p_listing and status = 'active') then
    return;
  end if;
  if auth.uid() is not null then
    if exists (select 1 from listings where id = p_listing and user_id = auth.uid()) then
      return;
    end if;
    v_key := auth.uid()::text;
  else
    v_ip := btrim(split_part(coalesce(v_headers ->> 'cf-connecting-ip', v_headers ->> 'x-real-ip',
                                      v_headers ->> 'x-forwarded-for', 'unknown'), ',', 1));
    v_key := 'ip:' || encode(sha256(convert_to(v_ip || '|' || p_listing::text, 'UTF8')), 'hex');
  end if;
  if exists (select 1 from listing_views
             where listing_id = p_listing and viewer_key = v_key and viewed_at > now() - interval '1 day') then
    return;
  end if;
  insert into listing_views (listing_id, viewer_id, viewer_key) values (p_listing, auth.uid(), v_key);
end $$;
revoke execute on function public.log_listing_view(uuid) from public;
grant execute on function public.log_listing_view(uuid) to anon, authenticated;

-- ═══ 9. Old Pierogi Open tables ══════════════════════════════════════════
drop policy if exists "Anyone can view pierogi scores" on public.pierogi_scores;
drop policy if exists "Anyone can post a pierogi score" on public.pierogi_scores;
drop policy if exists "Anyone can correct a pierogi hole score" on public.pierogi_scores;
drop policy if exists "Anyone can delete a pierogi hole score" on public.pierogi_scores;
drop policy if exists "Anyone can view pierogi golfers" on public.pierogi_golfers;
drop policy if exists "Anyone can add a pierogi golfer" on public.pierogi_golfers;
drop policy if exists "Anyone can remove a pierogi golfer" on public.pierogi_golfers;
revoke all on public.pierogi_scores, public.pierogi_golfers from anon, authenticated;
do $$
begin
  if exists (select 1 from pg_publication_tables where pubname = 'supabase_realtime' and tablename = 'pierogi_scores') then
    alter publication supabase_realtime drop table public.pierogi_scores;
  end if;
  if exists (select 1 from pg_publication_tables where pubname = 'supabase_realtime' and tablename = 'pierogi_golfers') then
    alter publication supabase_realtime drop table public.pierogi_golfers;
  end if;
end $$;
