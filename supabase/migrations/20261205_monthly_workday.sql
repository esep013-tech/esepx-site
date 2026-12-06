-- 05.12.2026 (суббота) — расписания только в рабочие дни (производственный календарь РК: private.is_workday — пн–пт,
-- рабочие субботы из private.work_weekends, праздники и переносы из private.days_off).
-- Жалобы Жанны 05.12.2026: «в 9 утра пришло много отчётов, хотя выходной» и «пришла вечерняя сводка — договорённость только в рабочие дни».
--
-- 1) Месячный запуск серверных роботов (cron server-robots-monthly-5): 5-го числа, а если 5-е нерабочий — в ближайший рабочий день после него.
--    Cron срабатывает 5–12 числа в 09:00 Алматы, функция сама решает, сегодня ли «день запуска».
-- 2) Сводки в Telegram (cron notify-digest → private.notify_digest_kick): проверка рабочего дня из 20261121_work_calendar_digest
--    потерялась, когда 20261204_tg_consent.sql переписал функцию с версии 20261119 (без проверки). Возвращаем.
-- 3) Понедельничный запуск доверенностей и оригиналов (robots-monday-10): если понедельник праздник — в первый рабочий день недели.
--
-- Повторяемая: create or replace, cron — alter_job по имени (флаг active не трогаем). Рабочий день — только через private.is_workday.

-- 1. Месячный запуск серверных роботов
create or replace function private.server_robots_schedule() returns void
language plpgsql security definer set search_path to '' as $function$
declare r record; v_ids uuid[]; v_today date := (now() at time zone 'Asia/Qyzylorda')::date; v_due date; i int := 0;
begin
  -- день запуска: 5-е число, а если оно нерабочее — ближайший рабочий день после него
  v_due := (date_trunc('month', v_today) + interval '4 days')::date;
  while not private.is_workday(v_due) and i < 31 loop v_due := v_due + 1; i := i + 1; end loop;
  if v_today <> v_due then return; end if;

  for r in select id, code from public.robots where executor = 'server' and is_active loop
    select array_agg(cr.company_id) into v_ids from public.company_robots cr join public.companies co on co.id = cr.company_id and co.archived_at is null where cr.robot_id = r.id and cr.status = 'active' and cr.enabled and (not cr.is_trial or cr.trial_until is null or cr.trial_until > now());
    if v_ids is not null and not exists (select 1 from public.robot_runs x where x.robot_id = r.id and x.status in ('queued','running') and x.source = 'schedule') then
      insert into public.robot_runs(robot_id, company_ids, check_date, source, requested_by) values (r.id, v_ids, case when r.code = 'counterparty_debts' then (date_trunc('month', v_today) - interval '1 day')::date else v_today end, 'schedule', null);
    end if;
  end loop;
end $function$;
revoke all on function private.server_robots_schedule() from public, anon, authenticated;

-- 09:00 Алматы (04:00 UTC) с 5-го по 12-е: окно хватает на самые длинные праздники после 5-го
do $$ declare v_id bigint; begin
  select jobid into v_id from cron.job where jobname = 'server-robots-monthly-5';
  if v_id is null then
    perform cron.schedule('server-robots-monthly-5', '0 4 5-12 * *', 'select private.server_robots_schedule()');
  else
    perform cron.alter_job(v_id, schedule := '0 4 5-12 * *');
  end if;
end $$;

