-- SQUARIT: player names up to 12 characters + one board row per player (device), and a full reset of all scores.
-- Run ONCE in Supabase: SQL Editor -> New query -> paste everything -> Run.
-- Self-contained: creates any missing table or function (score log, bans, LAB boards), so it works whatever ran before.
-- After this: every board (RACE, Daily, LAB) and the submission log are empty; bans and play statistics are kept.
-- Names: 2-12 characters, A-Z, 0-9, _ and - (the game makes them upper case). The column is still called "initials".
-- Each device (player id) has its own row per board, so two players called "MAX" both keep their score.

begin;

-- 0. make sure every table exists
create table if not exists public.scores (
  mode     text    not null,
  initials text    not null,
  score    integer not null check (score > 0 and score < 10000000),
  at       timestamptz not null default now()
);
alter table public.scores add column if not exists pid text;
alter table public.scores add column if not exists trace jsonb;
alter table public.scores enable row level security;
grant usage on schema public to anon, authenticated;
grant select on public.scores to anon, authenticated;
drop policy if exists "anyone can read scores" on public.scores;
create policy "anyone can read scores" on public.scores for select to anon, authenticated using (true);
alter table public.scores drop constraint if exists scores_mode_check;
alter table public.scores add constraint scores_mode_check check (mode in ('hint','free') or mode ~ '^d[0-9]{8}$');

create table if not exists public.score_log (
  id       bigint generated always as identity primary key,
  at       timestamptz not null default now(),
  pid      text,
  mode     text,
  initials text,
  score    integer,
  dur      integer,
  drops    integer,
  ok       boolean not null,
  reason   text
);
create index if not exists score_log_pid_at on public.score_log(pid, at);
alter table public.score_log enable row level security;

create table if not exists public.banned (
  pid  text primary key,
  at   timestamptz not null default now(),
  note text
);
alter table public.banned enable row level security;

create table if not exists public.lab_scores (
  mode     text    not null check (mode in ('lp','lf')),
  initials text    not null,
  stars    integer not null check (stars between 0 and 300),
  moves    integer not null check (moves between 0 and 10000),
  solved   integer not null check (solved between 1 and 100),
  at       timestamptz not null default now(),
  pid      text
);
alter table public.lab_scores enable row level security;

-- 1. wipe all scores everywhere
delete from public.scores;
delete from public.lab_scores;
delete from public.score_log;

-- 2. RACE + Daily boards: longer names, one row per board per player
alter table public.scores drop constraint if exists scores_initials_check;
alter table public.scores add constraint scores_initials_check check (initials ~ '^[A-Z0-9_-]{2,12}$');
alter table public.scores alter column pid set not null;
alter table public.scores drop constraint if exists scores_pkey;
alter table public.scores add constraint scores_pkey primary key (mode, pid);
create index if not exists scores_mode_score on public.scores(mode, score desc);

-- 3. LAB boards: same
alter table public.lab_scores drop constraint if exists lab_scores_initials_check;
alter table public.lab_scores add constraint lab_scores_initials_check check (initials ~ '^[A-Z0-9_-]{2,12}$');
alter table public.lab_scores alter column pid set not null;
alter table public.lab_scores drop constraint if exists lab_scores_pkey;
alter table public.lab_scores add constraint lab_scores_pkey primary key (mode, pid);

