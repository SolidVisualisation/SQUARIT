-- SQUARIT: all leaderboards in one request (run once in Supabase: SQL Editor -> New query -> paste -> Run)
-- p_keys: up to 10 board names ('hint', 'free', or a daily board 'dYYYYMMDD'); returns { "<key>": [ {initials, score}, ... top 50 ] }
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
