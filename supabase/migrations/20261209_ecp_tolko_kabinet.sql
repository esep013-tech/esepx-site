-- Ключ ЭЦП — только загруженный через кабинет; уход с Яндекс.Диска (карточка docs/tasks/2026-12-09-ecp-tolko-kabinet.md,
-- ответы Жанны 09.12.2026).
--   • «Ключ есть» (private.ecp_known) — только firm_secrets.ecp в статусе wait / ok / check (загружен через кабинет).
--     ecp_vault_at и eds_checked_at «ключом» больше не считаются → напоминание «загрузите ключ ЭЦП в кабинет» у всех фирм без кабинетного ключа.
--   • «Прежний ключ» (private.ecp_legacy) — ключа из кабинета нет, но компьютер ESEP в последнем отчёте хранилища (vault-sync.ps1 → vault_report)
--     назвал фирму: у ESEP есть ключ, переданный до кабинета, и он лежит в папке ключей компьютера ESEP (C:\ESEP\ЭЦП\<БИН>\прежний\).
--     Срока нет: прежний ключ работает, пока клиент не загрузит ключ в кабинет (ответ Жанны 09.12.2026, п. 1; ecp_legacy_until не нужен).
--   • Время последнего отчёта хранилища — private.settings ecp_vault_report_at (пишет vault_report); фирма «в отчёте» — ecp_vault_at не раньше
--     этого времени минус час. Выключенный компьютер ESEP не превращает прежние ключи в «нет ключа».
--   • Ключей ещё вне папки ключей (Яндекс.Диск и пр.) — число из отчёта: private.settings ecp_yandex_left / ecp_yandex_at (vault_report_left).
--   • Защита «нет отчёта 2 суток — молчим» (ecp_vault_live) снята: правило больше не зависит от хранилища.
-- Сигнатуры прежние (create or replace), новые поля — в jsonb. Новая функция — vault_report_left (только service role). Повторяемо.

comment on column public.companies.ecp_vault_at is
  'Когда компьютер ESEP последний раз видел у фирмы прежний ключ ЭЦП (передан до кабинета, лежит в C:\ESEP\ЭЦП\<БИН>\прежний\). Пишет только robot-api vault_report.';

-- ключ ЭЦП загружен через кабинет (ждёт приёма, принят или ГОСТ проверяется — второй раз не просим)
create or replace function private.ecp_known(p_company uuid)
returns boolean language sql stable security definer set search_path = '' as $$
  select exists (select 1 from public.firm_secrets s where s.company_id = p_company and s.kind = 'ecp' and s.status in ('wait', 'ok', 'check'));
$$;

-- время последнего отчёта хранилища (vault_report); нет — по самому свежему ecp_vault_at (отчёты до 09.12.2026)
create or replace function private.ecp_vault_report_at()
returns timestamptz language sql stable security definer set search_path = '' as $$
  select coalesce((select case when trim(v) ~ '^\d{4}-\d{2}-\d{2}' then trim(v)::timestamptz end from private.settings where k = 'ecp_vault_report_at'),
                  (select max(ecp_vault_at) from public.companies));
$$;

-- роботы фирмы работают на прежнем ключе ESEP: ключа из кабинета нет, а в последнем отчёте хранилища фирма есть
create or replace function private.ecp_legacy(p_company uuid)
returns boolean language sql stable security definer set search_path = '' as $$
  select not private.ecp_known(p_company)
     and exists (select 1 from public.companies c where c.id = p_company and c.ecp_vault_at is not null
                 and c.ecp_vault_at >= private.ecp_vault_report_at() - interval '1 hour');
$$;

revoke all on function private.ecp_known(uuid) from public, anon, authenticated;
revoke all on function private.ecp_vault_report_at() from public, anon, authenticated;
revoke all on function private.ecp_legacy(uuid) from public, anon, authenticated;

-- «Требует решения»: мои фирмы (право менять реквизиты), где роботам нужен ключ ЭЦП, а в кабинет он не загружен.
-- legacy — роботы пока работают на прежнем ключе ESEP (строка «загрузите ключ ЭЦП в кабинет»), иначе — «нет ключа ЭЦП»
create or replace function public.my_ecp_missing()
returns jsonb language plpgsql stable security definer set search_path = '' as $$
begin
  if auth.uid() is null then return '[]'::jsonb; end if;
  return coalesce((select jsonb_agg(jsonb_build_object('company_id', q.id, 'name', q.name, 'robots', q.robots, 'suspended', q.susp,
                                                       'legacy', private.ecp_legacy(q.id)) order by q.name)
    from (select c.id, c.name, private.ecp_robots(c.id) robots,
                 -- приостановлена с учётом срока «до» (как fgSuspended в кабинете)
                 coalesce(c.reports_suspended, false) and (c.reports_suspended_until is null
                   or c.reports_suspended_until >= (now() at time zone 'Asia/Almaty')::date) susp
            from public.companies c
           where c.archived_at is null
             and exists (select 1 from public.memberships m where m.company_id = c.id and m.user_id = auth.uid())
             and public.firm_can(c.id, 'req_edit')) q
   where jsonb_array_length(q.robots) > 0 and not private.ecp_known(q.id) and not private.ecp_closing(q.id)), '[]'::jsonb);
