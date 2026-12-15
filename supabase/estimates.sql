-- Fair Share: travel price estimates (fuel, train, bus, flight).
-- Run once in Supabase > SQL Editor. Only the trip-estimates Edge Function
-- (which uses the service role) can read or write these tables, so app users
-- can't see each other's searches or change the limits.

create table if not exists public.estimate_cache (
  key        text primary key,          -- e.g. "fares|pune|goa|2027-01-20|INR"
  body       jsonb not null,
  created_at timestamptz not null default now()
);

create table if not exists public.estimate_usage (
  user_id uuid not null,
  day     date not null default current_date,
  n       int  not null default 0,
  primary key (user_id, day)
);

alter table public.estimate_cache enable row level security;
alter table public.estimate_usage enable row level security;
-- No policies on purpose: anon and authenticated users get nothing.
revoke all on public.estimate_cache from anon, authenticated;
revoke all on public.estimate_usage from anon, authenticated;
grant all on public.estimate_cache, public.estimate_usage to service_role;

-- Counts one paid lookup for a user and says whether it's allowed.
create or replace function public.estimate_take(p_user uuid, p_limit int)
returns boolean language plpgsql security definer set search_path = public as $$
declare v int;
begin
  insert into estimate_usage(user_id, day, n) values (p_user, current_date, 1)
  on conflict (user_id, day) do update set n = estimate_usage.n + 1
  returning n into v;
  return v <= p_limit;
end $$;
revoke all on function public.estimate_take(uuid, int) from public, anon, authenticated;
grant execute on function public.estimate_take(uuid, int) to service_role;

-- Old cache rows and usage counters are cleaned up by the function itself.
