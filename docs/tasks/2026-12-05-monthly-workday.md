# Расписания только в рабочие дни (месячный запуск роботов, сводки)

Статус: проверка кода
Размер: срочная

## Задача
Жанна, 05.12.2026 (суббота): «Сегодня в 9 утра пришло много отчётов, хотя выходной и автозапусков не должно быть».
И в 18:06: «Сейчас пришла вечерняя сводка. Была договорённость — только в рабочие дни».
Сводки и отчёты клиентам — только в рабочие дни по производственному календарю РК (`private.is_workday`).

## План
- cron `server-robots-monthly-5` ('0 4 5 * *') → '0 4 5-12 * *'; `private.server_robots_schedule()` запускает только в «день запуска»:
  5-е число, если рабочий, иначе ближайший рабочий день после него. Остальная логика — дословно.
- `private.notify_digest_kick()` — вернуть проверку рабочего дня (решение 21.11.2026).
- Прочие расписания — проверить, нет ли той же ошибки.
- Версия кабинета не нужна (только сервер), GUIDE не меняется.

## Критерии приёмки
- [ ] esep-test: `select jobname, schedule, active from cron.job where jobname in ('server-robots-monthly-5','robots-monday-10','notify-digest')` → '0 4 5-12 * *', '0 5 * * 1-5', флаг active прежний.
- [ ] В выходной `select private.notify_digest_kick()` → 0, `last_morning/last_evening` не меняются.
- [ ] В выходной/не в день запуска `select private.server_robots_schedule()` и `private.robots_monday_10()` не создают `robot_runs`.
- [ ] Рядом не сломалось: сводка «прямо сейчас» по кнопке в профиле работает в любой день (идёт мимо `notify_digest_kick`).

## Риски
- Тела `private.ls_kgd_kick`, `vat_check_kick` (есть снимок), `onec_banks_kick`, `robot-tasks-daily`, `diag-workdays-7`, `kn-group-report` в репозитории нет — не трогала, см. «Сделано».
- `20261205_kz_switch.sql` включил ВСЕ задания cron на сервере (`move.sh` не сохраняет флаг active из облака): задания, выключенные в облаке, на сервере теперь работают.

## Сделано
- Ветка `dev/monthly-workday`, файл `supabase/migrations/20261205_monthly_workday.sql`.
- Причина вечерней сводки: проверка рабочего дня в `notify_digest_kick` была добавлена 21.11 только в базе (в репозитории — лишь `20261121_work_calendar_digest.md`);
  `20261204_tg_consent.sql` переписал функцию с версии 20261119 без проверки → с 04.12 сводки идут и в выходные. Суббота 05.12 — первый выходной после этого.
- Изменено: `server_robots_schedule` (+ cron 5–12 числа), `notify_digest_kick` (+ `is_workday`), `robots_monday_10` (cron пн–пт, запуск в первый рабочий день недели — если понедельник праздник).
  Рабочий день считается только через `private.is_workday`; `next_workday` не используется (его определения в репозитории нет).
- Не трогала: `vat-threshold-daily` (robot-1c vatCheck только пишет обороты в фирмы, сообщений не создаёт), `oked-daily` (сверка ОКЭД, задача при расхождении),
  `ls-kgd-morning` (платежи КГД в `ls_kgd`), `onec-banks-daily` (счета из 1С для задачи) — обновление данных без отчётов клиентам;
  `diag-workdays-7`, `robot-tasks-daily`, `kn-group-report` — исходников нет, нужна проверка в базе (SQL ниже).
- Проверила сама: локальный PostgreSQL 16 с заглушками схемы (cron.job/alter_job, is_workday, settings, robots…), миграция дважды подряд без ошибок;
  суббота → `notify_digest_kick()` = 0, рабочий день → 1; дни запуска: дек 2026 → 07.12 (пн), янв 2027 → 06.01 (05.01 в заглушке праздник), март 2027 → 05.03;
  неделя 22.03.2027 (Наурыз в заглушке) → 23.03; в «день запуска» ставится run с check_date 2026-11-30 у counterparty_debts. В esep-test не применяла (нет доступа к базе из этой сессии).

