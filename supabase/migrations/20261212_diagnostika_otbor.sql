-- «Диагностика поступлений и реализаций» (UiPath) — только готовые фирмы (Жанна 11.12.2026 14:31, карточка docs/tasks/2026-12-11-diagnostika-otbor.md).
-- Робот зашёл в 1С фирмы без ключа ЭЦП (вошёл по старому общему паролю). Теперь отбор — в одном месте, на сервере:
-- public.onec_robot_firms (её зовут sync_take, robot-sync «все фирмы» и robot-api firms) у робота esf_diagnostics отдаёт только фирмы,
-- где всё готово (private.diag_not_ready = null). По отсеянной — строка robot_status 'not_ready' у робота фирмы («✕ Не проверено: …»),
-- у готовой строка снимается. У остальных роботов onec_robot_firms работает как раньше (onec_url '' + onec_error + строка onec_access).
-- Не готова, если (все причины сразу, через «; »):
--   • нет БИН/ИИН (12 цифр);
--   • нет адреса 1С или он не https (private.onec_firm_state = no_url);
--   • адрес 1С не совпадает с подключённой базой / фирма не подтверждена в базе (wrong_base / unconfirmed);
--   • у базы нет своего пароля «Робота» в private.onec_cred (common: общий старый пароль не считается, ошибка пароля — тоже);
--   • у «Робота» нет прав администратора (onec_cred.full_rights = false; null — «не проверены» — не отсеивает, о нём «Подключить 1С заново»);
--   • ключа ЭЦП нет: нет принятого ключа в кабинете (firm_secrets.ecp ok) и нет прежнего ключа на компьютере ESEP (отчёт хранилища);
--     загружен, но не принят (wait / check) или не принят компьютером ESEP (error) — тоже не готова;
--   • ключ ЭЦП просрочен (срок — private.ecp_eds_due: срок принятого ключа, иначе companies.eds_valid_until).
-- Архивные фирмы в список не попадают (без строки статуса). Опоры (функции и колонки других файлов) проверяются: чего-то нет — след
-- private.settings 'schema_warn:diag_otbor' («Управление» → «Ошибки»), файл не падает. Идемпотентно.

do $$
declare miss text[] := '{}';
begin
  if to_regprocedure('private.onec_firm_state(uuid)') is null then miss := miss || 'private.onec_firm_state'::text; end if;
  if to_regprocedure('private.onec_base(text)') is null then miss := miss || 'private.onec_base'::text; end if;
  if to_regprocedure('private.ecp_eds_due(uuid, date)') is null then miss := miss || 'private.ecp_eds_due'::text; end if;
  if to_regprocedure('private.ecp_vault_report_at()') is null then miss := miss || 'private.ecp_vault_report_at'::text; end if;
  if to_regprocedure('private.onec_wrong_base(uuid, text[], jsonb)') is null then miss := miss || 'private.onec_wrong_base'::text; end if;
  if not exists (select 1 from information_schema.columns where table_schema = 'private' and table_name = 'onec_cred' and column_name = 'full_rights') then
    miss := miss || 'private.onec_cred.full_rights'::text; end if;
  if not exists (select 1 from information_schema.columns where table_schema = 'public' and table_name = 'companies' and column_name = 'ecp_vault_at') then
    miss := miss || 'public.companies.ecp_vault_at'::text; end if;
  if cardinality(miss) > 0 then
    insert into private.settings (k, v) values ('schema_warn:diag_otbor',
      to_char(now() at time zone 'Asia/Almaty', 'DD.MM.YYYY HH24:MI') || ' · 20261212_diagnostika_otbor.sql: нет ' || array_to_string(miss, ', ')
        || ' — отбор фирм «Диагностики» (private.diag_not_ready) упадёт при запуске робота')
    on conflict (k) do update set v = excluded.v;
    raise notice 'diag_otbor: нет опор — %', array_to_string(miss, ', ');
  else
    delete from private.settings where k = 'schema_warn:diag_otbor';
  end if;
end $$;

