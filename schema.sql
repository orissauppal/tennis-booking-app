-- =====================================================================
-- Court Board — Supabase schema
-- Paste this whole file into Supabase > SQL Editor > Run (safe to run once).
-- =====================================================================

create extension if not exists btree_gist;

-- ---------------------------------------------------------------------
-- Club settings (single row) — editable from the Admin tab
-- ---------------------------------------------------------------------
create table public.club_settings (
  id                      int primary key default 1 check (id = 1),
  join_code               text not null default substr(md5(random()::text), 1, 8),
  max_advance_days        int  not null default 14,
  max_upcoming_per_member int  not null default 3,
  max_minutes             int  not null default 120,
  updated_at              timestamptz not null default now()
);
insert into public.club_settings default values;

-- ---------------------------------------------------------------------
-- Profiles (one per signed-in person). Email stays private in auth.users.
-- ---------------------------------------------------------------------
create table public.profiles (
  id           uuid primary key references auth.users(id) on delete cascade,
  display_name text not null default '',
  is_member    boolean not null default false,
  is_admin     boolean not null default false,
  created_at   timestamptz not null default now()
);

create or replace function public.handle_new_user()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  insert into public.profiles (id) values (new.id) on conflict do nothing;
  return new;
end $$;

create trigger on_auth_user_created
  after insert on auth.users
  for each row execute function public.handle_new_user();

-- ---------------------------------------------------------------------
-- Courts
-- ---------------------------------------------------------------------
create table public.courts (
  id      uuid primary key default gen_random_uuid(),
  name    text not null,
  surface text not null check (surface in ('clay','turf','hard')),
  sort    int  not null default 0,
  active  boolean not null default true
);

insert into public.courts (name, surface, sort) values
  ('Court 1', 'clay', 1),
  ('Court 2', 'clay', 2),
  ('Court 3', 'turf', 3),
  ('Court 4', 'turf', 4),
  ('Court 5', 'turf', 5),
  ('Court 6', 'turf', 6),
  ('Court 7', 'turf', 7);

-- ---------------------------------------------------------------------
-- Bookings (and admin "blocks" such as maintenance, coaching, events)
-- The exclusion constraint makes double-booking impossible at the database
-- level, no matter how many people tap at the same moment.
-- ---------------------------------------------------------------------
create table public.bookings (
  id                  uuid primary key default gen_random_uuid(),
  court_id            uuid not null references public.courts(id) on delete cascade,
  user_id             uuid references public.profiles(id) on delete cascade,
  kind                text not null default 'booking' check (kind in ('booking','block')),
  starts_at           timestamptz not null,
  ends_at             timestamptz not null,
  note                text check (char_length(note) <= 80),
  looking_for_players boolean not null default false,
  created_at          timestamptz not null default now(),
  check (ends_at > starts_at),
  check (kind = 'block' or user_id is not null),
  exclude using gist (court_id with =, tstzrange(starts_at, ends_at) with &&)
);
create index bookings_starts_at_idx on public.bookings (starts_at);
create index bookings_user_idx on public.bookings (user_id);

create table public.booking_players (
  booking_id uuid not null references public.bookings(id) on delete cascade,
  user_id    uuid not null references public.profiles(id) on delete cascade,
  joined_at  timestamptz not null default now(),
  primary key (booking_id, user_id)
);

-- ---------------------------------------------------------------------
-- Helpers
-- ---------------------------------------------------------------------
create or replace function public.is_member()
returns boolean language sql stable security definer set search_path = public as $$
  select coalesce((select is_member from public.profiles where id = auth.uid()), false);
$$;

create or replace function public.is_admin()
returns boolean language sql stable security definer set search_path = public as $$
  select coalesce((select is_member and is_admin from public.profiles where id = auth.uid()), false);
$$;

