-- SQUARIT anonymous play statistics (run once in Supabase: SQL Editor -> New query -> paste -> Run)
create table if not exists public.events (
  id     bigint generated always as identity primary key,
  at     timestamptz not null default now(),
  pid    text not null check (char_length(pid) between 8 and 40),
  sid    text check (char_length(sid) <= 40),
  ev     text not null check (ev in ('session','game')),
  mode   text check (char_length(mode) <= 24),
  result text check (char_length(result) <= 16),
  score  integer check (score between 0 and 100000000),
  dur    integer check (dur between 0 and 86400),
  plat   text check (char_length(plat) <= 12),
  dev    text check (char_length(dev) <= 12),
  lang   text check (char_length(lang) <= 8),
  build  text check (char_length(build) <= 16),
  extra  jsonb check (pg_column_size(extra) < 2000)
);
create index if not exists events_at on public.events(at);
create index if not exists events_pid on public.events(pid);
alter table public.events enable row level security;
drop policy if exists "players can add events" on public.events;
create policy "players can add events" on public.events for insert to anon, authenticated with check (true);
grant insert on public.events to anon, authenticated;
-- v2: CHILL per-level timings use ev='level'
alter table public.events drop constraint if exists events_ev_check;
alter table public.events add constraint events_ev_check check (ev in ('session','game','level'));

-- v3: country of the player. Taken from the country header Supabase's network adds to each request (if present);
-- the IP address itself is never stored. The game also sends its time zone (e.g. Europe/Stockholm) with each visit.
create or replace function public.events_geo() returns trigger language plpgsql security definer set search_path = public as $$
declare h json; cc text;
begin
  begin h := current_setting('request.headers', true)::json; exception when others then h := null; end;
  cc := upper(coalesce(h->>'cf-ipcountry', h->>'x-vercel-ip-country', h->>'x-country-code', ''));
  if cc ~ '^[A-Z]{2}$' and cc not in ('XX','T1') then new.extra := coalesce(new.extra, '{}'::jsonb) || jsonb_build_object('cc', cc); end if;
  return new;
end $$;
drop trigger if exists events_geo on public.events;
create trigger events_geo before insert on public.events for each row execute function public.events_geo();
-- nobody can read raw events with the public key; the dashboard uses the summary below with a passphrase


-- v4: keep the events table small. Detailed events older than 90 days are folded into daily totals
-- (events_day) and a list of every player id ever seen (players_seen), then deleted. Runs whenever the stats page loads.
create table if not exists public.events_day (day date primary key, players integer not null, games integer not null);
create table if not exists public.players_seen (pid text primary key, first_at timestamptz not null);
alter table public.events_day enable row level security;
alter table public.players_seen enable row level security;
create or replace function public.squarit_prune() returns void language plpgsql security definer set search_path = public as $$
declare cut timestamptz := date_trunc('day', now() - interval '90 days');
begin
  if not exists (select 1 from public.events where at < cut) then return; end if;
  insert into public.players_seen(pid, first_at) select pid, min(at) from public.events where at < cut group by pid on conflict (pid) do nothing;
  insert into public.events_day(day, players, games)
    select (at at time zone 'Europe/Stockholm')::date, count(distinct pid), count(*) filter (where ev='game') from public.events where at < cut group by 1
    on conflict (day) do update set players = public.events_day.players + excluded.players, games = public.events_day.games + excluded.games;
  delete from public.events where at < cut;
