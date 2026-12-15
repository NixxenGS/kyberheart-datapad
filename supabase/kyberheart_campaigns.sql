-- =====================================================================
--  Kyberheart Datapad · GM campaign mode
--  Supabase project yzbaurqgmaboyqfxdozr (same project as kyberheart_saves)
--
--  Run in SQL Editor → New query → Run. Safe to run again.
--  Does not touch kyberheart_saves or auth settings.
--
--  kyberheart_campaigns         one row per campaign. Shared table state
--                               (Fear, revealed clocks, recaps) — every
--                               member reads, only the GM writes.
--  kyberheart_campaign_private  GM-only state (adversaries, hidden clocks,
--                               private notes). Players can never read it.
--  kyberheart_campaign_members  one row per person at the table. Each player
--                               writes only their own row (character choice
--                               + live sheet snapshot).
--
--  Joining goes through kyberheart_join_campaign (security definer), so a
--  wrong code reveals nothing and nobody can insert themselves directly.
-- =====================================================================

-- ---------------------------------------------------------------------
-- 1. Tables
-- ---------------------------------------------------------------------
create table if not exists public.kyberheart_campaigns (
  id          uuid primary key default gen_random_uuid(),
  gm_id       uuid not null references auth.users (id) on delete cascade,
  name        text not null check (char_length(name) between 1 and 80),
  join_code   text not null unique check (join_code ~ '^[A-Z0-9]{6}$'),
  fear        int  not null default 0 check (fear between 0 and 12),
  state       jsonb not null default '{}'::jsonb check (jsonb_typeof(state) = 'object' and pg_column_size(state) < 262144),
  rev         bigint not null default 1,          -- bumped on every change; drives live refresh + polling
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now()
);
create index if not exists kyberheart_campaigns_gm on public.kyberheart_campaigns (gm_id);

create table if not exists public.kyberheart_campaign_private (
  campaign_id uuid primary key references public.kyberheart_campaigns (id) on delete cascade,
  state       jsonb not null default '{}'::jsonb check (jsonb_typeof(state) = 'object' and pg_column_size(state) < 524288),
  updated_at  timestamptz not null default now()
);

create table if not exists public.kyberheart_campaign_members (
  campaign_id  uuid not null references public.kyberheart_campaigns (id) on delete cascade,
  user_id      uuid not null references auth.users (id) on delete cascade,
  role         text not null check (role in ('gm', 'player')),
  display_name text not null default 'Player' check (char_length(display_name) between 1 and 40),
  char_id      text check (char_length(char_id) <= 64),
  char_name    text check (char_length(char_name) <= 80),
  sheet        jsonb not null default '{}'::jsonb check (jsonb_typeof(sheet) = 'object' and pg_column_size(sheet) < 65536),
  joined_at    timestamptz not null default now(),
  updated_at   timestamptz not null default now(),
  primary key (campaign_id, user_id)
);
create index if not exists kyberheart_campaign_members_user on public.kyberheart_campaign_members (user_id);

