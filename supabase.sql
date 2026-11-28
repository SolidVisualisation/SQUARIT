-- SQUARIT online scoreboard (run once in Supabase: SQL Editor -> New query -> paste -> Run)
create table if not exists public.scores (
  mode     text    not null check (mode in ('hint','free')),
  initials text    not null check (initials ~ '^[A-Z0-9]{2,3}$'),
  score    integer not null check (score > 0 and score < 10000000),
  at       timestamptz not null default now(),
  primary key (mode, initials)
);
alter table public.scores enable row level security;
-- newer projects don't expose new tables to the public key automatically
grant usage on schema public to anon, authenticated;
grant select on public.scores to anon, authenticated;
drop policy if exists "anyone can read scores" on public.scores;
create policy "anyone can read scores" on public.scores for select to anon, authenticated using (true);

-- players can only submit through this function: one entry per initials, only a higher score replaces it
create or replace function public.submit_score(p_mode text, p_initials text, p_score integer)
returns integer language plpgsql security definer set search_path = public as $$
declare old integer;
begin
  select score into old from public.scores where mode = p_mode and initials = p_initials;
  if old is null then
    insert into public.scores(mode, initials, score) values (p_mode, p_initials, p_score);
    return -1;
  elsif p_score > old then
    update public.scores set score = p_score, at = now() where mode = p_mode and initials = p_initials;
  end if;
  return old;
end $$;
revoke all on function public.submit_score(text, text, integer) from public;
grant execute on function public.submit_score(text, text, integer) to anon, authenticated;

-- scores carried over from the claude.ai version
insert into public.scores(mode, initials, score) values
  ('free','JM',76550),('free','LOU',21600),
  ('hint','JM',43350),('hint','JM1',28400),('hint','JEN',22400),('hint','LOU',8300),
  ('hint','POO',8100),('hint','HHU',7000),('hint','NIX',5680),('hint','KIL',1800),('hint','KK',1600)
on conflict (mode, initials) do update set score = greatest(public.scores.score, excluded.score);

-- Daily Challenge (added 2026-11-28): allow one board per UTC day, named dYYYYMMDD
alter table public.scores drop constraint if exists scores_mode_check;
alter table public.scores add constraint scores_mode_check check (mode in ('hint','free') or mode ~ '^d[0-9]{8}$');
