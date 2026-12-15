-- Kyberheart datapad cloud sync. Run once in Supabase SQL Editor
-- (project yzbaurqgmaboyqfxdozr, same project/login as Twilight Sword app).
create table if not exists public.kyberheart_saves (
  user_id uuid primary key references auth.users (id) on delete cascade,
  data jsonb not null default '{}'::jsonb,
  updated_at timestamptz not null default now()
);
alter table public.kyberheart_saves enable row level security;
drop policy if exists "kyberheart own save" on public.kyberheart_saves;
create policy "kyberheart own save" on public.kyberheart_saves
  for all to authenticated
  using (auth.uid() = user_id)
  with check (auth.uid() = user_id);
grant select, insert, update, delete on public.kyberheart_saves to authenticated;
