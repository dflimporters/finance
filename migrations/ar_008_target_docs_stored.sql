-- Collections stopped loading (summary took 15s for signed-in users, limit is 8s): ar_month_target_docs re-read every
-- daily AR snapshot of the month on each request (30 of them by 30 Nov) and gets slower every day.
-- Fix: the result is now stored once a day instead of recomputed per request.
--   ar_month_target_docs_live   the full calculation (what ar_month_target_docs used to be); not readable by the app
--   ar_month_target_docs_mat    stored copy, same RLS as ar_month_targets (all reps, or only the rep's own rows)
--   ar_refresh_target_docs()    rebuilds the stored copy from the live calculation (cron 12:20 UTC, after ar-freeze-month 12:15)
--   ar_month_target_docs        now a view over the stored copy (same columns), so ar_month_summary and the page are unchanged
-- The AR data itself only changes with the daily syncs (payments 10:30 UTC, aging 11:00 UTC, freeze 12:15 UTC), so a daily
-- refresh after them shows the same numbers; call ar_refresh_target_docs() by hand to refresh sooner.

-- step 1 (migration ar_008a): table, policy, live view, refresh function
create table if not exists public.ar_month_target_docs_mat (
  month date, doc_type text, ref_nbr text, currency text, customer_id text, customer_name text,
  rep_code text, rep_name text, due_date date, source text, bal numeric, orig numeric(18,4), late_adj numeric, small_adj numeric
);
create index if not exists ar_mtd_mat_month_rep on public.ar_month_target_docs_mat (month, rep_code);
create index if not exists ar_mtd_mat_month_doc on public.ar_month_target_docs_mat (month, doc_type, ref_nbr);
alter table public.ar_month_target_docs_mat enable row level security;
drop policy if exists ar_mtd_mat_read on public.ar_month_target_docs_mat;
create policy ar_mtd_mat_read on public.ar_month_target_docs_mat for select
  using ((select ar_sees_all()) or (rep_code <> '' and rep_code = (select ar_my_rep_code())));
revoke all on public.ar_month_target_docs_mat from anon, authenticated;
grant select on public.ar_month_target_docs_mat to authenticated;

do $do$
declare d text;
begin
  select pg_get_viewdef('public.ar_month_target_docs'::regclass, true) into d;
  execute 'create or replace view public.ar_month_target_docs_live with (security_invoker = true) as ' || d;
end $do$;
revoke all on public.ar_month_target_docs_live from anon, authenticated, public;

create or replace function public.ar_refresh_target_docs() returns integer
language plpgsql security definer set search_path = public set statement_timeout = '300s' as $fn$
declare n integer;
begin
  delete from ar_month_target_docs_mat;
  insert into ar_month_target_docs_mat
    select month, doc_type, ref_nbr, currency, customer_id, customer_name, rep_code, rep_name, due_date, source, bal, orig, late_adj, small_adj
      from ar_month_target_docs_live;
  get diagnostics n = row_count;
  return n;
end $$;
revoke all on function public.ar_refresh_target_docs() from public, anon, authenticated;

-- step 2: run select public.ar_refresh_target_docs() once, then point the app's view at the stored copy and schedule it
-- (applied as ar_008a..d, in that order; the first refresh was run between c and d)
create or replace view public.ar_month_target_docs with (security_invoker = true) as
  select month, doc_type, ref_nbr, currency, customer_id, customer_name, rep_code, rep_name, due_date, source, bal, orig, late_adj, small_adj
    from public.ar_month_target_docs_mat;
select cron.schedule('ar-refresh-target-docs', '20 12 * * *', 'select public.ar_refresh_target_docs()');
-- extra early run just after the aging sync (11:00 UTC) so each day's numbers show ~70 minutes sooner (migration ar_008e)
select cron.schedule('ar-refresh-target-docs-early', '10 11 * * *', 'select public.ar_refresh_target_docs()');
