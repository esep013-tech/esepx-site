-- Ключ ЭЦП загружен — уходит из «Требует решения»; не принят — «Управление» → «Ошибки» с причиной и снова «загрузите заново»
-- (карточка docs/tasks/2026-12-09-ecp-status-trebuet.md; Жанна 09.12.2026: «ЭЦП Билецкой я загрузила, а стоит в Требует решения»).
--   • Строку держал срок старого ключа: companies.eds_valid_until меняется только когда компьютер ESEP примет новый ключ (inbox_done)
--     или проверит ГОСТ-ключ (gost_checked). До этого «ключ ЭЦП истёк / действует до … — загрузите новый» на Главной и задача кабинета
--     «Продление ключей ЭЦП» (my_auto_tasks, eds) оставались.
--   • private.ecp_eds_due — срок, по которому напоминать: новый ключ загружен и ждёт приёма / проверки (firm_secrets.ecp wait, check,
--     ok + need_check) — срок нового ключа из файла (прочитал браузер), нет срока — не напоминать; иначе — eds_valid_until.
--   • public.my_ecp_pending — то же для кабинета (Главная, список фирм, плашка фирмы): фирмы, где новый ключ ждёт, и его срок.
--   • public.admin_secret_errors — «Управление» → «Ошибки»: ключи ЭЦП и пароли порталов, которые компьютер ESEP не принял, с причиной.
--   • my_auto_tasks — правка вставкой (тело есть только в базе, как 20261208_auto_task_who.sql): срок eds — private.ecp_eds_due;
--     не получилось — след в «Управление» → «Ошибки» (admin_schema_warn), а не только notice.
-- Повторяемо: create or replace; правка my_auto_tasks пропускается, если уже сделана.

create or replace function private.ecp_eds_due(p_company uuid, p_until date)
returns date language sql stable security definer set search_path = '' as $$
  select case when s.company_id is null then p_until
              when s.file->>'valid_to' ~ '^\d{4}-\d{2}-\d{2}$' then (s.file->>'valid_to')::date
              else null end
  from (select 1) one
  left join public.firm_secrets s on s.company_id = p_company and s.kind = 'ecp'
    and (s.status in ('wait', 'check') or (s.status = 'ok' and coalesce(s.file->>'need_check', '') = 'true'));
$$;
revoke all on function private.ecp_eds_due(uuid, date) from public, anon, authenticated;

-- мои фирмы (любой участник — срок ЭЦП видят все), где новый ключ ЭЦП загружен и ждёт приёма или проверки: [{company_id, valid_to}]
create or replace function public.my_ecp_pending()
returns jsonb language sql stable security definer set search_path = '' as $$
  select coalesce(jsonb_agg(jsonb_build_object('company_id', s.company_id,
           'valid_to', case when s.file->>'valid_to' ~ '^\d{4}-\d{2}-\d{2}$' then s.file->>'valid_to' end)), '[]'::jsonb)
  from public.firm_secrets s join public.companies c on c.id = s.company_id and c.archived_at is null
  where s.kind = 'ecp' and (s.status in ('wait', 'check') or (s.status = 'ok' and coalesce(s.file->>'need_check', '') = 'true'))
    and exists (select 1 from public.memberships m where m.company_id = s.company_id and m.user_id = (select auth.uid()));
$$;
revoke all on function public.my_ecp_pending() from public, anon;
grant execute on function public.my_ecp_pending() to authenticated;