-- 2. Сводки: в нерабочий день сразу выходим, ничего не шлём и не отмечаем last_morning/last_evening
--    (дальше — дословно версия 20261204_tg_consent.sql). Сводка «прямо сейчас» по кнопке пользователя идёт мимо этой функции.
create or replace function private.notify_digest_kick() returns int
language plpgsql security definer set search_path to '' as $$
declare nowl timestamp := now() at time zone 'Asia/Almaty'; d date := nowl::date; tm time := nowl::time; r record; v_key text; v_url text; n int := 0;
begin
  if not private.is_workday(d) then return 0; end if;   -- сводки только в рабочие дни (решение Жанны 21.11.2026)
  if not private.tg_on('clients') then return 0; end if;
  select v into v_key from private.settings where k = 'server_robot_key';
  select nullif(v, '') into v_url from private.settings where k = 'functions_url';
  if v_key is null or v_url is null then return 0; end if;   -- адрес функций не задан — не вызываем
  for r in update public.notify_targets set last_morning = d
    where enabled and morning is not null and tm >= morning and (tm - morning) < interval '3 hours' and (last_morning is null or last_morning < d)
      and private.tg_consent_ok(owner_id, null) returning id loop
    perform net.http_post(url := v_url || '/tg-send',
      headers := jsonb_build_object('Content-Type', 'application/json', 'x-server-key', v_key),
      body := jsonb_build_object('digest', r.id, 'kind', 'morning'), timeout_milliseconds := 20000);
    n := n + 1;
  end loop;
  for r in update public.notify_targets set last_evening = d
    where enabled and evening is not null and tm >= evening and (tm - evening) < interval '3 hours' and (last_evening is null or last_evening < d)
      and private.tg_consent_ok(owner_id, null) returning id loop
    perform net.http_post(url := v_url || '/tg-send',
      headers := jsonb_build_object('Content-Type', 'application/json', 'x-server-key', v_key),
      body := jsonb_build_object('digest', r.id, 'kind', 'evening'), timeout_milliseconds := 20000);
    n := n + 1;
  end loop;
  return n;
end $$;
revoke all on function private.notify_digest_kick() from public, anon, authenticated;

-- 3. Доверенности и оригиналы по понедельникам в 10:00 Алматы: если понедельник нерабочий — в первый рабочий день недели
create or replace function private.robots_monday_10()
 returns void language plpgsql security definer set search_path to '' as $function$
declare r record; v_ids uuid[]; v_today date := (now() at time zone 'Asia/Almaty')::date; v_due date; i int := 0;
begin
  v_due := date_trunc('week', v_today)::date;   -- понедельник этой недели
  while not private.is_workday(v_due) and i < 6 loop v_due := v_due + 1; i := i + 1; end loop;
  if v_today <> v_due or not private.is_workday(v_today) then return; end if;

  for r in select id from public.robots where code in ('powers_of_attorney', 'missing_docs') and is_active loop
    select array_agg(cr.company_id) into v_ids from public.company_robots cr join public.companies co on co.id = cr.company_id and co.archived_at is null and co.onec_url is not null
     where cr.robot_id = r.id and cr.status = 'active' and cr.enabled and (not cr.is_trial or cr.trial_until is null or cr.trial_until > now());
    if v_ids is not null and not exists (select 1 from public.robot_runs x where x.robot_id = r.id and x.status in ('queued', 'running')) then
      insert into public.robot_runs(robot_id, company_ids, check_date, source, requested_by) values (r.id, v_ids, v_today, 'schedule', null);
    end if;
  end loop;
end $function$;
revoke all on function private.robots_monday_10() from public, anon, authenticated;

-- пн–пт 10:00 Алматы (05:00 UTC); функция запускает роботов только в первый рабочий день недели
do $$ declare v_id bigint; begin
  select jobid into v_id from cron.job where jobname = 'robots-monday-10';
  if v_id is null then
    perform cron.schedule('robots-monday-10', '0 5 * * 1-5', 'select private.robots_monday_10()');
  else
    perform cron.alter_job(v_id, schedule := '0 5 * * 1-5');
  end if;
end $$;

-- Проверка (esep-test):
--   select jobname, schedule, active from cron.job where jobname in ('server-robots-monthly-5', 'robots-monday-10', 'notify-digest');
--   select private.notify_digest_kick();   -- в субботу/воскресенье/праздник: 0
--   select private.server_robots_schedule();  -- 05.12.2026 (суббота): ничего не ставит; 07.12.2026 (пн) — ставит
