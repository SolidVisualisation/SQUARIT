-- SQUARIT: one player can keep up to 3 different names per board (RACE and every Daily).
-- Run ONCE in Supabase: SQL Editor -> New query -> paste everything -> Run.   Nothing is wiped.
--
-- Before: one row per device per board, and every accepted score renamed that row, so a lower score saved under a new
--         name took the old name (and the old high score) away.
-- After : one row per device + board + NAME. A new name gets its own row. An existing name only changes when the new
--         score is higher. A 4th name on the same board replaces your lowest row, but only if the new score beats it.

begin;

alter table public.scores drop constraint if exists scores_pkey;
alter table public.scores add constraint scores_pkey primary key (mode, pid, initials);

create or replace function public.submit_score2(p_mode text, p_initials text, p_score integer, p_dur integer, p_drops integer, p_pid text)
returns integer language plpgsql security definer set search_path = public as $$
-- returns the previous best of this name (-1 = new entry), the score that blocked it (name limit), or -2 when rejected
declare old integer; why text; recent integer; cnt integer; lowest integer;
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

  select score into old from public.scores where mode = p_mode and pid = p_pid and initials = p_initials;
  if old is null then
    select count(*), min(score) into cnt, lowest from public.scores where mode = p_mode and pid = p_pid;
    if cnt >= 3 then
      if p_score <= lowest then return lowest; end if;
      delete from public.scores where ctid in (select ctid from public.scores where mode = p_mode and pid = p_pid order by score asc, at asc limit 1);
    end if;
    insert into public.scores(mode, initials, score, pid) values (p_mode, p_initials, p_score, p_pid);
    return -1;
  elsif p_score > old then
    update public.scores set score = p_score, at = now() where mode = p_mode and pid = p_pid and initials = p_initials;
  end if;
  return old;
end $$;

create or replace function public.submit_score3(p_mode text, p_initials text, p_score integer, p_dur integer, p_drops integer, p_pid text, p_trace jsonb)
returns integer language plpgsql security definer set search_path = public as $$
declare old integer; why text; recent integer; tr jsonb := null; prev integer := 0; v integer; ok_tr boolean := true; cnt integer; lowest integer;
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

  select score into old from public.scores where mode = p_mode and pid = p_pid and initials = p_initials;
  if old is null then
    select count(*), min(score) into cnt, lowest from public.scores where mode = p_mode and pid = p_pid;
    if cnt >= 3 then
      if p_score <= lowest then return lowest; end if;
      delete from public.scores where ctid in (select ctid from public.scores where mode = p_mode and pid = p_pid order by score asc, at asc limit 1);
    end if;
    insert into public.scores(mode, initials, score, pid, trace) values (p_mode, p_initials, p_score, p_pid, tr);
    return -1;
  elsif p_score > old then
    update public.scores set score = p_score, at = now(), trace = tr where mode = p_mode and pid = p_pid and initials = p_initials;
  end if;
  return old;
end $$;

revoke all on function public.submit_score2(text, text, integer, integer, integer, text) from public;
grant execute on function public.submit_score2(text, text, integer, integer, integer, text) to anon, authenticated;
revoke all on function public.submit_score3(text, text, integer, integer, integer, text, jsonb) from public;
grant execute on function public.submit_score3(text, text, integer, integer, integer, text, jsonb) to anon, authenticated;

-- JM's case today (Daily 6 Dec): give the 143700 score back its SANMARCO name
update public.scores set initials = 'SANMARCO' where mode = 'd20261206' and initials = 'FLASH_HEART' and score = 143700;

commit;
