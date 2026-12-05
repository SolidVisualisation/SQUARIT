-- SQUARIT: percentile cut-offs for the "Top X% today" line.
-- Run once in Supabase: SQL Editor -> New query -> paste -> Run. Safe to run again.
-- Returns, for one board (hint, free or d<YYYYMMDD>): the number of players and the score you need
-- to reach the top 1%, 2%, 3%, 5% ... 95%. One sort of the board per call.
create or replace function public.squarit_dist(p_key text)
returns json language sql stable security definer set search_path = public as $$
  with t as (
    select score from public.scores
    where mode = p_key and p_key ~ '^(hint|free|d[0-9]{8})$'
  ), d as (
    select count(*) as n,
           percentile_disc(array[.99,.98,.97,.95,.90,.85,.80,.75,.70,.60,.50,.40,.30,.20,.10,.05]::double precision[])
             within group (order by score) as c
    from t
  )
  select json_build_object(
    'n', d.n,
    'cuts', case when d.n = 0 then '[]'::json else (
      select json_agg(json_build_array(xs.x, d.c[xs.i]) order by xs.i)
      from unnest(array[1,2,3,5,10,15,20,25,30,40,50,60,70,80,90,95]) with ordinality as xs(x, i)
    ) end)
  from d
$$;
revoke all on function public.squarit_dist(text) from public;
grant execute on function public.squarit_dist(text) to anon, authenticated;

-- check afterwards (n = players today, cuts = [percent, score] pairs):
--   select public.squarit_dist('d' || to_char(now(), 'YYYYMMDD'));