-- 4. RACE submissions (checks unchanged; the player's row is found by device, the name is refreshed on every accepted submission)
create or replace function public.submit_score2(p_mode text, p_initials text, p_score integer, p_dur integer, p_drops integer, p_pid text)
returns integer language plpgsql security definer set search_path = public as $$
declare old integer; why text; recent integer;
begin
  if p_pid is null or p_pid !~ '^[a-z0-9]{8,40}$' then why := 'bad device id';
  elsif p_initials is null or p_initials !~ '^[A-Z0-9_-]{2,12}$' then why := 'bad name';
  elsif exists (select 1 from public.banned where pid = p_pid) then why := 'banned';
  elsif p_dur is null or p_drops is null or p_dur < 0 or p_drops < 0 then why := 'missing game data';
  elsif p_score > 40000 + 30000 * p_drops then why := 'too high for rows dropped';
  elsif p_drops > 2 * p_dur + 5 then why := 'too many rows for game length';
  elsif p_score > 40000 + 3000 * p_dur then why := 'too high for game length';
  else
    select count(*) into recent from public.score_log where pid = p_pid and at > now() - interval '1 minute';
    if recent >= 5 then why := 'too many submissions'; end if;
  end if;
  insert into public.score_log(pid, mode, initials, score, dur, drops, ok, reason)
  values (left(coalesce(p_pid,''),40), left(coalesce(p_mode,''),12), left(coalesce(p_initials,''),12), p_score, p_dur, p_drops, why is null, why);
  if why is not null then return -2; end if;
  select score into old from public.scores where mode = p_mode and pid = p_pid;
  if old is null then
    insert into public.scores(mode, initials, score, pid) values (p_mode, p_initials, p_score, p_pid);
    return -1;
  elsif p_score > old then
    update public.scores set score = p_score, initials = p_initials, at = now() where mode = p_mode and pid = p_pid;
  else
    update public.scores set initials = p_initials where mode = p_mode and pid = p_pid;
  end if;
  return old;
end $$;

-- 5. Daily submissions (with the score timeline for the "ghost")
create or replace function public.submit_score3(p_mode text, p_initials text, p_score integer, p_dur integer, p_drops integer, p_pid text, p_trace jsonb)
returns integer language plpgsql security definer set search_path = public as $$
declare old integer; why text; recent integer; tr jsonb := null; prev integer := 0; v integer; ok_tr boolean := true;
begin
  if p_pid is null or p_pid !~ '^[a-z0-9]{8,40}$' then why := 'bad device id';
  elsif p_initials is null or p_initials !~ '^[A-Z0-9_-]{2,12}$' then why := 'bad name';
  elsif exists (select 1 from public.banned where pid = p_pid) then why := 'banned';
  elsif p_dur is null or p_drops is null or p_dur < 0 or p_drops < 0 then why := 'missing game data';
  elsif p_score > 40000 + 30000 * p_drops then why := 'too high for rows dropped';
  elsif p_drops > 2 * p_dur + 5 then why := 'too many rows for game length';
  elsif p_score > 40000 + 3000 * p_dur then why := 'too high for game length';
  else
    select count(*) into recent from public.score_log where pid = p_pid and at > now() - interval '1 minute';
    if recent >= 5 then why := 'too many submissions'; end if;
  end if;
  insert into public.score_log(pid, mode, initials, score, dur, drops, ok, reason)
  values (left(coalesce(p_pid,''),40), left(coalesce(p_mode,''),12), left(coalesce(p_initials,''),12), p_score, p_dur, p_drops, why is null, why);
  if why is not null then return -2; end if;
  if p_trace is not null and jsonb_typeof(p_trace) = 'array' and jsonb_array_length(p_trace) between 1 and 500 then
    for v in select (e #>> '{}')::numeric::integer from jsonb_array_elements(p_trace) e loop
      if v is null or v < prev or v > p_score then ok_tr := false; exit; end if; prev := v;
    end loop;
    if ok_tr then tr := p_trace; end if;
  end if;
  select score into old from public.scores where mode = p_mode and pid = p_pid;
  if old is null then
    insert into public.scores(mode, initials, score, pid, trace) values (p_mode, p_initials, p_score, p_pid, tr);
    return -1;
  elsif p_score > old then
    update public.scores set score = p_score, initials = p_initials, at = now(), trace = tr where mode = p_mode and pid = p_pid;
  else
    update public.scores set initials = p_initials where mode = p_mode and pid = p_pid;
  end if;
  return old;
end $$;

-- 6. LAB submissions
create or replace function public.submit_lab(p_mode text, p_initials text, p_stars integer, p_moves integer, p_solved integer, p_pid text)
returns integer language plpgsql security definer set search_path = public as $$
declare why text; recent integer; o public.lab_scores%rowtype;
begin
  if p_mode not in ('lp','lf') then why := 'bad board';
  elsif p_initials is null or p_initials !~ '^[A-Z0-9_-]{2,12}$' then why := 'bad name';
  elsif p_pid is null or p_pid !~ '^[a-z0-9]{8,40}$' then why := 'bad device id';
  elsif exists (select 1 from public.banned where pid = p_pid) then why := 'banned';
  elsif p_stars is null or p_moves is null or p_solved is null then why := 'missing data';
  elsif p_solved < 1 or p_solved > 100 or p_stars < 0 or p_stars > 3 * p_solved then why := 'impossible stars';
  elsif p_stars < p_solved then why := 'impossible stars';
  elsif p_moves < 2 * p_solved or p_moves > 400 * p_solved then why := 'impossible moves';
  else
    select count(*) into recent from public.score_log where pid = p_pid and at > now() - interval '1 minute';
    if recent >= 8 then why := 'too many submissions'; end if;
  end if;
  insert into public.score_log(pid, mode, initials, score, dur, drops, ok, reason)
  values (left(coalesce(p_pid,''),40), left(coalesce(p_mode,''),12), left(coalesce(p_initials,''),12), p_stars, p_moves, p_solved, why is null, why);
  if why is not null then return -2; end if;
  select * into o from public.lab_scores where mode = p_mode and pid = p_pid;
  if not found then
    insert into public.lab_scores(mode, initials, stars, moves, solved, pid) values (p_mode, p_initials, p_stars, p_moves, p_solved, p_pid);
    return 1;
  elsif p_stars > o.stars or (p_stars = o.stars and p_moves < o.moves) then
    update public.lab_scores set stars = p_stars, moves = p_moves, solved = p_solved, initials = p_initials, at = now() where mode = p_mode and pid = p_pid;
    return 1;
  end if;
  update public.lab_scores set initials = p_initials where mode = p_mode and pid = p_pid;
  return 0;
end $$;

-- 7. LAB: both boards in one request, and banning a device also removes its LAB entries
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
revoke all on function public.submit_lab(text, text, integer, integer, integer, text) from public;
grant execute on function public.submit_lab(text, text, integer, integer, integer, text) to anon, authenticated;

create or replace function public.squarit_ban(p_key text, p_pid text, p_ban boolean default true)
returns integer language plpgsql security definer set search_path = public as $$
declare n integer := 0; m integer := 0;
begin
  if encode(sha256(convert_to(coalesce(p_key,''),'UTF8')),'hex') <> 'a1076454663dd3992293403d1b581274409aa1511037715af140d1c2e3cebcc9' then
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

-- 8. grants + the other functions the game and the stats page use
revoke all on function public.submit_score2(text, text, integer, integer, integer, text) from public;
grant execute on function public.submit_score2(text, text, integer, integer, integer, text) to anon, authenticated;
revoke all on function public.submit_score3(text, text, integer, integer, integer, text, jsonb) from public;
grant execute on function public.submit_score3(text, text, integer, integer, integer, text, jsonb) to anon, authenticated;
revoke all on function public.squarit_ban(text, text, boolean) from public;
grant execute on function public.squarit_ban(text, text, boolean) to anon, authenticated;

create or replace function public.squarit_boards(p_keys text[])
returns json language sql stable security definer set search_path = public as $$
  select coalesce(json_object_agg(k, coalesce(b.rows, '[]'::json)), '{}'::json)
  from (select distinct k from unnest(p_keys[1:10]) k where k ~ '^(hint|free|d[0-9]{8})$') keys
  left join lateral (
    select json_agg(json_build_object('initials', s.initials, 'score', s.score) order by s.score desc) rows
    from (select initials, score from public.scores where mode = keys.k order by score desc limit 50) s
  ) b on true
$$;
revoke all on function public.squarit_boards(text[]) from public;
grant execute on function public.squarit_boards(text[]) to anon, authenticated;

create or replace function public.submit_score(p_mode text, p_initials text, p_score integer)
returns integer language plpgsql security definer set search_path = public as $$
begin
  raise exception 'please update the game';
end $$;

create or replace function public.squarit_subs(p_key text)
returns json language plpgsql security definer set search_path = public as $$
declare res json;
begin
  if encode(sha256(convert_to(coalesce(p_key,''),'UTF8')),'hex') <> 'a1076454663dd3992293403d1b581274409aa1511037715af140d1c2e3cebcc9' then
    raise exception 'wrong passphrase';
  end if;
  select json_build_object(
    'subs', (select coalesce(json_agg(s), '[]'::json) from (
        select l.at, l.pid, l.mode, l.initials, l.score, l.dur, l.drops, l.ok, l.reason, (b.pid is not null) banned
        from public.score_log l left join public.banned b on b.pid = l.pid order by l.at desc limit 60) s),
    'banned', (select coalesce(json_agg(b order by b.at desc), '[]'::json) from public.banned b),
    'rejected_7d', (select count(*) from public.score_log where not ok and at > now() - interval '7 days')
  ) into res;
  return res;
end $$;
revoke all on function public.squarit_subs(text) from public;
grant execute on function public.squarit_subs(text) to anon, authenticated;

commit;

-- check afterwards (should all be 0):
--   select count(*) from public.scores;  select count(*) from public.lab_scores;  select count(*) from public.score_log;
