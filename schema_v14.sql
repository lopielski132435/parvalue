-- Par Value schema v14 — owner-only admin management

alter table public.profiles
  add column if not exists is_owner boolean not null default false;

-- The one account allowed to grant or remove admin access
update public.profiles set is_owner = true, is_admin = true
where id = (select id from auth.users where email = 'lopeagle@gmail.com');

-- Users may edit only their own profile details, never is_admin / is_owner / rating / sales_count.
-- (Table-wide privileges are removed first, then specific columns are granted back.)
revoke insert, update, delete, truncate on public.profiles from anon, authenticated;
grant update (username, full_name, avatar_url, bio, location, seller_type, state)
  on public.profiles to authenticated;

create or replace function public.is_owner()
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.profiles where id = auth.uid() and is_owner = true)
$$;

-- Every registered account, including email (which only the owner may see)
create or replace function public.admin_list_users()
returns table (
  id uuid, email text, full_name text, state text, seller_type text,
  is_admin boolean, is_owner boolean, confirmed boolean,
  created_at timestamptz, last_sign_in_at timestamptz
) language plpgsql security definer set search_path = public as $$
begin
  if not public.is_owner() then
    raise exception 'Only the owner can view accounts.';
  end if;

  return query
    select u.id, u.email::text, p.full_name, p.state, p.seller_type,
           coalesce(p.is_admin, false), coalesce(p.is_owner, false),
           u.email_confirmed_at is not null, u.created_at, u.last_sign_in_at
    from auth.users u
    left join public.profiles p on p.id = u.id
    where not coalesce(u.is_anonymous, false)
    order by u.created_at desc;
end $$;

create or replace function public.set_user_admin(p_user uuid, p_admin boolean)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_owner() then
    raise exception 'Only the owner can change permissions.';
  end if;
  if exists (select 1 from profiles where id = p_user and is_owner) then
    raise exception 'The owner account cannot be changed.';
  end if;
  if p_admin and not exists (
    select 1 from auth.users
    where id = p_user and email_confirmed_at is not null and not coalesce(is_anonymous, false)
  ) then
    raise exception 'This account must confirm its email before it can be an admin.';
  end if;

  update profiles set is_admin = p_admin where id = p_user;
  if not found then
    raise exception 'Account not found.';
  end if;
end $$;

revoke execute on function public.admin_list_users() from public, anon;
revoke execute on function public.set_user_admin(uuid, boolean) from public, anon;
grant execute on function public.admin_list_users() to authenticated;
grant execute on function public.set_user_admin(uuid, boolean) to authenticated;

-- Admins need to see listings awaiting review, not just live ones
create policy "Admins can view all listings"
  on public.listings
  for select
  to authenticated
  using (public.is_admin());