-- «Управление» → «Ошибки»: ключ ЭЦП или пароль портала не принят компьютером ESEP — фирма, вид, причина, кто и когда загрузил
create or replace function public.admin_secret_errors()
returns jsonb language plpgsql stable security definer set search_path = '' as $$
begin
  if not private.is_admin() then raise exception 'Только для администратора ESEP'; end if;
  return coalesce((select jsonb_agg(jsonb_build_object('company_id', s.company_id, 'name', c.name, 'kind', s.kind, 'error_text', s.error_text,
            'at', s.uploaded_at, 'by', coalesce(nullif(btrim(p.full_name), ''), p.email), 'old_works', coalesce(s.file->>'gost_rejected', '') = 'pending')
          order by s.uploaded_at desc nulls last)
    from public.firm_secrets s join public.companies c on c.id = s.company_id and c.archived_at is null
    left join public.profiles p on p.id = s.uploaded_by
    where s.status = 'error'), '[]'::jsonb);
end $$;
revoke all on function public.admin_secret_errors() from public, anon;
grant execute on function public.admin_secret_errors() to authenticated;

-- задача кабинета «Продление ключей ЭЦП»: срок — private.ecp_eds_due (новый ключ загружен — фирма уходит из задачи сразу).
-- Тело my_auto_tasks есть только в базе (боевое — db.esepx.kz, правки 20261208_ecp_inbox_1 / _auto_task_poruchit / _auto_task_who вставками),
-- поэтому правка — вставкой: опора «c.eds_valid_until from public.memberships» с любыми пробелами и переносами (регулярное выражение).
-- raise exception не ставим (остановит синхронизацию сервера, sync.sh — одна транзакция на файл). Итог проверяется ПОСЛЕ правки:
-- нет private.ecp_eds_due в теле — видимый след private.settings 'schema_warn:my_auto_tasks' (показывается администратору
-- в «Управление» → «Ошибки», admin_schema_warn); правка на месте — след снимается.
create or replace function public.admin_schema_warn()
returns jsonb language plpgsql stable security definer set search_path = '' as $$
begin
  if not private.is_admin() then raise exception 'Только для администратора ESEP'; end if;
  return coalesce((select jsonb_agg(jsonb_build_object('k', substr(k, 13), 'v', v) order by k) from private.settings where k like 'schema_warn:%'), '[]'::jsonb);
end $$;
revoke all on function public.admin_schema_warn() from public, anon;
grant execute on function public.admin_schema_warn() to authenticated;

do $$
declare d text; d2 text; err text;
begin
  select pg_get_functiondef(p.oid) into d from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'public' and p.proname = 'my_auto_tasks' limit 1;
  if d is null then err := 'функция my_auto_tasks не найдена';
  elsif position('private.ecp_eds_due' in d) = 0 then
    d2 := regexp_replace(d, 'c\.eds_valid_until(\s+from\s+public\.memberships\s)', 'private.ecp_eds_due(c.id, c.eds_valid_until) eds_valid_until\1');
    if d2 = d then err := 'не найдена опора «c.eds_valid_until from public.memberships» — срок ЭЦП в задаче «Продление ключей ЭЦП» не по новому ключу';
    else
      begin execute d2;
      exception when others then err := 'create or replace не прошёл: ' || sqlerrm; end;
    end if;
  end if;
  -- права — как в supabase/test-seed/grants-from-prod.sql
  revoke all on function public.my_auto_tasks() from public, anon, authenticated, service_role;
  grant execute on function public.my_auto_tasks() to authenticated, service_role;
  -- проверка итога по факту, а не по веткам выше
  select pg_get_functiondef(p.oid) into d from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'public' and p.proname = 'my_auto_tasks' limit 1;
  if d is null or position('private.ecp_eds_due' in d) = 0 then
    insert into private.settings (k, v) values ('schema_warn:my_auto_tasks',
      to_char(now() at time zone 'Asia/Almaty', 'DD.MM.YYYY HH24:MI') || ' · 20261209_ecp_status_trebuet.sql: ' || coalesce(err, 'правки нет в теле функции'))
    on conflict (k) do update set v = excluded.v;
    raise notice 'my_auto_tasks: срок ЭЦП не изменён — %', coalesce(err, 'правки нет');
  else
    delete from private.settings where k = 'schema_warn:my_auto_tasks';
  end if;
end $$;
