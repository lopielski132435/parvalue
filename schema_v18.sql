-- Par Value schema v18 — admin-only user IDs, and transfers by original user ID + new email

-- Kept apart from profiles (which are publicly readable). Rows are never removed, so IDs are never reused.
create sequence if not exists public.account_number_seq start 100001;

create table if not exists public.account_ids (
  code           text primary key,
  base           bigint not null,
  version        int not null default 0,
  user_id        uuid unique references auth.users(id) on delete set null,
  transferred_to text references public.account_ids(code),
  assigned_at    timestamptz not null default now(),
  unique (base, version)
);

alter table public.account_ids enable row level security;
revoke all on public.account_ids from anon, authenticated;
revoke all on sequence public.account_number_seq from anon, authenticated;
grant select on public.account_ids to authenticated;
create policy "Admins can view user IDs" on public.account_ids
  for select to authenticated using (public.is_admin());

create or replace function public.assign_account_id()
returns trigger language plpgsql security definer set search_path = public as $$
declare n bigint := nextval('public.account_number_seq');
begin
  insert into account_ids (code, base, user_id) values ('PV' || n, n, new.id);
  return new;
end $$;

drop trigger if exists assign_account_id on public.profiles;
create trigger assign_account_id after insert on public.profiles
  for each row execute function public.assign_account_id();

-- Existing accounts, oldest first
do $$
declare r record; n bigint;
begin
  for r in
    select p.id from public.profiles p join auth.users u on u.id = p.id
    where not exists (select 1 from public.account_ids a where a.user_id = p.id)
    order by coalesce(u.is_anonymous, false), u.created_at
  loop
    n := nextval('public.account_number_seq');
    insert into public.account_ids (code, base, user_id) values ('PV' || n, n, r.id);
  end loop;
end $$;

drop function if exists public.admin_list_users();
create function public.admin_list_users()
returns table (
  id uuid, email text, full_name text, state text, seller_type text,
  is_admin boolean, is_owner boolean, confirmed boolean,
  created_at timestamptz, last_sign_in_at timestamptz,
  account_code text, transferred_to text
) language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then
    raise exception 'Only admins can view accounts.';
  end if;

  return query
    select u.id, u.email::text, p.full_name, p.state, p.seller_type,
           coalesce(p.is_admin, false), coalesce(p.is_owner, false),
           u.email_confirmed_at is not null, u.created_at, u.last_sign_in_at,
           a.code, a.transferred_to
    from auth.users u
    left join public.profiles p on p.id = u.id
    left join public.account_ids a on a.user_id = u.id
    where not coalesce(u.is_anonymous, false)
    order by u.created_at desc;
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
          v_summary || jsonb_build_object(
            'full_name', v_profile.full_name,
            'account_code', (select code from account_ids where user_id = p_user)));

  -- Cascades to the profile, listings, offers, messages, watchlist and support threads
  delete from auth.users where id = p_user;

  return jsonb_build_object('photos', v_photos);
end $$;

drop function if exists public.admin_transfer_account(uuid, uuid, text);

-- Moves one account's data to a new account. Name, email, password and role stay where they are.
create or replace function public.admin_transfer_account(p_original_id text, p_new_email text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  p_from uuid;
  p_to uuid;
  v_from_email text;
  v_to auth.users%rowtype;
  v_src profiles%rowtype;
  v_dst profiles%rowtype;
  v_old account_ids%rowtype;
  v_dst_id account_ids%rowtype;
  v_new_code text;
  v_version int;
  n_listings int; n_offers int; n_sent int; n_received int; n_watch int; n_threads int;
  v_moved jsonb;
begin
  if not public.is_admin() then
    raise exception 'Only admins can transfer account data.';
  end if;

  select * into v_old from account_ids
  where code = upper(btrim(coalesce(p_original_id, ''))) for update;
  if not found or v_old.user_id is null then
    raise exception 'No current account has that user ID.';
  end if;
  if v_old.transferred_to is not null then
    raise exception 'That account was already transferred to %.', v_old.transferred_to;
  end if;
  p_from := v_old.user_id;

  select * into v_to from auth.users
  where lower(email) = lower(btrim(coalesce(p_new_email, ''))) and not coalesce(is_anonymous, false);
  if not found then
    raise exception 'No account uses that email. Ask the user to sign up with it first.';
  end if;
  p_to := v_to.id;
  if p_from = p_to then
    raise exception 'The new email belongs to the same account.';
  end if;
  if v_to.email_confirmed_at is null then
    raise exception 'The new account must confirm its email first.';
  end if;

  perform 1 from profiles where id in (p_from, p_to) order by id for update;
  select * into v_src from profiles where id = p_from;
  if not found then raise exception 'Source account not found.'; end if;
  select * into v_dst from profiles where id = p_to;
  if not found then raise exception 'New account not found.'; end if;

  select * into v_dst_id from account_ids where user_id = p_to for update;
  if v_dst_id.version > 0 then
    raise exception 'That account already received a transfer (user ID %). Use a new account.', v_dst_id.code;
  end if;

  select email into v_from_email from auth.users where id = p_from;

  if not public.is_owner() then
    if v_src.is_admin or v_dst.is_admin or v_src.is_owner or v_dst.is_owner then
      raise exception 'Only the owner can move data into or out of an admin account.';
    end if;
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

  -- The new account takes the original ID with the next suffix: PV100001 -> PV100001-1 -> PV100001-2
  select max(version) + 1 into v_version from account_ids where base = v_old.base;
  v_new_code := 'PV' || v_old.base || '-' || v_version;
  update account_ids set user_id = null where user_id = p_to;   -- retire its sign-up ID, never reused
  insert into account_ids (code, base, version, user_id) values (v_new_code, v_old.base, v_version, p_to);
  update account_ids set transferred_to = v_new_code where code = v_old.code;

  v_moved := jsonb_build_object(
    'original_id', v_old.code, 'new_id', v_new_code,
    'listings', n_listings, 'offers', n_offers, 'messages', n_sent + n_received,
    'watchlist', n_watch, 'support_threads', n_threads);

  insert into admin_actions (admin_id, action, target_id, target_email, other_id, other_email, details)
  values (auth.uid(), 'transfer_account', p_from, v_from_email, p_to, v_to.email, v_moved);

  return v_moved;
end $$;

revoke execute on function public.admin_list_users() from public, anon;
revoke execute on function public.admin_transfer_account(text, text) from public, anon;
grant execute on function public.admin_list_users() to authenticated;
grant execute on function public.admin_transfer_account(text, text) to authenticated;
