-- Par Value schema v13 — Contact Us / support inbox

create or replace function public.is_admin()
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.profiles where id = auth.uid() and is_admin = true)
$$;

create table if not exists public.support_threads (
  id              uuid primary key default gen_random_uuid(),
  user_id         uuid not null references public.profiles(id) on delete cascade,
  category        text not null check (category in ('account', 'issue', 'general')),
  subject         text not null check (char_length(btrim(subject)) between 1 and 150),
  status          text not null default 'open' check (status in ('open', 'closed')),
  created_at      timestamptz not null default now(),
  last_message_at timestamptz not null default now()
);

create table if not exists public.support_messages (
  id         uuid primary key default gen_random_uuid(),
  thread_id  uuid not null references public.support_threads(id) on delete cascade,
  sender_id  uuid references public.profiles(id) on delete set null,
  from_admin boolean not null default false,
  body       text not null check (char_length(btrim(body)) between 1 and 4000),
  read       boolean not null default false,
  emailed_at timestamptz,
  created_at timestamptz not null default now()
);

create index if not exists support_threads_user on public.support_threads (user_id);
create index if not exists support_messages_thread on public.support_messages (thread_id, created_at);

alter table public.support_threads enable row level security;
alter table public.support_messages enable row level security;

-- Signed-in users only, and only the columns the app is meant to write
revoke all on public.support_threads, public.support_messages from anon, authenticated;
grant select on public.support_threads, public.support_messages to authenticated;
grant insert (user_id, category, subject) on public.support_threads to authenticated;
grant update (status) on public.support_threads to authenticated;
grant insert (thread_id, sender_id, from_admin, body) on public.support_messages to authenticated;

create policy "Own or admin: view support threads" on public.support_threads
  for select to authenticated using (user_id = auth.uid() or public.is_admin());

create policy "Users open their own support threads" on public.support_threads
  for insert to authenticated with check (user_id = auth.uid());

create policy "Admins change support thread status" on public.support_threads
  for update to authenticated using (public.is_admin()) with check (public.is_admin());

create policy "Own or admin: view support messages" on public.support_messages
  for select to authenticated using (
    public.is_admin()
    or exists (select 1 from public.support_threads t where t.id = thread_id and t.user_id = auth.uid())
  );

create policy "Send support messages" on public.support_messages
  for insert to authenticated with check (
    sender_id = auth.uid() and (
      (from_admin and public.is_admin())
      or (not from_admin and exists (
        select 1 from public.support_threads t where t.id = thread_id and t.user_id = auth.uid()))
    )
  );

-- Open a thread and its first message together
create or replace function public.create_support_thread(p_category text, p_subject text, p_body text)
returns uuid language plpgsql security invoker set search_path = public as $$
declare new_id uuid;
begin
  insert into support_threads (user_id, category, subject)
  values (auth.uid(), p_category, btrim(p_subject))
  returning id into new_id;

  insert into support_messages (thread_id, sender_id, from_admin, body)
  values (new_id, auth.uid(), false, btrim(p_body));

  return new_id;
end $$;

-- Mark the other side's messages as read
create or replace function public.mark_support_read(p_thread uuid, p_as_admin boolean)
returns void language plpgsql security definer set search_path = public as $$
begin
  if p_as_admin then
    if not public.is_admin() then return; end if;
  elsif not exists (select 1 from support_threads where id = p_thread and user_id = auth.uid()) then
    return;
  end if;

  update support_messages set read = true
  where thread_id = p_thread and read = false and from_admin = (not p_as_admin);
end $$;

revoke execute on function public.create_support_thread(text, text, text) from public, anon;
revoke execute on function public.mark_support_read(uuid, boolean) from public, anon;
grant execute on function public.create_support_thread(text, text, text) to authenticated;
grant execute on function public.mark_support_read(uuid, boolean) to authenticated;

-- Limit how many messages (and therefore emails) one user can generate
create or replace function public.support_rate_limit()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if not new.from_admin and (
    select count(*) from support_messages
    where sender_id = new.sender_id and not from_admin and created_at > now() - interval '1 hour'
  ) >= 20 then
    raise exception 'You have sent a lot of messages. Please try again in an hour.';
  end if;
  return new;
end $$;

drop trigger if exists support_rate_limit on public.support_messages;
create trigger support_rate_limit before insert on public.support_messages
  for each row execute function public.support_rate_limit();

-- Keep the thread current, reopen it on a user reply, and send the email
create or replace function public.support_message_after_insert()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  update support_threads
  set last_message_at = new.created_at,
      status = case when new.from_admin then status else 'open' end
  where id = new.thread_id;

  -- No key needed: the function only accepts a message id and emails each message once
  perform net.http_post(
    url := 'https://cbbqrnrqlghvtzsfpdzx.supabase.co/functions/v1/notify-support-message',
    headers := jsonb_build_object('Content-Type', 'application/json'),
    body := jsonb_build_object('id', new.id)
  );
  return new;
end $$;

drop trigger if exists support_message_after_insert on public.support_messages;
create trigger support_message_after_insert after insert on public.support_messages
  for each row execute function public.support_message_after_insert();

-- Live updates
alter publication supabase_realtime add table public.support_threads, public.support_messages;
