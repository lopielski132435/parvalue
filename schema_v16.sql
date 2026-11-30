-- Par Value schema v16 — only admins approve listings; admins can edit user accounts

-- ── Listing approval ────────────────────────────────────────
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
     or new.verification_code is distinct from old.verification_code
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

drop trigger if exists guard_listing_approval on public.listings;
create trigger guard_listing_approval before insert or update on public.listings
  for each row execute function public.guard_listing_approval();

-- Changing photos on an approved listing also sends it back for review
create or replace function public.guard_listing_photos()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if auth.role() in ('authenticated', 'anon') and not public.is_admin() then
    update listings set status = 'under_review'
    where status in ('active', 'sold')
      and id in (case when tg_op <> 'INSERT' then old.listing_id end,
                 case when tg_op <> 'DELETE' then new.listing_id end);
  end if;
  return null;
end $$;

drop trigger if exists guard_listing_photos on public.listing_images;
create trigger guard_listing_photos after insert or update or delete on public.listing_images
  for each row execute function public.guard_listing_photos();

-- Photo files: only the seller (before approval) or an admin can add or delete them
drop policy if exists "Authenticated upload listing images" on storage.objects;
drop policy if exists "Authenticated delete listing images" on storage.objects;

create policy "Authenticated upload listing images" on storage.objects
  for insert to authenticated with check (
    bucket_id = 'listing-images' and (
      public.is_admin() or exists (
        select 1 from public.listings l
        where l.id::text = (storage.foldername(objects.name))[1]
          and l.user_id = auth.uid() and l.status in ('draft', 'under_review'))
    )
  );

create policy "Authenticated delete listing images" on storage.objects
  for delete to authenticated using (
    bucket_id = 'listing-images' and (
      public.is_admin() or exists (
        select 1 from public.listings l
        where l.id::text = (storage.foldername(objects.name))[1]
          and l.user_id = auth.uid() and l.status in ('draft', 'under_review'))
    )
  );

-- ── Admin account editing ───────────────────────────────────
create or replace function public.admin_update_profile(
  p_user uuid, p_full_name text, p_state text, p_seller_type text
) returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then
    raise exception 'Only admins can edit accounts.';
  end if;
  if p_user <> auth.uid() and exists (select 1 from profiles where id = p_user and is_owner) then
    raise exception 'Only the owner can edit the owner account.';
  end if;
  if char_length(btrim(coalesce(p_full_name, ''))) not between 1 and 100 then
    raise exception 'Enter a name of up to 100 characters.';
  end if;
  if coalesce(p_state, '') !~ '^([A-Z]{2})?$' then
    raise exception 'Choose a valid state.';
  end if;
  if p_seller_type is null or p_seller_type not in ('private', 'dealer') then
    raise exception 'Choose a seller type.';
  end if;

  update profiles
  set full_name = btrim(p_full_name), state = nullif(p_state, ''), seller_type = p_seller_type
  where id = p_user;
  if not found then
    raise exception 'Account not found.';
  end if;
end $$;

revoke execute on function public.admin_update_profile(uuid, text, text, text) from public, anon;
grant execute on function public.admin_update_profile(uuid, text, text, text) to authenticated;
