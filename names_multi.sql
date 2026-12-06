-- SQUARIT: each player can post up to 3 scores per board (RACE, and every Daily), also under the same name.
-- Run ONCE in Supabase: SQL Editor -> New query -> paste everything -> Run.   Nothing is wiped.
--
-- Before: one row per device per board; every accepted score renamed that row (a lower score under a new name
--         took your old name and your high score away).
-- After : a device keeps its 3 best RUNS per board. A game is one run, so saving it twice (leaving early, then game over)
--         only updates that run. A 4th run replaces your lowest row, but only when its score is higher.
--         Names belong to each row, so SANMARCO and another name can sit side by side.

begin;

-- rows get their own id and a run id (the game sends one id per game)
alter table public.scores add column if not exists id bigint generated always as identity;
alter table public.scores add column if not exists run text;
alter table public.scores drop constraint if exists scores_pkey;
alter table public.scores add constraint scores_pkey primary key (id);
create unique index if not exists scores_run_once on public.scores(mode, pid, run) where run is not null;
create index if not exists scores_mode_pid on public.scores(mode, pid);

drop function if exists public.submit_score2(text, text, integer, integer, integer, text);
drop function if exists public.submit_score3(text, text, integer, integer, integer, text, jsonb);

create or replace function public.submit_score2(p_mode text, p_initials text, p_score integer, p_dur integer, p_drops integer, p_pid text, p_run text default null)
returns integer language plpgsql security definer set search_path = public as $$
-- returns the previous score of this run (-1 = new entry), the score that blocked it (3 rows already, all higher), or -2 when rejected
declare old integer; why text; recent integer; cnt integer; lowest integer; lid bigint; rid bigint;
begin
  if p_pid is null or p_pid !~ '^[a-z0-9]{8,40}$' then why := 'bad device id';
  elsif p_initials is null or p_initials !~ '^[A-Z0-9_-]{2,12}$' then why := 'bad name';
  elsif p_run is not null and p_run !~ '^[a-z0-9]{8,40}$' then why := 'bad run id';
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

  if p_run is not null then
    select id, score into rid, old from public.scores where mode = p_mode and pid = p_pid and run = p_run;
    if rid is not null then
      if p_score > old then
        update public.scores set score = p_score, initials = p_initials, at = now() where id = rid;
      else
        update public.scores set initials = p_initials where id = rid;
      end if;
      return old;
    end if;
  end if;

  select count(*) into cnt from public.scores where mode = p_mode and pid = p_pid;
  if cnt >= 3 then
    select id, score into lid, lowest from public.scores where mode = p_mode and pid = p_pid order by score asc, at asc limit 1;
    if p_score <= lowest then return lowest; end if;
    delete from public.scores where id = lid;
  end if;
  insert into public.scores(mode, initials, score, pid, run) values (p_mode, p_initials, p_score, p_pid, p_run);
  return -1;
end $$;

create or replace function public.submit_score3(p_mode text, p_initials text, p_score integer, p_dur integer, p_drops integer, p_pid text, p_trace jsonb, p_run text default null)
returns integer language plpgsql security definer set search_path = public as $$
declare old integer; why text; recent integer; tr jsonb := null; prev integer := 0; v integer; ok_tr boolean := true; cnt integer; lowest integer; lid bigint; rid bigint;
begin
  if p_pid is null or p_pid !~ '^[a-z0-9]{8,40}$' then why := 'bad device id';
  elsif p_initials is null or p_initials !~ '^[A-Z0-9_-]{2,12}$' then why := 'bad name';
  elsif p_run is not null and p_run !~ '^[a-z0-9]{8,40}$' then why := 'bad run id';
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

  -- the run's score every 10 seconds (Daily "ghost"); kept only when it is sane
  if p_trace is not null and jsonb_typeof(p_trace) = 'array' and jsonb_array_length(p_trace) between 1 and 500 then
    for v in select (e #>> '{}')::numeric::integer from jsonb_array_elements(p_trace) e loop
      if v is null or v < prev or v > p_score then ok_tr := false; exit; end if; prev := v;
    end loop;
    if ok_tr then tr := p_trace; end if;
  end if;

  if p_run is not null then
    select id, score into rid, old from public.scores where mode = p_mode and pid = p_pid and run = p_run;
    if rid is not null then
      if p_score > old then
        update public.scores set score = p_score, initials = p_initials, at = now(), trace = tr where id = rid;
      else
        update public.scores set initials = p_initials where id = rid;
      end if;
      return old;
    end if;
  end if;

  select count(*) into cnt from public.scores where mode = p_mode and pid = p_pid;
  if cnt >= 3 then
    select id, score into lid, lowest from public.scores where mode = p_mode and pid = p_pid order by score asc, at asc limit 1;
    if p_score <= lowest then return lowest; end if;
    delete from public.scores where id = lid;
  end if;
  insert into public.scores(mode, initials, score, pid, trace, run) values (p_mode, p_initials, p_score, p_pid, tr, p_run);
  return -1;
end $$;

revoke all on function public.submit_score2(text, text, integer, integer, integer, text, text) from public;
grant execute on function public.submit_score2(text, text, integer, integer, integer, text, text) to anon, authenticated;
revoke all on function public.submit_score3(text, text, integer, integer, integer, text, jsonb, text) from public;
grant execute on function public.submit_score3(text, text, integer, integer, integer, text, jsonb, text) to anon, authenticated;

-- today's Daily (6 Dec): give the 143700 score back its SANMARCO name
update public.scores set initials = 'SANMARCO' where mode = 'd20261206' and initials = 'FLASH_HEART' and score = 143700;

commit;
