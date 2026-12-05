-- Состояние расписаний на сервере db.esepx.kz — только для администратора ESEP (только чтение).
create or replace function public.kz_cron_status()
returns table(jobname text, schedule text, active boolean, last_start timestamptz, last_status text, runs_1h bigint, fails_1h bigint)
language plpgsql security definer set search_path = public, cron, pg_temp as $$
begin
  if not private.is_admin() then raise exception 'only admin'; end if;
  return query
  select j.jobname::text, j.schedule::text, j.active,
    (select max(d.start_time) from cron.job_run_details d where d.jobid = j.jobid),
    (select d.status::text from cron.job_run_details d where d.jobid = j.jobid order by d.start_time desc limit 1),
    (select count(*) from cron.job_run_details d where d.jobid = j.jobid and d.start_time > now() - interval '1 hour'),
    (select count(*) from cron.job_run_details d where d.jobid = j.jobid and d.start_time > now() - interval '1 hour' and d.status = 'failed')
  from cron.job j order by j.jobname;
end $$;
revoke all on function public.kz_cron_status() from public, anon;
grant execute on function public.kz_cron_status() to authenticated;
