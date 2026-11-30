-- Par Value schema v17 — admins can delete accounts and transfer account data
-- New accounts are always regular users: profiles.is_admin and is_owner default to false.

-- Permanent record of destructive admin actions (written only by the functions below)
create table if not exists public.admin_actions (
  id           uuid primary key default gen_random_uuid(),
  admin_id     uuid not null,
  action       text not null,
  target_id    uuid not null,
  target_email text,
  other_id     uuid,
  other_email  text,
  details      jsonb,
  created_at   timestamptz not null default now()
);
alter table public.admin_actions enable row level security;
revoke all on public.admin_actions from anon, authenticated;
grant select on public.admin_actions to authenticated;
create policy "Admins can view admin actions" on public.admin_actions
  for select to authenticated using (public.is_admin());

-- What an account holds (shown before a delete or transfer)
create or replace function public.admin_account_summary(p_user uuid)
returns jsonb language plpgsql stable security definer set search_path = public as $$
begin
  if not public.is_admin() then
    raise exception 'Only admins can view accounts.';
  end if;
  return jsonb_build_object(
    'listings',        (select count(*) from listings where user_id = p_user),
    'offers_made',     (select count(*) from offers where buyer_id = p_user),
    'offers_received', (select count(*) from offers o join listings l on l.id = o.listing_id where l.user_id = p_user),
    'messages',        (select count(*) from messages where sender_id = p_user or recipient_id = p_user),
    'watchlist',       (select count(*) from watchlist where user_id = p_user),
    'support_threads', (select count(*) from support_threads where user_id = p_user)
  );
end $$;

create or replace function public.admin_delete_account(p_user uuid, p_confirm_email text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v_email text;
  v_profile profiles%rowtype;
  v_summary jsonb;
  v_photos jsonb;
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

  insert into admin_actions (admin_id, action, target_id, target_email, details)
  values (auth.uid(), 'delete_account', p_user, v_email,
          v_summary || jsonb_build_object('full_name', v_profile.full_name));

  -- Cascades to the profile, listings, offers, messages, watchlist and support threads
  delete from auth.users where id = p_user;

  return jsonb_build_object('photos', v_photos);
end $$;

-- Moves one account's data to another. Name, email, password and role stay where they are.
create or replace function public.admin_transfer_account(p_from uuid, p_to uuid, p_confirm_email text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v_from_email text;
  v_to auth.users%rowtype;
  v_src profiles%rowtype;
  v_dst profiles%rowtype;
  n_listings int; n_offers int; n_sent int; n_received int; n_watch int; n_threads int;
  v_moved jsonb;
begin
  if not public.is_admin() then
    raise exception 'Only admins can transfer account data.';
  end if;
  if p_from = p_to then
    raise exception 'Choose two different accounts.';
  end if;

  perform 1 from profiles where id in (p_from, p_to) order by id for update;
  select * into v_src from profiles where id = p_from;
  if not found then raise exception 'Source account not found.'; end if;
  select * into v_dst from profiles where id = p_to;
  if not found then raise exception 'Destination account not found.'; end if;

  select email into v_from_email from auth.users where id = p_from;
  select * into v_to from auth.users where id = p_to;
  if v_to.email_confirmed_at is null or coalesce(v_to.is_anonymous, false) then
    raise exception 'The destination account must have a confirmed email.';
  end if;

  if not public.is_owner() then
    if v_src.is_admin or v_dst.is_admin or v_src.is_owner or v_dst.is_owner then
      raise exception 'Only the owner can move data into or out of an admin account.';
    end if;
  end if;
  if lower(btrim(coalesce(p_confirm_email, ''))) <> lower(coalesce(v_from_email, '')) then
    raise exception 'The email you typed does not match the source account.';
  end if;

  update listings set user_id = p_to where user_id = p_from;
  get diagnostics n_listings = row_count;

  update offers set buyer_id = p_to where buyer_id = p_from;
  get diagnostics n_offers = row_count;

  -- Messages between the two accounts stay put, so nobody ends up messaging themselves
  update messages set sender_id = p_to where sender_id = p_from and recipient_id <> p_to;
  get diagnostics n_sent = row_count;
  update messages set recipient_id = p_to where recipient_id = p_from and sender_id <> p_to;
  get diagnostics n_received = row_count;

  -- Where both accounts saved or rated the same listing, keep the destination's
  delete from watchlist w where w.user_id = p_from
    and exists (select 1 from watchlist d where d.user_id = p_to and d.listing_id = w.listing_id);
  update watchlist set user_id = p_to where user_id = p_from;
  get diagnostics n_watch = row_count;

  delete from condition_ratings r where r.buyer_id = p_from
    and exists (select 1 from condition_ratings d where d.buyer_id = p_to and d.listing_id = r.listing_id);
  update condition_ratings set buyer_id = p_to where buyer_id = p_from;

  update support_messages set sender_id = p_to where sender_id = p_from and not from_admin;
  update support_threads set user_id = p_to where user_id = p_from;
  get diagnostics n_threads = row_count;

  update listing_views set viewer_id = p_to where viewer_id = p_from;

  -- Seller history
  update profiles set
    sales_count = coalesce(v_dst.sales_count, 0) + coalesce(v_src.sales_count, 0),
    rating = case when coalesce(v_dst.rating, 0) = 0 then v_src.rating else v_dst.rating end
  where id = p_to;
  update profiles set sales_count = 0, rating = 0 where id = p_from;

  v_moved := jsonb_build_object(
    'listings', n_listings, 'offers', n_offers, 'messages', n_sent + n_received,
    'watchlist', n_watch, 'support_threads', n_threads);

  insert into admin_actions (admin_id, action, target_id, target_email, other_id, other_email, details)
  values (auth.uid(), 'transfer_account', p_from, v_from_email, p_to, v_to.email, v_moved);

  return v_moved;
end $$;

revoke execute on function public.admin_account_summary(uuid) from public, anon;
revoke execute on function public.admin_delete_account(uuid, text) from public, anon;
revoke execute on function public.admin_transfer_account(uuid, uuid, text) from public, anon;
grant execute on function public.admin_account_summary(uuid) to authenticated;
grant execute on function public.admin_delete_account(uuid, text) to authenticated;
grant execute on function public.admin_transfer_account(uuid, uuid, text) to authenticated;