-- ---------------------------------------------------------------------
-- 2. Helpers (security definer so policies don't recurse through RLS)
-- ---------------------------------------------------------------------
create or replace function public.kyberheart_is_member(cid uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.kyberheart_campaign_members m where m.campaign_id = cid and m.user_id = auth.uid());
$$;

create or replace function public.kyberheart_is_gm(cid uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.kyberheart_campaigns c where c.id = cid and c.gm_id = auth.uid());
$$;

create or replace function public.kyberheart_clean_name(p text) returns text
language sql immutable set search_path = public as $$
  select coalesce(nullif(left(regexp_replace(btrim(coalesce(p, '')), '\s+', ' ', 'g'), 40), ''), 'Player');
$$;

create or replace function public.kyberheart_new_code() returns text
language plpgsql volatile set search_path = public as $$
declare
  alphabet constant text := 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';  -- no 0/O or 1/I
  code text;
begin
  loop
    code := '';
    for i in 1..6 loop code := code || substr(alphabet, 1 + floor(random() * 32)::int, 1); end loop;
    exit when not exists (select 1 from public.kyberheart_campaigns where join_code = code);
  end loop;
  return code;
end $$;

-- ---------------------------------------------------------------------
-- 3. Triggers: timestamps + rev bump (so one Realtime row drives every screen)
-- ---------------------------------------------------------------------
create or replace function public.kyberheart_campaign_touch() returns trigger
language plpgsql set search_path = public as $$
begin
  if new.rev = old.rev then new.rev := old.rev + 1; end if;
  new.updated_at := now();
  return new;
end $$;

create or replace function public.kyberheart_touch() returns trigger
language plpgsql set search_path = public as $$
begin new.updated_at := now(); return new; end $$;

create or replace function public.kyberheart_member_bump() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  update public.kyberheart_campaigns set rev = rev + 1
   where id = case when tg_op = 'DELETE' then old.campaign_id else new.campaign_id end;
  return null;
end $$;

drop trigger if exists kyberheart_campaigns_touch on public.kyberheart_campaigns;
create trigger kyberheart_campaigns_touch before update on public.kyberheart_campaigns
  for each row execute function public.kyberheart_campaign_touch();
drop trigger if exists kyberheart_private_touch on public.kyberheart_campaign_private;
create trigger kyberheart_private_touch before update on public.kyberheart_campaign_private
  for each row execute function public.kyberheart_touch();
drop trigger if exists kyberheart_members_touch on public.kyberheart_campaign_members;
create trigger kyberheart_members_touch before update on public.kyberheart_campaign_members
  for each row execute function public.kyberheart_touch();
drop trigger if exists kyberheart_members_bump on public.kyberheart_campaign_members;
create trigger kyberheart_members_bump after insert or update or delete on public.kyberheart_campaign_members
  for each row execute function public.kyberheart_member_bump();

-- ---------------------------------------------------------------------
-- 4. Row-level security
-- ---------------------------------------------------------------------
alter table public.kyberheart_campaigns         enable row level security;
alter table public.kyberheart_campaign_private  enable row level security;
alter table public.kyberheart_campaign_members  enable row level security;

-- campaigns: members read; the GM renames, writes shared state, deletes
drop policy if exists kyberheart_campaigns_read on public.kyberheart_campaigns;
create policy kyberheart_campaigns_read on public.kyberheart_campaigns for select to authenticated
  using (public.kyberheart_is_member(id));
drop policy if exists kyberheart_campaigns_gm_update on public.kyberheart_campaigns;
create policy kyberheart_campaigns_gm_update on public.kyberheart_campaigns for update to authenticated
  using (gm_id = (select auth.uid())) with check (gm_id = (select auth.uid()));
drop policy if exists kyberheart_campaigns_gm_delete on public.kyberheart_campaigns;
create policy kyberheart_campaigns_gm_delete on public.kyberheart_campaigns for delete to authenticated
  using (gm_id = (select auth.uid()));

-- private state: the GM only, for reading and writing
drop policy if exists kyberheart_private_gm on public.kyberheart_campaign_private;
create policy kyberheart_private_gm on public.kyberheart_campaign_private for all to authenticated
  using (public.kyberheart_is_gm(campaign_id)) with check (public.kyberheart_is_gm(campaign_id));

-- members: members read the table; each person updates only their own row;
-- a player can leave, the GM can remove players
drop policy if exists kyberheart_members_read on public.kyberheart_campaign_members;
create policy kyberheart_members_read on public.kyberheart_campaign_members for select to authenticated
  using (public.kyberheart_is_member(campaign_id));
drop policy if exists kyberheart_members_own_update on public.kyberheart_campaign_members;
create policy kyberheart_members_own_update on public.kyberheart_campaign_members for update to authenticated
  using (user_id = (select auth.uid())) with check (user_id = (select auth.uid()));
drop policy if exists kyberheart_members_delete on public.kyberheart_campaign_members;
create policy kyberheart_members_delete on public.kyberheart_campaign_members for delete to authenticated
  using (role = 'player' and (user_id = (select auth.uid()) or public.kyberheart_is_gm(campaign_id)));

-- privileges: column lists keep gm_id, join_code, role and ids out of reach
revoke all on public.kyberheart_campaigns, public.kyberheart_campaign_private, public.kyberheart_campaign_members from anon, authenticated;
grant select, delete on public.kyberheart_campaigns to authenticated;
grant update (name, fear, state) on public.kyberheart_campaigns to authenticated;
grant select, update (state) on public.kyberheart_campaign_private to authenticated;
grant select, delete on public.kyberheart_campaign_members to authenticated;
grant update (display_name, char_id, char_name, sheet) on public.kyberheart_campaign_members to authenticated;

-- ---------------------------------------------------------------------
-- 5. Functions the app calls (supabase.rpc). Errors: 'kh_<reason>: message'
-- ---------------------------------------------------------------------
create or replace function public.kyberheart_me() returns uuid
language plpgsql stable set search_path = public as $$
declare u uuid := auth.uid();
begin
  if u is null then raise exception 'kh_auth: sign in first' using errcode = 'P0001'; end if;
  return u;
end $$;

create or replace function public.kyberheart_create_campaign(p_name text, p_display_name text default null) returns jsonb
language plpgsql security definer set search_path = public as $$
declare u uuid := public.kyberheart_me(); c public.kyberheart_campaigns;
begin
  if (select count(*) from public.kyberheart_campaigns where gm_id = u) >= 25 then
    raise exception 'kh_limit: you already run 25 campaigns' using errcode = 'P0001';
  end if;
  insert into public.kyberheart_campaigns (gm_id, name, join_code, state)
    values (u, coalesce(nullif(left(btrim(coalesce(p_name, '')), 80), ''), 'New campaign'), public.kyberheart_new_code(),
            '{"clocks": [], "notes": [], "show_fear": true, "auto_fear": false}'::jsonb)
    returning * into c;
  insert into public.kyberheart_campaign_private (campaign_id, state) values (c.id, '{"adversaries": [], "clocks": [], "notes": []}'::jsonb);
  insert into public.kyberheart_campaign_members (campaign_id, user_id, role, display_name)
    values (c.id, u, 'gm', public.kyberheart_clean_name(p_display_name));
  return jsonb_build_object('id', c.id, 'join_code', c.join_code);
end $$;

-- The only way into a campaign. A wrong code raises kh_not_found and reveals nothing.
create or replace function public.kyberheart_join_campaign(p_code text, p_display_name text default null) returns jsonb
language plpgsql security definer set search_path = public as $$
declare u uuid := public.kyberheart_me(); c public.kyberheart_campaigns; m public.kyberheart_campaign_members;
begin
  select * into c from public.kyberheart_campaigns where join_code = upper(btrim(coalesce(p_code, '')));
  if not found then raise exception 'kh_not_found: no campaign uses that code' using errcode = 'P0001'; end if;
  select * into m from public.kyberheart_campaign_members where campaign_id = c.id and user_id = u;
  if found then return jsonb_build_object('id', c.id, 'role', m.role, 'already', true); end if;
  if (select count(*) from public.kyberheart_campaign_members where campaign_id = c.id) >= 13 then
    raise exception 'kh_full: this campaign is full (12 players)' using errcode = 'P0001';
  end if;
  insert into public.kyberheart_campaign_members (campaign_id, user_id, role, display_name)
    values (c.id, u, 'player', public.kyberheart_clean_name(p_display_name));
  return jsonb_build_object('id', c.id, 'role', 'player', 'already', false);
end $$;

-- New code: the old code and every old invite link stop working.
create or replace function public.kyberheart_regen_code(p_campaign uuid) returns text
language plpgsql security definer set search_path = public as $$
declare code text;
begin
  perform public.kyberheart_me();
  if not public.kyberheart_is_gm(p_campaign) then raise exception 'kh_gm_only: only the GM can change the join code' using errcode = 'P0001'; end if;
  code := public.kyberheart_new_code();
  update public.kyberheart_campaigns set join_code = code where id = p_campaign;
  return code;
end $$;

-- Atomic Fear change. The GM can add or spend any amount; a player's datapad
-- may add exactly 1 (a roll with Fear) and only if the GM turned auto Fear on.
create or replace function public.kyberheart_add_fear(p_campaign uuid, p_delta int) returns int
language plpgsql security definer set search_path = public as $$
declare u uuid := public.kyberheart_me(); c public.kyberheart_campaigns; f int;
begin
  select * into c from public.kyberheart_campaigns where id = p_campaign;
  if not found or not public.kyberheart_is_member(p_campaign) then raise exception 'kh_not_member: you are not in this campaign' using errcode = 'P0001'; end if;
  if c.gm_id <> u and not (coalesce((c.state->>'auto_fear')::boolean, false) and p_delta = 1) then
    raise exception 'kh_gm_only: only the GM can change Fear' using errcode = 'P0001';
  end if;
  update public.kyberheart_campaigns set fear = least(12, greatest(0, fear + coalesce(p_delta, 0)))
   where id = p_campaign returning fear into f;
  return f;
end $$;

create or replace function public.kyberheart_my_campaigns() returns jsonb
language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(x order by x->>'updated_at' desc), '[]'::jsonb) from (
    select jsonb_build_object(
      'id', c.id, 'name', c.name, 'role', m.role, 'rev', c.rev, 'updated_at', c.updated_at,
      'join_code', case when m.role = 'gm' then c.join_code end,
      'gm_name', (select g.display_name from public.kyberheart_campaign_members g where g.campaign_id = c.id and g.role = 'gm' limit 1),
      'players', (select count(*) from public.kyberheart_campaign_members p where p.campaign_id = c.id and p.role = 'player'),
      'char_id', m.char_id, 'char_name', m.char_name,
      'auto_fear', coalesce((c.state->>'auto_fear')::boolean, false)
    ) as x
    from public.kyberheart_campaign_members m join public.kyberheart_campaigns c on c.id = m.campaign_id
    where m.user_id = auth.uid()
  ) s;