end $$;
revoke all on function public.my_ecp_missing() from public, anon;
grant execute on function public.my_ecp_missing() to authenticated;

-- одна фирма — для страницы робота, блока «ЭЦП» и окна пробного периода (любой участник фирмы; без секретов: да/нет, дата, роботы)
create or replace function public.firm_ecp_state(p_company uuid)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare v_rb jsonb; v_known boolean; v_legacy boolean; v_close boolean;
begin
  if auth.uid() is null or not exists (select 1 from public.memberships where company_id = p_company and user_id = auth.uid()) then
    return null;
  end if;
  v_rb := private.ecp_robots(p_company); v_known := private.ecp_known(p_company);
  v_legacy := private.ecp_legacy(p_company); v_close := private.ecp_closing(p_company);
  return jsonb_build_object('robots', v_rb, 'known', v_known, 'legacy', v_legacy,
    'vault_at', (select ecp_vault_at from public.companies where id = p_company),
    'closing', v_close, 'can_edit', public.firm_can(p_company, 'req_edit'),
    'need', jsonb_array_length(v_rb) > 0 and not v_known and not v_close
            and exists (select 1 from public.companies where id = p_company and archived_at is null));
end $$;
revoke all on function public.firm_ecp_state(uuid) from public, anon;
grant execute on function public.firm_ecp_state(uuid) to authenticated;

-- «Управление → Ошибки»: ключ ЭЦП не загружен через кабинет у N фирм (на прежнем ключе / без ключа), ключей вне папки ключей — X
create or replace function public.admin_ecp_missing()
returns jsonb language plpgsql stable security definer set search_path = '' as $$
begin
  if not private.is_admin() then raise exception 'Только для администратора ESEP'; end if;
  return jsonb_build_object(
    'vault_last', (select case when trim(v) ~ '^\d{4}-\d{2}-\d{2}' then trim(v)::timestamptz end from private.settings where k = 'ecp_vault_report_at'),
    'yandex_left', (select case when trim(v) ~ '^\d{1,6}$' then trim(v)::int end from private.settings where k = 'ecp_yandex_left'),
    'yandex_at', (select case when trim(v) ~ '^\d{4}-\d{2}-\d{2}' then trim(v)::timestamptz end from private.settings where k = 'ecp_yandex_at'),
    'firms', coalesce((select jsonb_agg(jsonb_build_object('company_id', q.id, 'name', q.name, 'robots', q.robots, 'legacy', private.ecp_legacy(q.id)) order by q.name)
      from (select c.id, c.name, private.ecp_robots(c.id) robots from public.companies c where c.archived_at is null) q
     where jsonb_array_length(q.robots) > 0 and not private.ecp_known(q.id) and not private.ecp_closing(q.id)), '[]'::jsonb));
end $$;
revoke all on function public.admin_ecp_missing() from public, anon;
grant execute on function public.admin_ecp_missing() to authenticated;

-- компьютер ESEP (robot-api vault_report, только service role): у этих БИН прежний ключ лежит в папке ключей → ecp_vault_at = now();
-- время отчёта — в private.settings ecp_vault_report_at (по нему ecp_legacy отличает «в последнем отчёте» от давно пропавших)
create or replace function public.vault_report(p_bins text[])
returns jsonb language plpgsql security definer set search_path = '' as $$
declare n int; t timestamptz := now();
begin
  update public.companies set ecp_vault_at = t
   where archived_at is null and bin = any(coalesce(p_bins, '{}'::text[]));
  get diagnostics n = row_count;
  insert into private.settings (k, v) values ('ecp_vault_report_at', t::text) on conflict (k) do update set v = excluded.v;
  return jsonb_build_object('ok', true, 'marked', n);
end $$;
revoke all on function public.vault_report(text[]) from public, anon, authenticated;
grant execute on function public.vault_report(text[]) to service_role;

-- компьютер ESEP (robot-api vault_report, поле yandex): сколько записей хранилища ещё ссылаются на ключ вне папки ключей — только число
create or replace function public.vault_report_left(p_left int)
returns jsonb language plpgsql security definer set search_path = '' as $$
begin
  if p_left is null or p_left < 0 or p_left > 100000 then return jsonb_build_object('ok', false); end if;
  insert into private.settings (k, v) values ('ecp_yandex_left', p_left::text) on conflict (k) do update set v = excluded.v;
  insert into private.settings (k, v) values ('ecp_yandex_at', now()::text) on conflict (k) do update set v = excluded.v;
  return jsonb_build_object('ok', true);
end $$;
revoke all on function public.vault_report_left(int) from public, anon, authenticated;
grant execute on function public.vault_report_left(int) to service_role;
