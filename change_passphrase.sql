-- Changes the stats-page passphrase in every owner function that checks it.
-- Safe to run more than once. Only hashes appear here, never the passphrase itself.
do $$
declare r record; d text; n int := 0;
begin
  for r in
    select p.oid from pg_proc p join pg_namespace s on s.oid = p.pronamespace
    where s.nspname = 'public' and p.proname in ('squarit_stats','squarit_security','squarit_subs','squarit_ban')
  loop
    d := pg_get_functiondef(r.oid);
    if position('bc310f3c584b6468e22f2facbe33fdc06e68a7ca301f9a11b52feee8a05c13c3' in d) > 0 then
      execute replace(d, 'bc310f3c584b6468e22f2facbe33fdc06e68a7ca301f9a11b52feee8a05c13c3', 'a1076454663dd3992293403d1b581274409aa1511037715af140d1c2e3cebcc9');
      n := n + 1;
    end if;
  end loop;
  raise notice 'passphrase updated in % function(s)', n;
end $$;
notify pgrst, 'reload schema';
