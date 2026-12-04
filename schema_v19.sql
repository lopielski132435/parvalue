-- Par Value schema v19 — security fixes from the 2026-11-29 audit (critical + high)
--   1. Email functions can only be triggered by the database
--   2. Offers always start pending; only the status can change, and only the right way
--   3. Price history is written only by the database
--   4. Profiles are private; pages get only what they show
--   5. Messages: buyer ↔ seller only, confirmed accounts only, rate limited; read receipts work
--
-- Needs a Vault secret named 'notify_secret' that matches the NOTIFY_SECRET edge function secret.
-- The secret itself is never stored in this file or the repo.

-- ═══ 1. Emails ════════════════════════════════════════════════════════════

-- Each email the database asks for is a job. Functions take only a job id and run each job once.
create table if not exists public.email_jobs (
  id         uuid primary key default gen_random_uuid(),
  kind       text not null check (kind in ('new_message', 'listing_review', 'interest_spike')),
  ref_id     uuid,
  created_at timestamptz not null default now(),
  sent_at    timestamptz,
  result     jsonb
);
alter table public.email_jobs enable row level security;
revoke all on public.email_jobs from anon, authenticated;

-- Calls an email function with the shared secret from Vault
create or replace function public.call_notify_function(p_function text, p_body jsonb)
returns void language plpgsql security definer set search_path = public as $$
declare v_secret text;
begin
  select decrypted_secret into v_secret from vault.decrypted_secrets where name = 'notify_secret';
  if v_secret is null then
    raise warning 'notify_secret is missing from Vault; email not sent';
    return;
  end if;
  perform net.http_post(
    url := 'https://cbbqrnrqlghvtzsfpdzx.supabase.co/functions/v1/' || p_function,
    headers := jsonb_build_object('Content-Type', 'application/json', 'x-notify-secret', v_secret),
    body := p_body
  );
end $$;

create or replace function public.queue_email(p_kind text, p_ref uuid)
returns void language plpgsql security definer set search_path = public as $$
declare v_job uuid;
begin
  insert into email_jobs (kind, ref_id) values (p_kind, p_ref) returning id into v_job;
  perform call_notify_function(
    case p_kind
      when 'new_message' then 'notify-new-message'
      when 'listing_review' then 'notify-new-listing'
      when 'interest_spike' then 'notify-interest-spike'
    end,
    jsonb_build_object('job', v_job));
end $$;

revoke execute on function public.call_notify_function(text, jsonb) from public, anon, authenticated;
revoke execute on function public.queue_email(text, uuid) from public, anon, authenticated;

-- Triggers no longer carry the service_role key or send whole rows
create or replace function public.notify_new_message_trigger()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if new.sender_id <> new.recipient_id then
    perform queue_email('new_message', new.id);
  end if;
  return new;
end $$;

-- Fires for new listings and for edits that send an approved listing back to review
create or replace function public.notify_new_listing_trigger()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if new.status = 'under_review' and (tg_op = 'INSERT' or old.status is distinct from 'under_review') then
    perform queue_email('listing_review', new.id);
  end if;
  return new;
end $$;

drop trigger if exists on_new_listing_submitted on public.listings;
create trigger on_new_listing_submitted after insert or update on public.listings
  for each row execute function public.notify_new_listing_trigger();

create or replace function public.support_message_after_insert()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  update support_threads
  set last_message_at = new.created_at,
      status = case when new.from_admin then status else 'open' end
  where id = new.thread_id;

  perform call_notify_function('notify-support-message', jsonb_build_object('id', new.id));
  return new;
end $$;

-- Price-drop emails were never connected; removed until that feature is built
drop function if exists public.notify_price_drop_trigger();

-- Daily interest emails: queue a job instead of using a key setting that was never set
do $$
begin
  perform cron.unschedule(jobid) from cron.job where jobname = 'notify-interest-spike-daily';
  perform cron.schedule('notify-interest-spike-daily', '0 9 * * *',
    $job$select public.queue_email('interest_spike', null)$job$);
end $$;

-- ═══ Shared check: a real account with a confirmed email ═══════════════════
create or replace function public.has_confirmed_account()
returns boolean language sql stable security definer set search_path = public as $$
  select exists (
    select 1 from auth.users
    where id = auth.uid() and email_confirmed_at is not null and not coalesce(is_anonymous, false)
  )
$$;
revoke execute on function public.has_confirmed_account() from public, anon;
grant execute on function public.has_confirmed_account() to authenticated;

-- ═══ 2. Offers ═══════════════════════════════════════════════════════════
alter table public.offers drop constraint if exists offers_status_check;
alter table public.offers add constraint offers_status_check
  check (status in ('pending', 'accepted', 'declined', 'expired', 'withdrawn'));

