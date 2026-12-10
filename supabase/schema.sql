-- Fair Share: database setup for Supabase.
-- Paste all of this into Supabase > SQL Editor > New query, then press Run.
-- Friends sign in anonymously (no email needed). Turn on: Authentication > Sign In / Providers > Anonymous sign-ins.
--
-- Privacy promise: nobody can read anyone's budget, not even their own and not the trip admin.
-- The only way budgets are used is through trip_verdict() and pool_plan(), which run inside the database
-- and return "fits" / "doesn't fit", or the pooling plan once every member has agreed to pool.

create extension if not exists pgcrypto;

-- ---------- tables ----------
create table if not exists public.trips (
  id uuid primary key default gen_random_uuid(),
  name text not null default '',
  date_from date,
  date_to date,
  nights int not null default 3 check (nights between 1 and 60),
  currency text not null default '$',
  plan jsonb not null default '[]'::jsonb,          -- cost categories and options
  cover_url text,
  invite_code text not null unique default encode(gen_random_bytes(6), 'hex'),
  created_by uuid not null default auth.uid(),
  created_at timestamptz not null default now()
);

create table if not exists public.members (
  trip_id uuid not null references public.trips(id) on delete cascade,
  user_id uuid not null,
  name text not null check (length(name) between 1 and 40),
  role text not null default 'member' check (role in ('admin','co-admin','member')),
  status text check (status in ('in','maybe','out')),
  subgroup text not null default '',
  deposit_paid boolean not null default false,
  has_budget boolean not null default false,       -- set by set_budget(); the amount itself is never readable
  pool_consent boolean not null default false,
  joined_at timestamptz not null default now(),
  primary key (trip_id, user_id)
);

-- No select policy exists on this table: rows can only be written through set_budget().
create table if not exists public.budgets (
  trip_id uuid not null references public.trips(id) on delete cascade,
  user_id uuid not null,
  amount numeric(12,2) not null check (amount >= 0),
  updated_at timestamptz not null default now(),
  primary key (trip_id, user_id)
);

