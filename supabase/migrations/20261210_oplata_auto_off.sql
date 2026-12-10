-- Оплата: пауза роботов после конца «Оплачено до» — всегда, без выключателя (решение Жанны 10.12.2026 12:42;
-- карточка docs/tasks/2026-12-10-oplata-bez-vyklyuchatelya.md). В «Управление → Оплаты» выключателя auto_off больше нет.
--   1) pay_settings.auto_off = true (по умолчанию тоже true); смена — строкой в журнале настроек (pay_log 'settings_edit'), как при сохранении.
--      Тела, которые читают поле (user_gift_owner_change из dev/podarok-peredacha и любые будущие), видят «включено».
--   2) pay_tick и pay_guard: проверка auto_off заменяется на true — пауза и запрет включения не зависят от поля.
--   3) admin_pay_settings_save: поле auto_off из запроса не читается — выключить нельзя (v_off := true).
-- Тела функций есть в 20261204_oplata_1/2/2v.sql и 20261209_buhgalter_podarok_2.sql (pay_guard), поэтому правка — вставкой по опоре
-- (регулярное выражение, любые пробелы), без DROP; create or replace сохраняет права. raise exception не ставим (sync.sh — одна
-- транзакция на файл). Итог проверяется ПОСЛЕ правки; не вышло — след private.settings 'schema_warn:pay_auto_off'
-- («Управление» → «Ошибки»); всё на месте — след снимается. Повторяемо: исправленное не трогает.

-- 1) поле
alter table public.pay_settings alter column auto_off set default true;
insert into public.pay_settings(id) values (1) on conflict (id) do nothing;
do $$
begin
  if exists (select 1 from public.pay_settings where id = 1 and auto_off is distinct from true) then
    update public.pay_settings set auto_off = true, updated_at = now() where id = 1;
    perform private.pay_log('settings_edit', null, null, jsonb_build_object('auto_off', false), jsonb_build_object('auto_off', true));
  end if;
end $$;

-- 2–3) функции
do $$
declare d text; d2 text; err text := ''; f record;
  mark constant text := '/* auto_off всегда (10.12.2026) */';
begin
  for f in select * from (values
      ('private', 'pay_tick',  'coalesce\(\s*s\.auto_off\s*,\s*false\s*\)'),
      ('private', 'pay_guard', 'coalesce\(\s*\(\s*select\s+auto_off\s+from\s+public\.pay_settings\s+where\s+id\s*=\s*1\s*\)\s*,\s*false\s*\)'),
      ('public',  'admin_pay_settings_save', 'v_off\s*:=\s*case\s+when\s+p\s*\?\s*''auto_off''\s+then\s+coalesce\(\s*\(\s*p\s*->>\s*''auto_off''\s*\)::boolean\s*,\s*false\s*\)\s+else\s+s\.auto_off\s+end')
    ) t(sch, fn, rx) loop
    select pg_get_functiondef(p.oid) into d from pg_proc p join pg_namespace n on n.oid = p.pronamespace
     where n.nspname = f.sch and p.proname = f.fn limit 1;
    if d is null then err := err || ' ' || f.fn || ': функция не найдена;'; continue; end if;
    if position(mark in d) > 0 and d !~ f.rx then continue; end if;   -- уже исправлено
    d2 := regexp_replace(d, f.rx, case when f.fn = 'admin_pay_settings_save' then 'v_off := true ' || mark else 'true ' || mark end, 'g');
    if d2 = d then err := err || ' ' || f.fn || ': не найдена опора auto_off;'; continue; end if;
    begin execute d2;
    exception when others then err := err || ' ' || f.fn || ': create or replace не прошёл: ' || sqlerrm || ';'; end;
  end loop;
  -- проверка итога по факту: метка есть, старых проверок нет
  for f in select * from (values ('private', 'pay_tick'), ('private', 'pay_guard'), ('public', 'admin_pay_settings_save')) t(sch, fn) loop
    select pg_get_functiondef(p.oid) into d from pg_proc p join pg_namespace n on n.oid = p.pronamespace
     where n.nspname = f.sch and p.proname = f.fn limit 1;
    if d is null or position(mark in d) = 0
       or d ~ 'coalesce\(\s*s\.auto_off\s*,\s*false\s*\)'
       or d ~ 'select\s+auto_off\s+from\s+public\.pay_settings'
       or d ~ 'p\s*->>\s*''auto_off''' then
      err := err || ' ' || f.fn || ': правки нет в теле функции;';
    end if;
  end loop;
  if (select auto_off from public.pay_settings where id = 1) is distinct from true then err := err || ' pay_settings.auto_off не true;'; end if;
  if err <> '' then
    insert into private.settings (k, v) values ('schema_warn:pay_auto_off',
      to_char(now() at time zone 'Asia/Almaty', 'DD.MM.YYYY HH24:MI') || ' · 20261210_oplata_auto_off.sql:' || err)
    on conflict (k) do update set v = excluded.v;
    raise notice 'pay_auto_off: пауза после конца оплаты не закреплена —%', err;
  else
    delete from private.settings where k = 'schema_warn:pay_auto_off';
  end if;
end $$;
