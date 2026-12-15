-- Fair Share: reminders, nudges and phone notifications.
-- Run once in Supabase SQL Editor, AFTER devices.sql. Safe to run again. Free: it only adds tables and functions.
--
-- 1. Nudges: a friend taps "Remind" next to someone (no budget yet, hasn't said In/Maybe/Can't, owes money...).
--    The nudge is stored here and shows in that person's app (bell icon) and as a phone notification on Android.
--    Nudges never contain anyone's budget. Limits: same person + same reminder once every 6 hours, 40 per sender a day.
-- 2. Inbox key: the Android app checks for new notifications in the background (about every 30 minutes).
--    It can't use the app's sign-in for that, so each person gets a long random key that can only read their own
--    notification texts (nothing else) through inbox_poll().

create table if not exists public.nudges (
  id uuid primary key default gen_random_uuid(),
  trip_id uuid not null references public.trips(id) on delete cascade,
  from_user uuid not null,
  to_user uuid not null,
  kind text not null check (kind in ('budget','status','vote','pay','deposit','pool','upi','other')),
  body text not null check (length(body) between 1 and 300),
  created_at timestamptz not null default now(),
  seen_at timestamptz
);
create index if not exists nudges_to_idx on public.nudges(to_user, created_at desc);
create index if not exists nudges_from_idx on public.nudges(from_user, created_at desc);
alter table public.nudges enable row level security;
revoke all on public.nudges from anon, authenticated;
grant select on public.nudges to authenticated;
grant update (seen_at) on public.nudges to authenticated;
drop policy if exists nudges_read on public.nudges;
create policy nudges_read on public.nudges for select using (to_user = public.me() or from_user = public.me());
drop policy if exists nudges_seen on public.nudges;
create policy nudges_seen on public.nudges for update using (to_user = public.me()) with check (to_user = public.me());

-- Send a reminder to one or more people in a trip. Returns how many were sent (skipped ones were nudged recently).
create or replace function public.send_nudge(t uuid, to_users uuid[], kind text, body text) returns int
language plpgsql volatile security definer set search_path = public as $$
declare u uuid; n int := 0; today_count int;
begin
  if not is_member(t) then raise exception 'Not in this trip'; end if;
  body := btrim(coalesce(body, ''));
  if length(body) < 1 or length(body) > 300 then raise exception 'Write a short reminder'; end if;
  select count(*) into today_count from nudges where from_user = me() and created_at > now() - interval '1 day';
  foreach u in array coalesce(to_users, '{}') loop
    continue when u = me();
    continue when not exists (select 1 from members m where m.trip_id = t and m.user_id = u);
    continue when exists (select 1 from nudges z where z.trip_id = t and z.from_user = me() and z.to_user = u
                            and z.kind = send_nudge.kind and z.created_at > now() - interval '6 hours');
    if today_count + n >= 40 then raise exception 'That''s a lot of reminders for one day. Try again tomorrow.'; end if;
    insert into nudges(trip_id, from_user, to_user, kind, body) values (t, me(), u, send_nudge.kind, body);
    n := n + 1;
  end loop;
  return n;
end $$;

-- The newest reminders for me, with who sent them and the trip name.
create or replace function public.my_nudges() returns table(id uuid, trip_id uuid, trip_name text, from_name text, kind text, body text, created_at timestamptz, seen_at timestamptz)
language sql stable security definer set search_path = public as $$
  select z.id, z.trip_id, tr.name, coalesce(m.name, 'A friend'), z.kind, z.body, z.created_at, z.seen_at
  from nudges z join trips tr on tr.id = z.trip_id
  left join members m on m.trip_id = z.trip_id and m.user_id = z.from_user
  where z.to_user = me() and z.created_at > now() - interval '30 days'
  order by z.created_at desc limit 50;
$$;

create or replace function public.mark_nudges_seen() returns void
language sql volatile security definer set search_path = public as $$
  update nudges set seen_at = now() where to_user = me() and seen_at is null;
$$;

-- ---------- background notifications for the Android app ----------
create table if not exists public.inbox_keys (
  person_uid uuid primary key,
  key text not null unique,
  created_at timestamptz not null default now()
);
alter table public.inbox_keys enable row level security;   -- no policies: unreadable from the app
revoke all on public.inbox_keys from anon, authenticated;

-- My inbox key (made the first time). Only ever shown to this person's own app.
create or replace function public.inbox_key() returns text
language plpgsql volatile security definer set search_path = public as $$
declare k text;
begin
  if auth.uid() is null then raise exception 'Sign in first'; end if;
  select i.key into k from inbox_keys i where i.person_uid = me();
  if k is null then
    k := replace(gen_random_uuid()::text, '-', '') || replace(gen_random_uuid()::text, '-', '');   -- 64 random hex characters
    insert into inbox_keys(person_uid, key) values (me(), k) on conflict (person_uid) do nothing;
    select i.key into k from inbox_keys i where i.person_uid = me();
  end if;
  return k;
