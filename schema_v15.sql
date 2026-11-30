-- Par Value schema v15 — all admins can view accounts and change permissions (owner stays protected)

-- Every registered account, including email (admins only)
create or replace function public.admin_list_users()
returns table (
  id uuid, email text, full_name text, state text, seller_type text,
  is_admin boolean, is_owner boolean, confirmed boolean,
  created_at timestamptz, last_sign_in_at timestamptz
) language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then
    raise exception 'Only admins can view accounts.';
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
  if not public.is_admin() then
    raise exception 'Only admins can change permissions.';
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

