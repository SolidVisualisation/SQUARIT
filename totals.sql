-- SQUARIT: all-time totals shown on the main menu (games played, squares cleared).
-- Run once in Supabase: SQL Editor -> New query -> paste -> Run. Safe to run again.
create table if not exists public.squarit_totals (
  id int primary key default 1 check (id = 1),
  games bigint not null default 0,
  squares bigint not null default 0
);
insert into public.squarit_totals (id) values (1) on conflict do nothing;
alter table public.squarit_totals enable row level security;   -- no policies: only the functions below touch it

-- one finished game: +1 game, + its squares (capped per call so a bad client cannot add millions)
create or replace function public.squarit_bump(p_squares int default 0)
returns void language sql security definer set search_path = public as $$
  update public.squarit_totals
     set games = games + 1,
         squares = squares + least(greatest(coalesce(p_squares, 0), 0), 3000)
   where id = 1
$$;

create or replace function public.squarit_totals()
returns json language sql stable security definer set search_path = public as $$
  select json_build_object('games', games, 'squares', squares) from public.squarit_totals where id = 1
$$;

revoke all on function public.squarit_bump(int) from public;
revoke all on function public.squarit_totals() from public;
grant execute on function public.squarit_bump(int) to anon, authenticated;
grant execute on function public.squarit_totals() to anon, authenticated;

-- check afterwards:  select public.squarit_totals();