-- почему фирма не готова к «Диагностике поступлений и реализаций»: null — готова, иначе причины простыми словами через «; »
create or replace function private.diag_not_ready(p_company uuid)
returns text language plpgsql stable security definer set search_path = '' as $$
declare co public.companies; v_st text; v_full boolean; v_ecp text; v_vault boolean; v_until date; r text[] := '{}';
        v_onec constant text := ' — «Задачи» → «Подключить 1С заново»';
        v_key constant text := ' в «Карточка фирмы» → «ЭЦП»';
begin
  select * into co from public.companies where id = p_company;
  if co.id is null then return 'фирма не найдена'; end if;
  if regexp_replace(coalesce(co.bin, ''), '\D', '', 'g') !~ '^\d{12}$' then
    r := r || 'нет БИН/ИИН фирмы — заполните в «Карточка фирмы»'::text;
  end if;
  -- 1С: адрес, база, свой пароль «Робота», права
  v_st := private.onec_firm_state(p_company);
  if v_st = 'no_url' then
    r := r || case when nullif(btrim(coalesce(co.onec_url, '')), '') is null then 'нет адреса 1С — укажите «Адрес облачной 1С» в «Карточка фирмы»'
                   else 'адрес 1С должен начинаться с https:// — исправьте «Адрес облачной 1С» в «Карточка фирмы»' end;
  elsif v_st in ('wrong_base', 'unconfirmed') then
    r := r || ('адрес 1С фирмы не совпадает с подключённой базой' || v_onec);
  elsif v_st = 'common' then
    r := r || ('база 1С не подключена' || v_onec);
  elsif v_st = 'ok' then
    select c.full_rights into v_full from private.onec_cred c where c.base = private.onec_base(co.onec_url);
    if v_full is false then r := r || ('у «Робота» в 1С нет прав администратора' || v_onec); end if;
  end if;
  -- ключ ЭЦП: принят в кабинете или прежний ключ на компьютере ESEP (в последнем отчёте хранилища)
  select s.status into v_ecp from public.firm_secrets s where s.company_id = p_company and s.kind = 'ecp';
  v_vault := co.ecp_vault_at is not null and co.ecp_vault_at >= private.ecp_vault_report_at() - interval '1 hour';
  if v_ecp = 'ok' or v_vault then
    v_until := case when v_ecp = 'ok' then private.ecp_eds_due(p_company, co.eds_valid_until) else co.eds_valid_until end;
    if v_until < (now() at time zone 'Asia/Almaty')::date then
      r := r || ('ключ ЭЦП просрочен (действовал до ' || to_char(v_until, 'DD.MM.YYYY') || ') — загрузите новый' || v_key);
    end if;
  elsif v_ecp in ('wait', 'check') then
    r := r || 'ключ ЭЦП ещё не принят компьютером ESEP — проверим после приёма'::text;
  elsif v_ecp = 'error' then
    r := r || ('ключ ЭЦП не принят компьютером ESEP — загрузите заново' || v_key);
  else
    r := r || ('нет ключа ЭЦП — загрузите' || v_key);
  end if;
  return case when cardinality(r) > 0 then array_to_string(r, '; ') end;
end $$;
revoke all on function private.diag_not_ready(uuid) from public, anon, authenticated;

-- список фирм для робота UiPath (sync_take, robot-sync, robot-api firms).
-- esf_diagnostics — только готовые фирмы (private.diag_not_ready), по остальным строка robot_status 'not_ready';
-- другие роботы — как раньше: фирме, не подтверждённой в базе, onec_url '' и onec_error, строка onec_access.
create or replace function public.onec_robot_firms(p_robot uuid, p_ids uuid[])
returns jsonb language plpgsql security definer set search_path = '' as $$
declare v jsonb; v_bad uuid[]; v_err constant text := 'Адрес 1С фирмы не совпадает с подключённой базой — подключите 1С заново';
        v_code text; v_ids uuid[] := coalesce(p_ids, '{}'); v_nr jsonb;
