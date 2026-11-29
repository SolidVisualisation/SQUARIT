-- SQUARIT LAB leaderboards (run once in Supabase: SQL Editor -> New query -> paste -> Run)
-- Two boards: 'lp' = LAB played WITH the move preview, 'lf' = LAB played WITHOUT it.
-- Ranking: most stars first, then fewest total moves. One entry per set of initials; only a better total replaces it.
-- Needs scores_guard.sql to have been run first (uses its banned + score_log tables).

create table if not exists public.lab_scores (
  mode     text    not null check (mode in ('lp','lf')),
  initials text    not null check (initials ~ '^[A-Z0-9]{2,3}$'),
  stars    integer not null check (stars between 0 and 300),
  moves    integer not null check (moves between 0 and 10000),
  solved   integer not null check (solved between 1 and 100),
  at       timestamptz not null default now(),
  pid      text,
  primary key (mode, initials)
);
alter table public.lab_scores enable row level security;   -- no policies: read through squarit_labboards, write through submit_lab

create or replace function public.submit_lab(p_mode text, p_initials text, p_stars integer, p_moves integer, p_solved integer, p_pid text)
returns integer language plpgsql security definer set search_path = public as $$
-- returns 1 = new or improved entry, 0 = kept the existing (equal or better) entry, -2 = rejected
declare why text; recent integer; o public.lab_scores%rowtype;
begin
  if p_mode not in ('lp','lf') then why := 'bad board';
  elsif p_initials is null or p_initials !~ '^[A-Z0-9]{2,3}$' then why := 'bad initials';
  elsif p_pid is null or p_pid !~ '^[a-z0-9]{8,40}$' then why := 'bad device id';
  elsif exists (select 1 from public.banned where pid = p_pid) then why := 'banned';
  elsif p_stars is null or p_moves is null or p_solved is null then why := 'missing data';
  elsif p_solved < 1 or p_solved > 100 or p_stars < 0 or p_stars > 3 * p_solved then why := 'impossible stars';
  elsif p_stars < p_solved then why := 'impossible stars';          -- every solved puzzle is worth at least one star
  elsif p_moves < 2 * p_solved or p_moves > 400 * p_solved then why := 'impossible moves';
  else
    select count(*) into recent from public.score_log where pid = p_pid and at > now() - interval '1 minute';
    if recent >= 8 then why := 'too many submissions'; end if;
  end if;

  insert into public.score_log(pid, mode, initials, score, dur, drops, ok, reason)
  values (left(coalesce(p_pid,''),40), left(coalesce(p_mode,''),12), left(coalesce(p_initials,''),3), p_stars, p_moves, p_solved, why is null, why);
  if why is not null then return -2; end if;

  select * into o from public.lab_scores where mode = p_mode and initials = p_initials;
  if not found then
    insert into public.lab_scores(mode, initials, stars, moves, solved, pid) values (p_mode, p_initials, p_stars, p_moves, p_solved, p_pid);
    return 1;
  elsif p_stars > o.stars or (p_stars = o.stars and p_moves < o.moves) then
    update public.lab_scores set stars = p_stars, moves = p_moves, solved = p_solved, at = now(), pid = p_pid where mode = p_mode and initials = p_initials;
    return 1;
  end if;
  return 0;
end $$;
revoke all on function public.submit_lab(text, text, integer, integer, integer, text) from public;
grant execute on function public.submit_lab(text, text, integer, integer, integer, text) to anon, authenticated;

-- both boards in one request: { "lp": [ {initials, stars, moves, solved}, ... top 50 ], "lf": [ ... ] }
create or replace function public.squarit_labboards()
returns json language sql stable security definer set search_path = public as $$
  select json_build_object(
    'lp', coalesce((select json_agg(json_build_object('initials', initials, 'stars', stars, 'moves', moves, 'solved', solved) order by stars desc, moves asc, at asc)
                    from (select * from public.lab_scores where mode = 'lp' order by stars desc, moves asc, at asc limit 50) a), '[]'::json),
    'lf', coalesce((select json_agg(json_build_object('initials', initials, 'stars', stars, 'moves', moves, 'solved', solved) order by stars desc, moves asc, at asc)
                    from (select * from public.lab_scores where mode = 'lf' order by stars desc, moves asc, at asc limit 50) b), '[]'::json))
$$;
revoke all on function public.squarit_labboards() from public;
grant execute on function public.squarit_labboards() to anon, authenticated;

-- banning a device from the stats page now also removes its LAB entries
create or replace function public.squarit_ban(p_key text, p_pid text, p_ban boolean default true)
returns integer language plpgsql security definer set search_path = public as $$
declare n integer := 0; m integer := 0;
begin
  if encode(sha256(convert_to(coalesce(p_key,''),'UTF8')),'hex') <> 'bc310f3c584b6468e22f2facbe33fdc06e68a7ca301f9a11b52feee8a05c13c3' then
    raise exception 'wrong passphrase';
  end if;
  if p_ban then
    insert into public.banned(pid, note) values (p_pid, 'banned from stats page') on conflict (pid) do nothing;
    delete from public.scores where pid = p_pid;
    get diagnostics n = row_count;
    delete from public.lab_scores where pid = p_pid;
    get diagnostics m = row_count;
    n := n + m;
  else
    delete from public.banned where pid = p_pid;
  end if;
  return n;
end $$;
revoke all on function public.squarit_ban(text, text, boolean) from public;
grant execute on function public.squarit_ban(text, text, boolean) to anon, authenticated;
