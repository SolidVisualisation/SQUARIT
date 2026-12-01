-- SQUARIT security watch (run once in Supabase: SQL Editor -> New query -> paste -> Run)
-- Feeds the "Security" window on the stats page. Needs analytics.sql and scores_guard.sql to have been run first.
--  * ev = 'gate': one row per tester-code attempt (result 'fail' or 'ok'; only the attempt number and length are kept, never the typed text)
--  * every web event carries extra.g: '1' = code was passed, 'p' = the code screen was still showing, '0' = there was no code screen at all
--  * a "bypass" is a web visit with g = '0', or a web game/level with g other than '1' (played without passing the code)
alter table public.events drop constraint if exists events_ev_check;
alter table public.events add constraint events_ev_check check (ev in ('session','game','level','gate'));
create index if not exists events_ev_at on public.events(ev, at);

create or replace function public.squarit_security(p_key text, p_days integer default 30)
returns json language plpgsql security definer set search_path = public as $$
declare since timestamptz := now() - make_interval(days => greatest(1, least(coalesce(p_days,30), 3650))); res json;
begin
  if encode(sha256(convert_to(coalesce(p_key,''),'UTF8')),'hex') <> 'a1076454663dd3992293403d1b581274409aa1511037715af140d1c2e3cebcc9' then
    raise exception 'wrong passphrase';
  end if;
  with e as (
    select at, pid, ev, result, plat, dev, lang, build, mode, score,
           extra->>'cc' cc, extra->>'tz' tz, extra->>'g' g, (extra->>'n')::int n, (extra->>'len')::int len
    from public.events where at >= since
  ),
  byp as (
    select * from e where plat = 'web' and ((ev = 'session' and g = '0') or (ev in ('game','level') and g in ('0','p')))
  ),
  dev as (
    select pid,
      min(at) first_at, max(at) last_at,
      max(cc) cc, max(tz) tz, max(plat) filter (where plat is not null) plat, max(dev) dev,
      count(*) filter (where ev = 'session') sessions,
      count(*) filter (where ev = 'game') games,
      count(*) filter (where ev = 'gate' and result = 'fail') fails,
      count(*) filter (where ev = 'gate' and result = 'ok') passes,
      count(*) filter (where plat = 'web' and g = '1') gate_ok_events,
      count(*) filter (where plat = 'web' and ((ev = 'session' and g = '0') or (ev in ('game','level') and g in ('0','p')))) bypass_events
    from e group by pid
  )
  select json_build_object(
    'since', since,
    'kpi', json_build_object(
      'fails',          (select count(*) from e where ev = 'gate' and result = 'fail'),
      'fail_devices',   (select count(distinct pid) from e where ev = 'gate' and result = 'fail'),
      'guessers',       (select count(*) from dev where fails >= 1 and passes = 0 and gate_ok_events = 0),
      'bypass_events',  (select count(*) from byp),
      'bypass_devices', (select count(distinct pid) from byp),
      'verified',       (select count(*) from dev where passes > 0 or gate_ok_events > 0),
      'web_unknown',    (select count(*) from dev where plat = 'web' and passes = 0 and gate_ok_events = 0 and fails = 0 and bypass_events = 0)),
    'attempts', (select coalesce(json_agg(a order by a.at desc), '[]'::json) from (
        select e.at, left(e.pid, 8) pid, e.pid pid_full, e.result, e.n, e.len, e.cc, e.build, (b.pid is not null) banned
        from e left join public.banned b on b.pid = e.pid where e.ev = 'gate' order by e.at desc limit 100) a),
    'bypass', (select coalesce(json_agg(a order by a.at desc), '[]'::json) from (
        select x.at, left(x.pid, 8) pid, x.pid pid_full, x.ev, x.mode, x.g, x.cc, x.tz, x.dev, x.lang, x.build, (b.pid is not null) banned
        from byp x left join public.banned b on b.pid = x.pid order by x.at desc limit 100) a),
    'devices', (select coalesce(json_agg(d order by d.last_at desc), '[]'::json) from (
        select left(v.pid, 8) pid, v.pid pid_full, v.first_at, v.last_at, v.cc, v.tz, v.plat, v.dev, v.sessions, v.games, v.fails, v.passes, v.bypass_events,
               (b.pid is not null) banned,
               case when v.bypass_events > 0 then 'bypass'
                    when v.passes > 0 or v.gate_ok_events > 0 then 'verified'
                    when v.fails > 0 then 'guessing'
                    when v.plat = 'windows' then 'app'
                    when v.plat = 'web' then 'unknown'
                    else 'other' end status
        from dev v left join public.banned b on b.pid = v.pid order by v.last_at desc limit 150) d),
    'countries', (select coalesce(json_agg(c order by c.events desc), '[]'::json) from (
        select coalesce(cc, '??') cc, count(distinct pid) devices, count(*) events,
               count(*) filter (where ev = 'gate' and result = 'fail') fails,
               count(*) filter (where plat = 'web' and ((ev = 'session' and g = '0') or (ev in ('game','level') and g in ('0','p')))) bypass
        from e group by 1) c),
    'banned', (select count(*) from public.banned)
  ) into res;
  return res;
end $$;
revoke all on function public.squarit_security(text, integer) from public;
grant execute on function public.squarit_security(text, integer) to anon, authenticated;