begin
  select code into v_code from public.robots where id = p_robot;
  if v_code = 'esf_diagnostics' then
    -- причина считается один раз на фирму; готовые — в список, неготовые — в строку статуса
    select coalesce(jsonb_agg(jsonb_build_object('id', f.id, 'bin', f.bin, 'name', f.name, 'onec_url', f.onec_url) order by f.name)
                      filter (where f.why is null), '[]'::jsonb),
           coalesce(jsonb_agg(jsonb_build_object('id', f.id, 'why', f.why)) filter (where f.why is not null), '[]'::jsonb)
      into v, v_nr
      from (select co.id, co.bin, co.name, co.onec_url, private.diag_not_ready(co.id) why
              from public.companies co where co.id = any(v_ids) and co.archived_at is null) f;
    insert into public.robot_status (company_id, robot_id, key, label, at)
    select (x->>'id')::uuid, p_robot, 'not_ready', '✕ Не проверено: ' || (x->>'why'), now() from jsonb_array_elements(v_nr) x
    on conflict (company_id, robot_id, key) do update set label = excluded.label, at = excluded.at;
    delete from public.robot_status s where s.robot_id = p_robot and s.key = 'not_ready' and s.company_id = any(v_ids)
       and not exists (select 1 from jsonb_array_elements(v_nr) x where (x->>'id')::uuid = s.company_id);
    -- у «Диагностики» причина «адрес не совпадает» — в not_ready; прежняя строка onec_access не нужна
    delete from public.robot_status s where s.robot_id = p_robot and s.key = 'onec_access' and s.company_id = any(v_ids);
    return v;
  end if;

  with f as (select co.id, co.bin, co.name, co.onec_url,
                    case when co.onec_url is not null then private.onec_firm_state(co.id) end st
               from public.companies co where co.id = any(v_ids))
  select coalesce(jsonb_agg(jsonb_build_object('id', f.id, 'bin', f.bin, 'name', f.name,
                    'onec_url', case when f.st in ('wrong_base', 'unconfirmed') then '' else f.onec_url end)
                  || case when f.st in ('wrong_base', 'unconfirmed') then jsonb_build_object('onec_error', v_err) else '{}'::jsonb end
                  order by f.name), '[]'::jsonb),
         coalesce(array_agg(f.id) filter (where f.st in ('wrong_base', 'unconfirmed')), '{}')
    into v, v_bad from f;
  if p_robot is not null then
    insert into public.robot_status (company_id, robot_id, key, label, at)
    select b, p_robot, 'onec_access', '✕ ' || v_err, now() from unnest(v_bad) b
    on conflict (company_id, robot_id, key) do update set label = excluded.label, at = excluded.at;
    delete from public.robot_status s where s.robot_id = p_robot and s.key = 'onec_access'
      and s.company_id = any(v_ids) and not (s.company_id = any(v_bad));
  end if;
  return v;
end $$;
revoke all on function public.onec_robot_firms(uuid, uuid[]) from public, anon, authenticated;
grant execute on function public.onec_robot_firms(uuid, uuid[]) to service_role;

-- sync_take должна звать onec_robot_firms (20261211_zzzzz_onec_robot_firms.sql); нет — отбор по заявке не работает, след в «Ошибках»
do $$
declare d text;
begin
  select pg_get_functiondef(p.oid) into d from pg_proc p join pg_namespace n on n.oid = p.pronamespace
   where n.nspname = 'public' and p.proname = 'sync_take' limit 1;
  if d is null or position('onec_robot_firms' in d) = 0 then
    insert into private.settings (k, v) values ('schema_warn:diag_otbor_sync_take',
      to_char(now() at time zone 'Asia/Almaty', 'DD.MM.YYYY HH24:MI') || ' · 20261212_diagnostika_otbor.sql: sync_take не зовёт onec_robot_firms'
        || ' — «Диагностика» (UiPath) по заявке получает и неготовые фирмы')
    on conflict (k) do update set v = excluded.v;
    raise notice 'diag_otbor: sync_take без onec_robot_firms';
  else
    delete from private.settings where k = 'schema_warn:diag_otbor_sync_take';
  end if;
end $$;