end $$;
revoke all on function public.squarit_prune() from public;
create or replace function public.squarit_stats(p_key text, p_days integer default 30)
returns json language plpgsql security definer set search_path = public as $$
declare since timestamptz := now() - make_interval(days => greatest(1, least(coalesce(p_days,30), 3650))); res json;
begin
  if encode(sha256(convert_to(coalesce(p_key,''),'UTF8')),'hex') <> 'a1076454663dd3992293403d1b581274409aa1511037715af140d1c2e3cebcc9' then
    raise exception 'wrong passphrase';
  end if;
  perform public.squarit_prune();
  select json_build_object(
    'since', since,
    'kpi', (select json_build_object(
        'players', count(distinct pid),
        'sessions', count(*) filter (where ev='session'),
        'games', count(*) filter (where ev='game'),
        'play_seconds', coalesce(sum(dur) filter (where ev='game'),0),
        'new_players', (select count(*) from (select pid, min(at) f from public.events group by pid) x where x.f >= since),
        'returning', (select count(*) from (select pid from public.events where at >= since group by pid having count(distinct (at at time zone 'UTC')::date) >= 2) y),
        'avg_session', (select coalesce(round(avg(t)),0) from (select sid, sum(dur) t from public.events where ev='game' and at >= since group by sid) z)
      ) from public.events where at >= since),
    'all_time', json_build_object('players', (select count(*) from (select pid from public.players_seen union select pid from public.events) x),
                 'games', (select count(*) from public.events where ev='game') + (select coalesce(sum(games),0) from public.events_day),
                 'first', least((select min(at) from public.events), (select min(day)::timestamptz from public.events_day))),
    'daily', (select coalesce(json_agg(d order by d.day), '[]'::json) from (
        select day, players, games from public.events_day where day >= (since at time zone 'Europe/Stockholm')::date
        union all
        select (at at time zone 'Europe/Stockholm')::date as day, count(distinct pid) players, count(*) filter (where ev='game') games
        from public.events where at >= since group by 1) d),
    'modes', (select coalesce(json_agg(m order by m.games desc), '[]'::json) from (
        select mode, count(*) games, count(distinct pid) players, round(avg(dur)) avg_dur,
               round(percentile_cont(0.5) within group (order by dur)) med_dur, round(percentile_cont(0.9) within group (order by dur)) p90_dur, sum(dur) total_dur,
               round(avg(score)) avg_score, max(score) max_score,
               count(*) filter (where result='win') wins, count(*) filter (where result in ('lose','over')) losses, count(*) filter (where result in ('quit','left')) quits
        from public.events where ev='game' and at >= since group by mode) m),
    'plat', (select coalesce(json_object_agg(k, n), '{}'::json) from (select coalesce(plat,'?') k, count(distinct pid) n from public.events where at >= since group by 1) a),
    'dev',  (select coalesce(json_object_agg(k, n), '{}'::json) from (select coalesce(dev,'?') k, count(distinct pid) n from public.events where at >= since group by 1) a),
    'geo', (select coalesce(json_agg(g), '[]'::json) from (
              select coalesce(cc, '') cc, coalesce(tz, '') tz, count(distinct pid) players, count(*) visits
              from (select pid, max(extra->>'cc') over (partition by pid) cc, max(extra->>'tz') over (partition by pid) tz
                    from public.events where ev='session' and at >= since) x group by 1, 2) g),
    'lang', (select coalesce(json_object_agg(k, n), '{}'::json) from (select coalesce(lang,'?') k, count(distinct pid) n from public.events where at >= since group by 1) a),
    'input', (select json_build_object('games', count(*), 'pad', count(*) filter (where extra->>'pad'='1'), 'mouse', count(*) filter (where extra->>'mouse'='1'),
               'touch', count(*) filter (where extra->>'touch'='1'), 'keys', count(*) filter (where extra->>'keys'='1'))
              from public.events where ev='game' and at >= since),
    'hours', (select coalesce(json_object_agg(h, n), '{}'::json) from (select extract(hour from at at time zone 'Europe/Stockholm')::int h, count(*) n
              from public.events where ev='game' and at >= since group by 1) a),
    'race_scores', (select coalesce(json_agg(x order by x.b), '[]'::json) from (select least(width_bucket(score, 0, 100000, 10), 11) b, count(*) n
              from public.events where ev='game' and mode in ('race_hint','race_free','daily') and at >= since group by 1) x),
    'combo', (select coalesce(json_object_agg(c, n), '{}'::json) from (select least(coalesce((extra->>'mc')::int,0),6) c, count(*) n
              from public.events where ev='game' and mode in ('race_hint','race_free','daily','chill') and at >= since group by 1) a),
    'lc', (select json_build_object('used', count(*) filter (where extra->>'lc'='1'), 'saved', count(*) filter (where extra->>'lcs'='1'))
              from public.events where ev='game' and mode in ('race_hint','race_free','daily') and at >= since),
    'lab', (select coalesce(json_agg(l order by l.lvl), '[]'::json) from (
              select (extra->>'lvl')::int lvl, count(*) tries, count(*) filter (where result='win') wins, count(*) filter (where result='quit') quits,
                     round(avg((extra->>'stars')::numeric) filter (where result='win'), 2) stars
              from public.events where ev='game' and mode='lab' and extra ? 'lvl' and at >= since group by 1) l),
    'chill', (select json_build_object('games', count(*), 'avg_level', round(avg((extra->>'lvl')::numeric),1), 'max_level', max((extra->>'lvl')::int))
              from public.events where ev='game' and mode='chill' and extra ? 'lvl' and at >= since),
    'clash', (select coalesce(json_object_agg(k, n), '{}'::json) from (select extra->>'win' k, count(*) n from public.events
              where ev='game' and mode='clash' and extra ? 'win' and at >= since group by 1) a),
    'ends', (select coalesce(json_agg(e order by e.mode, e.m), '[]'::json) from (
              select mode, least(dur/60, 30) m,
                     count(*) filter (where result in ('over','lose')) died,
                     count(*) filter (where result in ('quit','left')) quit,
                     count(*) filter (where result in ('win','p1','p2','done')) won
              from public.events where ev='game' and at >= since group by 1, 2) e),
    'race_death', (select coalesce(json_agg(x order by x.spd), '[]'::json) from (
              select floor((extra->>'spd')::numeric * 2) / 2 spd, count(*) n, round(avg((extra->>'drops')::numeric),1) drops
              from public.events where ev='game' and mode in ('race_hint','race_free','daily') and result='over' and extra ? 'spd' and at >= since group by 1) x),
    'chill_levels', (select coalesce(json_agg(l order by l.lvl), '[]'::json) from (
              select coalesce(a.lvl, b.lvl) lvl, coalesce(a.done,0) done, a.avg_dur, a.med_dur, coalesce(a.stuck,0) stuck, a.avg_left, coalesce(b.quits,0) quits, b.quit_dur
              from (select (extra->>'lvl')::int lvl, count(*) done, round(avg(dur)) avg_dur, round(percentile_cont(0.5) within group (order by dur)) med_dur,
                           count(*) filter (where result='stuck') stuck, round(avg(score),1) avg_left
                    from public.events where ev='level' and mode='chill' and extra ? 'lvl' and at >= since group by 1) a
              full join (select (extra->>'lvl')::int lvl, count(*) quits, round(avg((extra->>'lt')::numeric)) quit_dur
                    from public.events where ev='game' and mode='chill' and result in ('quit','left') and extra ? 'lvl' and at >= since group by 1) b
              on a.lvl = b.lvl) l),
    'recent', (select coalesce(json_agg(r), '[]'::json) from (select at, left(pid,6) pid, mode, result, score, dur, plat, dev
              from public.events where ev='game' order by at desc limit 25) r)
  ) into res;
  return res;
end $$;
revoke all on function public.squarit_stats(text, integer) from public;
grant execute on function public.squarit_stats(text, integer) to anon, authenticated;
