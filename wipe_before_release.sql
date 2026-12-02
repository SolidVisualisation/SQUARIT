-- SQUARIT: reset all leaderboards right before the public release.
-- Run in the Supabase SQL editor. It deletes data for good, so run it once, at launch.
-- Keeps: banned (blocked players), players_seen and the analytics events.
begin;
delete from public.scores;       -- RACE and Daily scores (and Daily ghosts, if stored there)
delete from public.lab_scores;   -- LAB scores
delete from public.score_log;    -- audit log of submitted scores
commit;
-- check:  select count(*) from public.scores;  select count(*) from public.lab_scores;