create table if not exists public.expenses (
  id uuid primary key default gen_random_uuid(),
  trip_id uuid not null references public.trips(id) on delete cascade,
  kind text not null default 'exp' check (kind in ('exp','personal','refund','settle','cover')),
  data jsonb not null,                               -- description, amounts, payers, split, items, currency
  status text not null default 'ok' check (status in ('ok','pending')),
  created_by uuid not null default auth.uid(),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create table if not exists public.polls (
  id uuid primary key default gen_random_uuid(),
  trip_id uuid not null references public.trips(id) on delete cascade,
  question text not null,
  options jsonb not null,                            -- [{id, text}]
  created_by uuid not null default auth.uid(),
  created_at timestamptz not null default now()
);

create table if not exists public.votes (
  poll_id uuid not null references public.polls(id) on delete cascade,
  option_id text not null,
  user_id uuid not null default auth.uid(),
  answer text not null check (answer in ('in','maybe','out')),
  primary key (poll_id, option_id, user_id)
);

create table if not exists public.messages (
  id uuid primary key default gen_random_uuid(),
  trip_id uuid not null references public.trips(id) on delete cascade,
  user_id uuid not null default auth.uid(),
  body text not null check (length(body) between 1 and 1000),
  is_announcement boolean not null default false,
  created_at timestamptz not null default now()
);

create index if not exists members_user_idx on public.members(user_id);
create index if not exists expenses_trip_idx on public.expenses(trip_id);
create index if not exists messages_trip_idx on public.messages(trip_id, created_at);

-- ---------- helper checks ----------
create or replace function public.is_member(t uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from members where trip_id = t and user_id = auth.uid());
$$;

create or replace function public.is_admin(t uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from members where trip_id = t and user_id = auth.uid() and role in ('admin','co-admin'));
$$;

-- ---------- row level security ----------
alter table public.trips    enable row level security;
alter table public.members  enable row level security;
alter table public.budgets  enable row level security;
alter table public.expenses enable row level security;
alter table public.polls    enable row level security;
alter table public.votes    enable row level security;
alter table public.messages enable row level security;

drop policy if exists trips_read on public.trips;
create policy trips_read on public.trips for select using (is_member(id) or created_by = auth.uid());
drop policy if exists trips_insert on public.trips;
create policy trips_insert on public.trips for insert with check (created_by = auth.uid());
drop policy if exists trips_update on public.trips;
create policy trips_update on public.trips for update using (is_admin(id));
drop policy if exists trips_delete on public.trips;
create policy trips_delete on public.trips for delete using (exists (select 1 from members m where m.trip_id = id and m.user_id = auth.uid() and m.role = 'admin'));

drop policy if exists members_read on public.members;
create policy members_read on public.members for select using (is_member(trip_id));
-- Each person edits their own row (status, subgroup); admins edit anyone's row.
drop policy if exists members_update on public.members;
create policy members_update on public.members for update using (user_id = auth.uid() or is_admin(trip_id));
drop policy if exists members_delete on public.members;
create policy members_delete on public.members for delete using (user_id = auth.uid() or is_admin(trip_id));
-- Inserts happen only through create_trip() and join_trip().

-- budgets: intentionally no policies at all, so the table is unreadable and unwritable from the app.

drop policy if exists expenses_all on public.expenses;
create policy expenses_all on public.expenses for all using (is_member(trip_id)) with check (is_member(trip_id));

drop policy if exists polls_all on public.polls;
create policy polls_all on public.polls for all using (is_member(trip_id)) with check (is_member(trip_id));

drop policy if exists votes_read on public.votes;
create policy votes_read on public.votes for select using (is_member((select trip_id from polls p where p.id = poll_id)));
drop policy if exists votes_write on public.votes;
create policy votes_write on public.votes for all using (user_id = auth.uid()) with check (user_id = auth.uid() and is_member((select trip_id from polls p where p.id = poll_id)));

drop policy if exists messages_read on public.messages;
create policy messages_read on public.messages for select using (is_member(trip_id));
drop policy if exists messages_insert on public.messages;
create policy messages_insert on public.messages for insert with check (user_id = auth.uid() and is_member(trip_id) and (not is_announcement or is_admin(trip_id)));
drop policy if exists messages_delete on public.messages;
create policy messages_delete on public.messages for delete using (user_id = auth.uid() or is_admin(trip_id));

-- Members may not promote themselves: only admins change roles.
create or replace function public.guard_member_update() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if new.role <> old.role and not is_admin(old.trip_id) then
    raise exception 'Only admins can change roles';
  end if;
  if new.has_budget <> old.has_budget and current_setting('fairshare.internal', true) is distinct from 'on' then
    new.has_budget := old.has_budget;
  end if;
  -- Only you can agree to pool for yourself.
  if new.pool_consent <> old.pool_consent and old.user_id <> auth.uid()
     and current_setting('fairshare.internal', true) is distinct from 'on' then
    new.pool_consent := old.pool_consent;
  end if;
  return new;
end $$;
drop trigger if exists members_guard on public.members;
create trigger members_guard before update on public.members for each row execute function guard_member_update();

-- ---------- actions the app calls ----------
create or replace function public.create_trip(trip_name text, my_name text) returns public.trips
language plpgsql security definer set search_path = public as $$
declare t trips;
begin
  if auth.uid() is null then raise exception 'Sign in first'; end if;
  insert into trips(name, created_by) values (coalesce(trip_name, ''), auth.uid()) returning * into t;
  insert into members(trip_id, user_id, name, role, status) values (t.id, auth.uid(), my_name, 'admin', 'in');
  return t;
end $$;

create or replace function public.join_trip(code text, my_name text) returns uuid
language plpgsql security definer set search_path = public as $$
declare t uuid;
begin
  if auth.uid() is null then raise exception 'Sign in first'; end if;
  select id into t from trips where invite_code = code;
  if t is null then raise exception 'That invite link is not valid'; end if;
  insert into members(trip_id, user_id, name) values (t, auth.uid(), my_name)
    on conflict (trip_id, user_id) do update set name = excluded.name;
  return t;
end $$;

create or replace function public.set_budget(t uuid, amount numeric) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not is_member(t) then raise exception 'Not in this trip'; end if;
  if amount is null or amount < 0 then raise exception 'Enter an amount'; end if;
  insert into budgets(trip_id, user_id, amount) values (t, auth.uid(), amount)
    on conflict (trip_id, user_id) do update set amount = excluded.amount, updated_at = now();
  perform set_config('fairshare.internal', 'on', true);
  update members set has_budget = true, pool_consent = false where trip_id = t and user_id = auth.uid();
  update members set pool_consent = false where trip_id = t;   -- a changed budget needs fresh consent
end $$;

-- Returns 'wait' until every member going has a budget, then 'ok' or 'no'. Never a number.
create or replace function public.trip_verdict(t uuid, price numeric) returns text
language plpgsql stable security definer set search_path = public as $$
declare going int; answered int; lowest numeric;
begin
  if not is_member(t) then raise exception 'Not in this trip'; end if;
  select count(*), count(b.user_id), min(b.amount) into going, answered, lowest
  from members m left join budgets b on b.trip_id = m.trip_id and b.user_id = m.user_id
  where m.trip_id = t and coalesce(m.status, '') <> 'out';
  if going = 0 or answered < going then return 'wait'; end if;
  return case when price <= lowest then 'ok' else 'no' end;
end $$;

-- Pooling reveals who is short, so it only answers once every member going has agreed.
create or replace function public.agree_to_pool(t uuid) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not is_member(t) then raise exception 'Not in this trip'; end if;
  update members set pool_consent = true where trip_id = t and user_id = auth.uid();
end $$;

create or replace function public.pool_plan(t uuid, price numeric)
returns table(lender uuid, borrower uuid, amount numeric)
language plpgsql stable security definer set search_path = public as $$
declare total numeric; going int; missing int;
begin
  if not is_member(t) then raise exception 'Not in this trip'; end if;
  select count(*), count(*) filter (where not m.pool_consent or b.user_id is null), sum(b.amount)
    into going, missing, total
  from members m left join budgets b on b.trip_id = m.trip_id and b.user_id = m.user_id
  where m.trip_id = t and coalesce(m.status, '') <> 'out';
  if missing > 0 then raise exception 'Everyone going has to agree to pool first'; end if;
  if total < price * going then return; end if;
  -- greedy match: biggest spare covers biggest shortfall
  return query
  with s as (
    select b.user_id, b.amount - price as diff from members m join budgets b using (trip_id, user_id)
    where m.trip_id = t and coalesce(m.status, '') <> 'out'
  ),
  lenders as (select user_id, diff as spare, sum(diff) over (order by diff desc, user_id) as hi from s where diff > 0),
  borrowers as (select user_id, -diff as need, sum(-diff) over (order by diff asc, user_id) as hi from s where diff < 0),
  l2 as (select user_id, hi - spare as lo, hi from lenders),
  b2 as (select user_id, hi - need as lo, hi from borrowers)
  select l2.user_id, b2.user_id, round(least(l2.hi, b2.hi) - greatest(l2.lo, b2.lo), 2)
  from l2 join b2 on least(l2.hi, b2.hi) > greatest(l2.lo, b2.lo) + 0.004;
end $$;

grant execute on function public.create_trip(text, text), public.join_trip(text, text), public.set_budget(uuid, numeric),
  public.trip_verdict(uuid, numeric), public.agree_to_pool(uuid), public.pool_plan(uuid, numeric) to authenticated;
revoke all on public.budgets from anon, authenticated;

-- Live updates for chat, expenses, votes and members.
do $$ begin
  begin alter publication supabase_realtime add table public.messages; exception when others then null; end;
  begin alter publication supabase_realtime add table public.expenses; exception when others then null; end;
  begin alter publication supabase_realtime add table public.votes;    exception when others then null; end;
  begin alter publication supabase_realtime add table public.members;  exception when others then null; end;
end $$;
grant usage on schema public to authenticated;
grant select, insert, update, delete on public.trips, public.members, public.expenses, public.polls, public.votes, public.messages to authenticated;
revoke all on public.budgets from anon, authenticated;
