-- Утренняя сводка Telegram, блок «ЭЦП»: срок — по новому ключу, «один ключ — одна запись» (карточка docs/tasks/2026-12-09-ecp-status-trebuet.md;
-- Жанна 09.12.2026: в сводке «ИП Билецкая — до 17.12.2026», хотя новый ключ уже загружен; «по одному ключу — одна задача»).
--   • private.digest_eds(фирмы, день) — строки блока: новый ключ загружен и ждёт приёма / проверки — срок по нему (private.ecp_eds_due),
--     дальше 30 дней или неизвестен — фирмы нет; ключ не принят — {err: причина, until: срок прежнего ключа}.
--   • notify_digest_data — правка вставкой (полного тела в репозитории нет, после 20261204_tg_consent.sql его меняла 20261208_ecp_inbox_1.sql):
--     запрос блока eds заменяется вызовом private.digest_eds; опора — регулярное выражение (любые пробелы и переносы).
--     raise exception не ставим (остановит синхронизацию сервера). Итог проверяется после правки: нет private.digest_eds в теле —
--     след private.settings 'schema_warn:notify_digest_data' («Управление» → «Ошибки», admin_schema_warn); правка на месте — след снимается.
--   • Задача «Продление ключей ЭЦП» в блоке «к сроку» по фирме из блока «ЭЦП» не повторяется — это делает tg-send.
-- Повторяемо: create or replace; правка пропускается, если уже сделана.

create or replace function private.digest_eds(p_f uuid[], p_d date)
returns jsonb language sql stable security definer set search_path = '' as $$
  select coalesce(jsonb_agg(x order by (x ? 'err') desc, x->>'until' nulls first, x->>'name'), '[]'::jsonb) from (
    select case when s.status = 'error'
                then jsonb_build_object('name', c.name, 'until', c.eds_valid_until, 'err', coalesce(nullif(btrim(s.error_text), ''), 'компьютер ESEP не принял'))
                else jsonb_build_object('name', c.name, 'until', private.ecp_eds_due(c.id, c.eds_valid_until)) end x
    from public.companies c
    left join public.firm_secrets s on s.company_id = c.id and s.kind = 'ecp'
    where c.id = any(coalesce(p_f, '{}'::uuid[])) and c.archived_at is null
      and (s.status = 'error'
           or (private.ecp_eds_due(c.id, c.eds_valid_until) is not null and private.ecp_eds_due(c.id, c.eds_valid_until) <= p_d + 30))) q;
$$;
revoke all on function private.digest_eds(uuid[], date) from public, anon, authenticated;

do $$
declare d text; d2 text; err text;
begin
  select pg_get_functiondef(p.oid) into d from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'public' and p.proname = 'notify_digest_data' limit 1;
  if d is null then err := 'функция notify_digest_data не найдена';
  elsif position('private.digest_eds' in d) = 0 then
    d2 := regexp_replace(d, 'select\s+coalesce\(jsonb_agg\(jsonb_build_object\(''name'',\s*c\.name,\s*''until'',\s*c\.eds_valid_until\)[^;]*;', 'v := private.digest_eds(f, d);');
    if d2 = d then err := 'не найден запрос блока «ЭЦП» — в утренней сводке срок ЭЦП не по новому ключу';
    else
      begin execute d2;
      exception when others then err := 'create or replace не прошёл: ' || sqlerrm; end;
    end if;
  end if;
  select pg_get_functiondef(p.oid) into d from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'public' and p.proname = 'notify_digest_data' limit 1;
  if d is null or position('private.digest_eds' in d) = 0 then
    insert into private.settings (k, v) values ('schema_warn:notify_digest_data',
      to_char(now() at time zone 'Asia/Almaty', 'DD.MM.YYYY HH24:MI') || ' · 20261209_ecp_svodka_eds.sql: ' || coalesce(err, 'правки нет в теле функции'))
    on conflict (k) do update set v = excluded.v;
    raise notice 'notify_digest_data: блок ЭЦП не изменён — %', coalesce(err, 'правки нет');
  else
    delete from private.settings where k = 'schema_warn:notify_digest_data';
  end if;
end $$;
