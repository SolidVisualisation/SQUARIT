-- SQUARIT: player names up to 12 characters + one board row per player (device), and a full reset of all scores.
-- Run ONCE in Supabase: SQL Editor -> New query -> paste everything -> Run.
-- After this: every board (RACE, Daily, LAB) and the submission log are empty; bans and play statistics are kept.
-- Names: 2-12 characters, A-Z, 0-9, _ and - (the game makes them upper case). The column is still called "initials".
-- Each device (player id) has its own row per board, so two players called "MAX" both keep their score.

begin;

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

commit;

-- check afterwards (should all be 0):
--   select count(*) from public.scores;  select count(*) from public.lab_scores;  select count(*) from public.score_log;