$$;

do $$
declare f text;
begin
  foreach f in array array['kyberheart_is_member(uuid)', 'kyberheart_is_gm(uuid)', 'kyberheart_clean_name(text)', 'kyberheart_new_code()',
    'kyberheart_me()', 'kyberheart_create_campaign(text,text)', 'kyberheart_join_campaign(text,text)', 'kyberheart_regen_code(uuid)',
    'kyberheart_add_fear(uuid,integer)', 'kyberheart_my_campaigns()'] loop
    execute format('revoke all on function public.%s from public, anon', f);
    execute format('grant execute on function public.%s to authenticated', f);
  end loop;
  foreach f in array array['kyberheart_campaign_touch()', 'kyberheart_touch()', 'kyberheart_member_bump()'] loop
    execute format('revoke all on function public.%s from public, anon, authenticated', f);
  end loop;
end $$;

-- ---------------------------------------------------------------------
-- 6. Realtime: members listen to their campaign row (rev bumps on any
--    shared or member change); the GM also listens to the private row.
-- ---------------------------------------------------------------------
do $$
declare t text;
begin
  if exists (select 1 from pg_publication where pubname = 'supabase_realtime') then
    foreach t in array array['kyberheart_campaigns', 'kyberheart_campaign_private'] loop
      if not exists (select 1 from pg_publication_tables where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = t) then
        execute format('alter publication supabase_realtime add table public.%I', t);
      end if;
    end loop;
  end if;
end $$;
