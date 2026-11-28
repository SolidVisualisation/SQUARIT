-- SQUARIT scoreboard protection (run once in Supabase: SQL Editor -> New query -> paste -> Run)
-- 1. sanity checks: scores must be possible for the game length and rows dropped, and a device can only submit a few times a minute
-- 2. cleanup: every submission is logged with the device id, and the stats page can ban a device and remove its scores

alter table public.scores add column if not exists pid text;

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
alter table public.score_log enable row level security;   -- no policies: the public key can't read or write it directly

create table if not exists public.banned (
  pid  text primary key,
  at   timestamptz not null default now(),
  note text
);
alter table public.banned enable row level security;      -- no policies: only the functions below and the Supabase dashboard touch it

-- the new way the game submits a score
create or replace function public.submit_score2(p_mode text, p_initials text, p_score integer, p_dur integer, p_drops integer, p_pid text)
returns integer language plpgsql security definer set search_path = public as $$
-- returns the previous best (-1 = first entry) or -2 when the score is rejected
declare old integer; why text; recent integer;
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

  select score into old from public.scores where mode = p_mode and initials = p_initials;
  if old is null then
    insert into public.scores(mode, initials, score, pid) values (p_mode, p_initials, p_score, p_pid);
    return -1;
  elsif p_score > old then
    update public.scores set score = p_score, at = now(), pid = p_pid where mode = p_mode and initials = p_initials;
  end if;
  return old;
end $$;
revoke all on function public.submit_score2(text, text, integer, integer, integer, text) from public;
grant execute on function public.submit_score2(text, text, integer, integer, integer, text) to anon, authenticated;

-- close the old unchecked way in
create or replace function public.submit_score(p_mode text, p_initials text, p_score integer)
returns integer language plpgsql security definer set search_path = public as $$
begin
  raise exception 'please update the game';
end $$;

-- owner tools for the stats page (same passphrase as the stats)
create or replace function public.squarit_subs(p_key text)
returns json language plpgsql security definer set search_path = public as $$
declare res json;
begin
  if encode(sha256(convert_to(coalesce(p_key,''),'UTF8')),'hex') <> 'bc310f3c584b6468e22f2facbe33fdc06e68a7ca301f9a11b52feee8a05c13c3' then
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

create or replace function public.squarit_ban(p_key text, p_pid text, p_ban boolean default true)
returns integer language plpgsql security definer set search_path = public as $$
declare n integer := 0;
begin
  if encode(sha256(convert_to(coalesce(p_key,''),'UTF8')),'hex') <> 'bc310f3c584b6468e22f2facbe33fdc06e68a7ca301f9a11b52feee8a05c13c3' then
    raise exception 'wrong passphrase';
  end if;
  if p_ban then
    insert into public.banned(pid, note) values (p_pid, 'banned from stats page') on conflict (pid) do nothing;
    delete from public.scores where pid = p_pid;
    get diagnostics n = row_count;
  else
    delete from public.banned where pid = p_pid;
  end if;
  return n;
end $$;
revoke all on function public.squarit_ban(text, text, boolean) from public;
grant execute on function public.squarit_ban(text, text, boolean) to anon, authenticated;