create or replace function public.guard_offer()
returns trigger language plpgsql security definer set search_path = public as $$
declare v_listing listings%rowtype;
begin
  -- Trusted server-side access (no signed-in user) is unrestricted
  if auth.role() is distinct from 'authenticated' and auth.role() is distinct from 'anon' then
    return new;
  end if;

  if tg_op = 'INSERT' then
    if not public.has_confirmed_account() then
      raise exception 'Please confirm your email before making offers.';
    end if;
    select * into v_listing from listings where id = new.listing_id;
    if not found or v_listing.status <> 'active' then
      raise exception 'Offers can only be made on live listings.';
    end if;
    if v_listing.user_id = new.buyer_id then
      raise exception 'You cannot make an offer on your own listing.';
    end if;
    if new.amount is null or new.amount <= 0 then
      raise exception 'Please enter a valid offer amount.';
    end if;
    if (select count(*) from offers where buyer_id = new.buyer_id and created_at > now() - interval '1 day') >= 20 then
      raise exception 'You have made a lot of offers today. Please try again tomorrow.';
    end if;
    new.status := 'pending';
    new.created_at := now();
    return new;
  end if;

  -- Admins (e.g. transferring an account) may move offers
  if public.is_admin() then
    return new;
  end if;

  if row(new.listing_id, new.buyer_id, new.amount, new.created_at)
     is distinct from row(old.listing_id, old.buyer_id, old.amount, old.created_at) then
    raise exception 'Only the status of an offer can change.';
  end if;
  if new.status is distinct from old.status then
    if old.status <> 'pending' then
      raise exception 'This offer has already been answered.';
    end if;
    if auth.uid() = (select user_id from listings where id = old.listing_id)
       and new.status in ('accepted', 'declined') then
      return new;
    end if;
    if auth.uid() = old.buyer_id and new.status = 'withdrawn' then
      return new;
    end if;
    raise exception 'That change to the offer is not allowed.';
  end if;
  return new;
end $$;

drop trigger if exists guard_offer on public.offers;
create trigger guard_offer before insert or update on public.offers
  for each row execute function public.guard_offer();

revoke all on public.offers from anon;
revoke update, delete, truncate, references, trigger on public.offers from authenticated;
grant update (status) on public.offers to authenticated;

drop policy if exists "Listing owners can respond to offers" on public.offers;
create policy "Listing owners can respond to offers" on public.offers
  for update to authenticated
  using (auth.uid() = (select user_id from public.listings where id = offers.listing_id))
  with check (auth.uid() = (select user_id from public.listings where id = offers.listing_id));

drop policy if exists "Buyers can withdraw their offers" on public.offers;
create policy "Buyers can withdraw their offers" on public.offers
  for update to authenticated
  using (auth.uid() = buyer_id) with check (auth.uid() = buyer_id);

-- ═══ 3. Price history ════════════════════════════════════════════════════
-- Written only by log_listing_price (security definer) when a listing goes live or sells
drop policy if exists "System can insert price history" on public.price_history;
revoke insert, update, delete, truncate, references, trigger on public.price_history from anon, authenticated;

-- ═══ 4. Profiles ═════════════════════════════════════════════════════════
drop policy if exists "Public profiles are viewable by everyone" on public.profiles;
drop policy if exists "Users can view their own profile" on public.profiles;
drop policy if exists "Admins can view all profiles" on public.profiles;
create policy "Users can view their own profile" on public.profiles
  for select to authenticated using (auth.uid() = id);
create policy "Admins can view all profiles" on public.profiles
  for select to authenticated using (public.is_admin());
revoke select on public.profiles from anon;

-- These listing policies read profiles directly; use is_admin() instead
drop policy if exists "Admins can update any listing" on public.listings;
create policy "Admins can update any listing" on public.listings
  for update to authenticated using (public.is_admin()) with check (public.is_admin());
drop policy if exists "Admins can delete any listing" on public.listings;
create policy "Admins can delete any listing" on public.listings
  for delete to authenticated using (public.is_admin());

-- What Messages shows about the other person: state and whether they are Par Value staff.
-- Only for people you deal with: sellers of live/sold listings and people you've messaged or made offers with.
create or replace function public.profile_badges(p_ids uuid[])
returns table (id uuid, state text, is_staff boolean)
language sql stable security definer set search_path = public as $$
  select p.id, p.state, p.is_admin
  from profiles p
  where auth.uid() is not null
    and p.id = any (p_ids[1:200])
    and (
      p.id = auth.uid()
      or public.is_admin()
      or exists (select 1 from listings l where l.user_id = p.id and l.status in ('active', 'sold'))
      or exists (select 1 from messages m
                 where (m.sender_id = auth.uid() and m.recipient_id = p.id)
                    or (m.sender_id = p.id and m.recipient_id = auth.uid()))
      or exists (select 1 from offers o join listings l on l.id = o.listing_id
                 where (o.buyer_id = auth.uid() and l.user_id = p.id)
                    or (o.buyer_id = p.id and l.user_id = auth.uid()))
    )
