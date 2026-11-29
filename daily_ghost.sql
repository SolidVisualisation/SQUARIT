-- SQUARIT Daily Challenge: live race against today's leader (run once in Supabase: SQL Editor -> New query -> paste -> Run)
-- Stores the score timeline (every 10 s) of each player's best Daily run, so others can race that "ghost".
alter table public.scores add column if not exists trace jsonb;

create or replace function public.submit_score3(p_mode text, p_initials text, p_score integer, p_dur integer, p_drops integer, p_pid text, p_trace jsonb)
returns integer language plpgsql security definer set search_path = public as $$
-- returns the previous best (-1 = first entry) or -2 when the score is rejected
declare old integer; why text; recent integer; tr jsonb := null; prev integer := 0; v integer; ok_tr boolean := true;
begin
  if p_pid is null or p_pid !~ '^[a-z0-9]{8,40}$' then why := 'bad device id';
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
  values (left(p_pid,40), left(p_mode,12), left(p_initials,3), p_score, p_dur, p_drops, why is null, why);
  if why is not null then return -2; end if;   -- rejected (a raise would also undo the log entry)

  -- the run's score every 10 seconds (Daily Challenge "ghost"); kept only if it is sane, never a reason to reject the score
  if p_trace is not null and jsonb_typeof(p_trace) = 'array' and jsonb_array_length(p_trace) between 1 and 500 then
    for v in select (e #>> '{}')::numeric::integer from jsonb_array_elements(p_trace) e loop
      if v is null or v < prev or v > p_score then ok_tr := false; exit; end if; prev := v;
    end loop;
    if ok_tr then tr := p_trace; end if;
  end if;
  select score into old from public.scores where mode = p_mode and initials = p_initials;
  if old is null then
    insert into public.scores(mode, initials, score, pid, trace) values (p_mode, p_initials, p_score, p_pid, tr);
    return -1;
  elsif p_score > old then
    update public.scores set score = p_score, at = now(), pid = p_pid, trace = tr where mode = p_mode and initials = p_initials;
  end if;
  return old;
end $$;
revoke all on function public.submit_score3(text, text, integer, integer, integer, text, jsonb) from public;
grant execute on function public.submit_score3(text, text, integer, integer, integer, text, jsonb) to anon, authenticated;