-- ---------------------------------------------------------------------
-- Row level security: members can read; changes go through the functions
-- below (or the narrow policies listed) so the rules can't be bypassed.
-- ---------------------------------------------------------------------
alter table public.club_settings   enable row level security;
alter table public.profiles        enable row level security;
alter table public.courts          enable row level security;
alter table public.bookings        enable row level security;
alter table public.booking_players enable row level security;

revoke all on public.club_settings, public.profiles, public.courts,
              public.bookings, public.booking_players from anon;
revoke insert, update, delete on public.club_settings, public.profiles, public.courts,
              public.bookings, public.booking_players from authenticated;

grant update (join_code, max_advance_days, max_upcoming_per_member, max_minutes, updated_at)
  on public.club_settings to authenticated;
grant update (display_name) on public.profiles to authenticated;
grant update (note, looking_for_players) on public.bookings to authenticated;
grant delete on public.bookings to authenticated;

create policy "members read settings" on public.club_settings
  for select to authenticated using (public.is_member());
create policy "admins update settings" on public.club_settings
  for update to authenticated using (public.is_admin()) with check (public.is_admin());

create policy "members read profiles" on public.profiles
  for select to authenticated using (public.is_member() or id = auth.uid());
create policy "update own name" on public.profiles
  for update to authenticated using (id = auth.uid()) with check (id = auth.uid());

create policy "members read courts" on public.courts
  for select to authenticated using (public.is_member());

create policy "members read bookings" on public.bookings
  for select to authenticated using (public.is_member());
create policy "owner edits own booking" on public.bookings
  for update to authenticated
  using (public.is_member() and user_id = auth.uid())
  with check (user_id = auth.uid());
create policy "owner or admin cancels" on public.bookings
  for delete to authenticated
  using (public.is_member() and (user_id = auth.uid() or public.is_admin()));

create policy "members read players" on public.booking_players
  for select to authenticated using (public.is_member());

-- ---------------------------------------------------------------------
-- Join the club with the club code
-- ---------------------------------------------------------------------
create or replace function public.claim_membership(p_code text, p_name text)
returns void language plpgsql security definer set search_path = public as $$
declare v_code text;
begin
  if auth.uid() is null then raise exception 'Please sign in first.'; end if;
  select join_code into v_code from public.club_settings where id = 1;
  if v_code is null or length(trim(v_code)) = 0
     or lower(trim(coalesce(p_code, ''))) <> lower(trim(v_code)) then
    raise exception 'That club code is not right. Ask a committee member.';
  end if;
  if length(trim(coalesce(p_name, ''))) < 2 then
    raise exception 'Please enter your name.';
  end if;
  update public.profiles
     set is_member = true, display_name = left(trim(p_name), 40)
   where id = auth.uid();
end $$;

-- ---------------------------------------------------------------------
-- Book a court (all the club rules live here)
-- ---------------------------------------------------------------------
create or replace function public.book_court(
  p_court   uuid,
  p_start   timestamptz,
  p_minutes int,
  p_note    text default null,
  p_open    boolean default false
) returns uuid language plpgsql security definer set search_path = public as $$
declare
  s          public.club_settings;
  v_end      timestamptz;
  v_id       uuid;
  v_upcoming int;
begin
  if not public.is_member() then raise exception 'Members only.'; end if;
  select * into s from public.club_settings where id = 1;

  if p_minutes is null or p_minutes < 30 or p_minutes % 30 <> 0 or p_minutes > s.max_minutes then
    raise exception 'Bookings are in 30-minute steps, up to % minutes.', s.max_minutes;
  end if;
  if (date_part('epoch', p_start)::bigint % 1800) <> 0 then
    raise exception 'Bookings start on the hour or half hour.';
  end if;
  if p_start < now() - interval '30 minutes' then
    raise exception 'That slot has already passed.';
  end if;
  if p_start > now() + make_interval(days => s.max_advance_days) then
    raise exception 'You can book up to % days ahead.', s.max_advance_days;
  end if;
  if not exists (select 1 from public.courts where id = p_court and active) then
    raise exception 'That court is not available.';
  end if;

  if not public.is_admin() then
    select count(*) into v_upcoming from public.bookings
     where user_id = auth.uid() and kind = 'booking' and ends_at > now();
    if v_upcoming >= s.max_upcoming_per_member then
      raise exception 'You already have % upcoming bookings. Cancel one or play it first.',
        s.max_upcoming_per_member;
    end if;
  end if;

  v_end := p_start + make_interval(mins => p_minutes);
  insert into public.bookings (court_id, user_id, kind, starts_at, ends_at, note, looking_for_players)
  values (p_court, auth.uid(), 'booking', p_start, v_end,
          nullif(left(trim(coalesce(p_note, '')), 80), ''), coalesce(p_open, false))
  returning id into v_id;
  return v_id;