Диагностика на сервере (db.esepx.kz) / esep-test:
```sql
select jobid, jobname, schedule, active, command from cron.job order by jobname;
select private.is_workday('2026-12-05'), private.is_workday('2026-12-07');
select * from private.work_weekends;  select count(*), min(d), max(d) from private.days_off;
select pg_get_functiondef('private.notify_digest_kick()'::regprocedure) like '%is_workday%';
select p.proname, pg_get_functiondef(p.oid) like '%is_workday%' as has_check
  from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname in ('private','public') and p.oid in (
    select ('private.' || substring(command from 'private\.([a-z0-9_]+)\('))::regproc from cron.job where command ~ 'private\.[a-z0-9_]+\(');
select j.jobname, d.start_time at time zone 'Asia/Almaty', d.status, left(d.return_message, 80)
  from cron.job_run_details d join cron.job j using (jobid)
  where d.start_time > '2026-12-05 00:00+05' order by d.start_time;
```

## Проверка кода

**Доработать** (контролёр, 05.12.2026, коммит 6f906b9).

Важное:
- `supabase/migrations/20261205_monthly_workday.sql:14-29` (`private.server_robots_schedule`) — в репозитории нет ни одной прежней версии этой функции (ни в migrations, ни в sql-snapshots), а в карточке сказано «остальная логика — дословно» и «в базу доступа не было». Проверить «ничего не потеряно» нельзя, а миграции из `main` боевой db.esepx.kz применяет сам: если в настоящем теле есть ещё что-то (другие роботы, проверка «уже запускали в этом месяце», вызов функции и т. п.), оно молча пропадёт. Нужно: снять `pg_get_functiondef('private.server_robots_schedule()'::regprocedure)` с боевого (и esep-test), положить в `supabase/sql-snapshots/2026-12-05-server-robots-schedule-prod.sql` и показать в карточке, что новое тело отличается только блоком «день запуска» (3 строки + `v_due`, `i`). Заодно убедиться, что в снятом теле нет адреса облака — в ветке его нет, но если он был в настоящем теле, его надо брать из `private.settings` `functions_url`.

Мелочи (можно не держать выпуск):
- `:20-21` — если праздники сдвинут день запуска дальше 12-го, месяц пропускается молча. По календарю 2026–2027 и худшему случаю (5-е суббота + праздники пн–ср) день запуска не позже 10-го — запас есть; можно добавить `raise notice`/запись в журнал, если `v_due` > 12.
- `private.is_workday` и `days_off` в репозитории только описаны (`20261121_work_calendar_digest.md`) — перед применением в esep-test проверить, что функция там есть (иначе ошибка будет не при миграции, а при первом запуске cron). `days_off` заполнен по 2027 год — календарь 2028 добавить в конце 2027.
- `revoke … from public, anon, authenticated` без `service_role` (в `grants-from-prod.sql` у `notify_digest_kick` — с ним). Вреда нет: `create or replace` сохраняет прежние права.

Проверено и в порядке:
- `notify_digest_kick` — дословно равна версии из `20261204_tg_consent.sql`, отличие ровно одна строка `if not private.is_workday(d) then return 0;` первой; адрес из `functions_url`, проверка `tg_on`/`tg_consent_ok` на месте.
- `robots_monday_10` — тело равно версии `20261202_monday_robot_tasks.sql` + выбор первого рабочего дня недели; запуск ровно один раз в неделю (только при `v_today = v_due`), неделя целиком праздничная — пропуск. `date_trunc('week'/'month', date)` проверен в PostgreSQL 16 при поясах UTC, Asia/Almaty, UTC+14, UTC-8 — результат не зависит от пояса сессии cron.
- Даты: 5-е суббота → пн 7-е (дек 2026); макс. день запуска 2026–2030 по проверке — 10-е; окно cron 5–12 достаточно.
- `security definer` + `search_path to ''`, все имена со схемой; cron — `alter_job` по имени, `active` не трогается; миграция повторяемая; адреса облака `tmmzufjavpczqgyxbgeh` в ветке нет; с `20261205_kz_fix_urls.sql` не пересекается (идёт после неё по имени файла, нужные функции URL не содержат).
- Версия кабинета и GUIDE не нужны — только сервер.

## Тест

## Жанна

## Выпуск