$$;

-- A name, only between buyer and seller once an offer on that listing is accepted
create or replace function public.revealed_profile(p_listing uuid, p_other uuid)
returns table (full_name text, avatar_url text)
language sql stable security definer set search_path = public as $$
  select p.full_name, p.avatar_url
  from profiles p
  join listings l on l.id = p_listing
  where p.id = p_other
    and auth.uid() is not null
    and p_other <> auth.uid()
    and exists (
      select 1 from offers o
      where o.listing_id = l.id and o.status = 'accepted'
        and ((o.buyer_id = auth.uid() and l.user_id = p_other)
          or (o.buyer_id = p_other and l.user_id = auth.uid()))
    )
$$;

revoke execute on function public.profile_badges(uuid[]) from public, anon;
revoke execute on function public.revealed_profile(uuid, uuid) from public, anon;
grant execute on function public.profile_badges(uuid[]) to authenticated;
grant execute on function public.revealed_profile(uuid, uuid) to authenticated;

-- ═══ 5. Messages ═════════════════════════════════════════════════════════
alter table public.messages drop constraint if exists messages_body_length;
alter table public.messages add constraint messages_body_length
  check (char_length(btrim(body)) between 1 and 2000) not valid;

create or replace function public.guard_message()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  v_owner uuid;
  v_status text;
  v_started int;
begin
  if auth.role() is distinct from 'authenticated' and auth.role() is distinct from 'anon' then
    return new;
  end if;
  new.read := false;
  new.created_at := now();
  if public.is_admin() then
    return new;
  end if;

  if not public.has_confirmed_account() then
    raise exception 'Please confirm your email before sending messages.';
  end if;
  if new.recipient_id = new.sender_id then
    raise exception 'You cannot message yourself.';
  end if;

  select user_id, status into v_owner, v_status from listings where id = new.listing_id;
  if not found then
    raise exception 'That listing no longer exists.';
  end if;
  if v_owner <> new.sender_id and v_owner <> new.recipient_id then
    raise exception 'Messages must be between a buyer and the seller.';
  end if;

  -- A new conversation: only a buyer can start one, and only on a live listing
  if not exists (
       select 1 from messages m
       where m.listing_id = new.listing_id
         and ((m.sender_id = new.sender_id and m.recipient_id = new.recipient_id)
           or (m.sender_id = new.recipient_id and m.recipient_id = new.sender_id)))
     and not exists (
       select 1 from offers o
       where o.listing_id = new.listing_id and o.buyer_id in (new.sender_id, new.recipient_id)) then
    if new.recipient_id <> v_owner then
      raise exception 'Only a buyer can start a conversation about a listing.';
    end if;
    if v_status <> 'active' then
      raise exception 'This listing is not taking new messages.';
    end if;
    select count(*) into v_started
    from messages m
    where m.sender_id = new.sender_id and m.created_at > now() - interval '1 day'
      and not exists (
        select 1 from messages e
        where e.listing_id = m.listing_id and e.created_at < m.created_at
          and ((e.sender_id = m.sender_id and e.recipient_id = m.recipient_id)
            or (e.sender_id = m.recipient_id and e.recipient_id = m.sender_id)));
    if v_started >= 10 then
      raise exception 'You have started a lot of new conversations today. Please try again tomorrow.';
    end if;
  end if;

  if (select count(*) from messages
      where sender_id = new.sender_id and created_at > now() - interval '1 hour') >= 30 then
    raise exception 'You have sent a lot of messages. Please try again in an hour.';
  end if;
  return new;
end $$;

drop trigger if exists guard_message on public.messages;
create trigger guard_message before insert on public.messages
  for each row execute function public.guard_message();

-- Recipients can mark messages read (and change nothing else)
revoke all on public.messages from anon;
revoke update, delete, truncate, references, trigger on public.messages from authenticated;
grant update (read) on public.messages to authenticated;
drop policy if exists "Recipients can mark messages read" on public.messages;
create policy "Recipients can mark messages read" on public.messages
  for update to authenticated
  using (auth.uid() = recipient_id) with check (auth.uid() = recipient_id);

-- Live updates in an open conversation (Realtime still applies the select policy)
do $$
begin
  if not exists (select 1 from pg_publication_tables
                 where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = 'messages') then
    alter publication supabase_realtime add table public.messages;
  end if;
end $$;

revoke execute on function public.guard_offer() from public, anon, authenticated;
revoke execute on function public.guard_message() from public, anon, authenticated;
