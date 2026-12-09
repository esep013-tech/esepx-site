-- Утренняя сводка Telegram, блок «Мои задачи на сегодня и просроченные»: отбор и дата — по крайнему сроку задачи, а не по «Сроку» (началу)
-- (карточка docs/tasks/2026-12-09-svodka-srok-zadach.md; Жанна 09.12.2026: «в сводках прилетают задачи со сроком постановки, а не крайним сроком»).
--   Было: u.due_date <= d и 'due' = u.due_date — «Оплата налогов за декабрь · срок был 26.11.2026» при крайнем сроке 25.01, а задачи только
--   с крайним сроком (без «Срока») в сводку не попадали вовсе.
--   Стало: крайний срок задачи = greatest(u.due_date, u.deadline) — позднее из «Срока» и «Крайнего срока» (как панель задач кабинета, tasksLoad);
--   'due' — он же, 'time' — время крайнего срока (или «Срока», если крайнего нет). У повторяющихся задач каждый период — своя строка
--   user_tasks со своим крайним сроком (tasks_repeat), так что это срок текущего периода.
-- Тело notify_digest_data есть только в базе (20261204_tg_consent.sql, 20261208_ecp_inbox_1.sql — вставки), поэтому правка — вставкой
-- по регулярному выражению (любые пробелы и переносы). raise exception не ставим (sync.sh — одна транзакция на файл). Итог проверяется
-- ПОСЛЕ правки: старого отбора не осталось и новый есть — иначе след private.settings 'schema_warn:notify_digest_data_tasks' (свой ключ: блок ЭЦП той же функции правит 20261209_ecp_svodka_eds.sql со следом 'schema_warn:notify_digest_data')
-- (admin_schema_warn → «Управление» → «Ошибки»); правка на месте — след снимается. Повторяемо: уже исправленное не трогает.

do $$
declare d text; d2 text; err text;
  ok_new constant text := 'greatest(u.due_date, u.deadline) <= d';
begin
  select pg_get_functiondef(p.oid) into d from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'public' and p.proname = 'notify_digest_data' limit 1;
  if d is null then err := 'функция notify_digest_data не найдена';
  elsif position(ok_new in d) = 0 then
    -- что выводится: 'due' — крайний срок, 'time' — его время; порядок — по крайнему сроку
    d2 := regexp_replace(d,
      'jsonb_build_object\(\s*''title''\s*,\s*u\.title\s*,\s*''due''\s*,\s*u\.due_date\s*\)\s+order\s+by\s+u\.due_date\s*\)',
      'jsonb_build_object(''title'', u.title, ''due'', greatest(u.due_date, u.deadline), ''time'', to_char(case when u.deadline is not null and (u.due_date is null or u.deadline > u.due_date) then u.deadline_time else u.due_time end, ''HH24:MI'')) order by greatest(u.due_date, u.deadline), u.title)');
    if d2 = d then err := 'не найдена опора «''due'', u.due_date) order by u.due_date» — дата задач в утренней сводке не по крайнему сроку';
    else
      -- что отбирается: крайний срок сегодня или раньше (а не «Срок» — начало)
      d := d2;
      d2 := regexp_replace(d, 'u\.due_date\s+is\s+not\s+null\s+and\s+u\.due_date\s*<=\s*d\M', ok_new);
      if d2 = d then err := 'не найдена опора «u.due_date is not null and u.due_date <= d» — отбор задач в утренней сводке не по крайнему сроку';
      else
        begin execute d2;
        exception when others then err := 'create or replace не прошёл: ' || sqlerrm; end;
      end if;
    end if;
  end if;
  -- права не меняются: create or replace их сохраняет
  -- проверка итога по факту
  select pg_get_functiondef(p.oid) into d from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'public' and p.proname = 'notify_digest_data' limit 1;
  if d is null or position(ok_new in d) = 0 or position('''due'', greatest(u.due_date, u.deadline)' in d) = 0 then
    insert into private.settings (k, v) values ('schema_warn:notify_digest_data_tasks',
      to_char(now() at time zone 'Asia/Almaty', 'DD.MM.YYYY HH24:MI') || ' · 20261209_svodka_srok_zadach.sql: ' || coalesce(err, 'правки нет в теле функции'))
    on conflict (k) do update set v = excluded.v;
    raise notice 'notify_digest_data: задачи в утренней сводке не по крайнему сроку — %', coalesce(err, 'правки нет');
  else
    delete from private.settings where k = 'schema_warn:notify_digest_data_tasks';
  end if;
end $$;
