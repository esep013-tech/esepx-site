-- Перенос базы в РК (05.12.2026): кабинет переключён на db.esepx.kz.
-- Применяется синхронизацией сервера (ops/kz/sync.sh). В облаке не применять — там расписания выключены.
select count(cron.alter_job(jobid, active := true)) from cron.job;
update public.app_version set v = '2026-12-05.6', at = now() where id = 1;