exception when exclusion_violation then
  raise exception 'Someone just booked that slot. Pick another.';
end $$;

-- ---------------------------------------------------------------------
-- Join / leave an open game (max 4 players including the host)
-- ---------------------------------------------------------------------
create or replace function public.join_booking(p_booking uuid)
returns void language plpgsql security definer set search_path = public as $$
declare b public.bookings; n int;
begin
  if not public.is_member() then raise exception 'Members only.'; end if;
  select * into b from public.bookings where id = p_booking for update;
  if not found or b.kind <> 'booking' then raise exception 'Booking not found.'; end if;
  if b.ends_at <= now() then raise exception 'That game has finished.'; end if;
  if not b.looking_for_players then raise exception 'This game is not open to new players.'; end if;
  if b.user_id = auth.uid() then raise exception 'You are already in this game.'; end if;
  select count(*) into n from public.booking_players where booking_id = p_booking;
  if n + 1 >= 4 then raise exception 'That game is full.'; end if;
  insert into public.booking_players (booking_id, user_id)
  values (p_booking, auth.uid()) on conflict do nothing;
end $$;

create or replace function public.leave_booking(p_booking uuid)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_member() then raise exception 'Members only.'; end if;
  delete from public.booking_players where booking_id = p_booking and user_id = auth.uid();
end $$;

-- ---------------------------------------------------------------------
-- Admin tools
-- ---------------------------------------------------------------------
create or replace function public.admin_block(
  p_courts uuid[], p_start timestamptz, p_end timestamptz, p_label text
) returns void language plpgsql security definer set search_path = public as $$
declare c uuid;
begin
  if not public.is_admin() then raise exception 'Admins only.'; end if;
  if p_end <= p_start then raise exception 'The end must be after the start.'; end if;
  if p_courts is null or array_length(p_courts, 1) is null then
    raise exception 'Choose at least one court.';
  end if;
  foreach c in array p_courts loop
    insert into public.bookings (court_id, user_id, kind, starts_at, ends_at, note)
    values (c, null, 'block', p_start, p_end, nullif(left(trim(coalesce(p_label, '')), 80), ''));
  end loop;
exception when exclusion_violation then
  raise exception 'That overlaps an existing booking. Cancel it first, then block the time.';
end $$;

create or replace function public.admin_set_member(p_user uuid, p_member boolean, p_admin boolean)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'Admins only.'; end if;
  if p_user = auth.uid() and (not p_member or not p_admin) then
    raise exception 'You cannot remove your own admin access.';
  end if;
  update public.profiles
     set is_member = p_member, is_admin = (p_member and p_admin)
   where id = p_user;
end $$;

revoke execute on all functions in schema public from public, anon;
grant execute on function
  public.is_member(), public.is_admin(),
  public.claim_membership(text, text),
  public.book_court(uuid, timestamptz, int, text, boolean),
  public.join_booking(uuid), public.leave_booking(uuid),
  public.admin_block(uuid[], timestamptz, timestamptz, text),
  public.admin_set_member(uuid, boolean, boolean)
to authenticated;

-- ---------------------------------------------------------------------
-- Live updates: everyone's grid refreshes the moment anyone books
-- ---------------------------------------------------------------------
alter publication supabase_realtime add table public.bookings, public.booking_players;