end $$;

-- What the phone should show as notifications. id is stable so the phone never shows the same thing twice.
--   nudge-*   reminders friends sent (not yet seen in the app)
--   note-*    new announcements from the trip admin
--   exp-*     new shared expenses someone else added that include me
--   budget-*  once a day: I still haven't added my budget (only after I've been in the trip for 20 hours)
--   soon-*    the trip starts in 7 days / tomorrow
create or replace function public.inbox_poll(k text, since timestamptz) returns table(id text, trip_id uuid, title text, body text, at timestamptz)
language plpgsql stable security definer set search_path = public as $$
declare p uuid; s timestamptz := greatest(coalesce(since, now() - interval '1 day'), now() - interval '3 days');
begin
  select i.person_uid into p from inbox_keys i where i.key = k;
  if p is null or length(coalesce(k, '')) < 40 then return; end if;
  return query
  select 'nudge-' || z.id::text, z.trip_id, coalesce(m.name, 'A friend') || ' · ' || coalesce(nullif(tr.name, ''), 'Trip'), z.body, z.created_at
    from nudges z join trips tr on tr.id = z.trip_id
    left join members m on m.trip_id = z.trip_id and m.user_id = z.from_user
    where z.to_user = p and z.seen_at is null and z.created_at > s
  union all
  select 'note-' || g.id::text, g.trip_id, 'Announcement · ' || coalesce(nullif(tr.name, ''), 'Trip'), left(g.body, 200), g.created_at
    from messages g join trips tr on tr.id = g.trip_id
    join members me_m on me_m.trip_id = g.trip_id and me_m.user_id = p
    where g.is_announcement and g.user_id <> p and g.created_at > s
  union all
  select 'exp-' || x.id::text, x.trip_id, coalesce(m.name, 'Someone') || ' added an expense · ' || coalesce(nullif(tr.name, ''), 'Trip'),
         coalesce(nullif(x.data->>'w', ''), 'Expense') || ' · ' || tr.currency ||
         coalesce(rtrim(to_char(round((x.data->>'oa')::numeric, 2), 'FM999,999,990.99'), '.'), '') ||
         case when x.status = 'pending' then ' · needs approval' else '' end, x.created_at
    from expenses x join trips tr on tr.id = x.trip_id
    join members me_m on me_m.trip_id = x.trip_id and me_m.user_id = p
    left join members m on m.trip_id = x.trip_id and m.user_id = x.created_by
    where x.kind in ('exp', 'refund') and x.created_by <> p and x.created_at > s
      and (x.data->'split'->'parts' ? p::text or x.data->'split'->>'type' = 'items')
  union all
  select 'budget-' || mm.trip_id::text || '-' || current_date::text, mm.trip_id, coalesce(nullif(tr.name, ''), 'Your trip'),
         'You haven''t added your budget yet. It stays private: the group only sees if the plan fits everyone.', now()
    from members mm join trips tr on tr.id = mm.trip_id
    where mm.user_id = p and not mm.has_budget and coalesce(mm.status, '') <> 'out'
      and mm.joined_at < now() - interval '20 hours' and (tr.date_from is null or tr.date_from >= current_date)
  union all
  select 'soon-' || tr.id::text || '-' || (tr.date_from - current_date)::text, tr.id, coalesce(nullif(tr.name, ''), 'Your trip'),
         case when tr.date_from - current_date = 1 then 'Starts tomorrow! Check the plan and who has paid what.'
              else 'Starts in a week. Lock in your budget and settle any deposits.' end, now()
    from trips tr join members mm on mm.trip_id = tr.id and mm.user_id = p
    where tr.date_from - current_date in (1, 7) and coalesce(mm.status, '') <> 'out'
  order by 5 desc
  limit 20;
end $$;

-- Stop background notifications on a device by giving this person a fresh key (old key stops working).
create or replace function public.reset_inbox_key() returns void
language sql volatile security definer set search_path = public as $$
  delete from inbox_keys where person_uid = me();
$$;

revoke all on function public.send_nudge(uuid, uuid[], text, text), public.my_nudges(), public.mark_nudges_seen(),
  public.inbox_key(), public.reset_inbox_key(), public.inbox_poll(text, timestamptz) from public;
grant execute on function public.send_nudge(uuid, uuid[], text, text), public.my_nudges(), public.mark_nudges_seen(),
  public.inbox_key(), public.reset_inbox_key() to authenticated;
grant execute on function public.inbox_poll(text, timestamptz) to anon, authenticated;

do $$ begin
  begin alter publication supabase_realtime add table public.nudges; exception when others then null; end;
end $$;
