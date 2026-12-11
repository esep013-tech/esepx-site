-- Адрес 1С роботам UiPath — только фирмам, подтверждённым в базе (карточка docs/tasks/2026-12-11-parol-robota-po-firme.md, правки контролёра).
-- UiPath берёт пароль «Робота» из хранилища по адресу базы, адрес — из кабинета: robot-api firms и robot-sync (sync_take — «Диагностика»).
-- Одно место для обоих — public.onec_robot_firms: фирма в состоянии wrong_base / unconfirmed (private.onec_firm_state) получает
-- onec_url '' и onec_error, у робота фирмы — строка robot_status onec_access; у остальных фирм списка (и без адреса 1С) строка снимается.
-- sync_take правится вставкой по опоре (тело есть только в базах); не вышло — след private.settings 'schema_warn:sync_take'
-- («Управление» → «Ошибки»), файл не падает. Идемпотентно.

create or replace function public.onec_robot_firms(p_robot uuid, p_ids uuid[])
returns jsonb language plpgsql security definer set search_path = '' as $$
declare v jsonb; v_bad uuid[]; v_err constant text := 'Адрес 1С фирмы не совпадает с подключённой базой — подключите 1С заново';
begin
  with f as (select co.id, co.bin, co.name, co.onec_url,
                    case when co.onec_url is not null then private.onec_firm_state(co.id) end st
               from public.companies co where co.id = any(coalesce(p_ids, '{}')))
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
      and s.company_id = any(coalesce(p_ids, '{}')) and not (s.company_id = any(v_bad));
  end if;
  return v;
end $$;
revoke all on function public.onec_robot_firms(uuid, uuid[]) from public, anon, authenticated;
grant execute on function public.onec_robot_firms(uuid, uuid[]) to service_role;

-- подтвердили фирму — снять «не подтверждена» из последней проверки связи (onec-check пишет code 'unconfirmed')
create or replace function public.onec_firm_confirm(p_company uuid, p_on boolean, p_by uuid default null)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare v_base text; v_by uuid;
begin
  if not (private.is_admin() or (select auth.role()) = 'service_role') then raise exception 'Только для администратора ESEP'; end if;
  v_by := coalesce(auth.uid(), p_by);
  select private.onec_base(onec_url) into v_base from public.companies where id = p_company;
  if v_base is null then return jsonb_build_object('ok', false, 'error', 'У фирмы не указан адрес 1С (https)'); end if;
  if p_on then
    insert into private.onec_firm_ok (company_id, base, src, by, at) values (p_company, v_base, 'admin', v_by, now())
    on conflict (company_id, base) do update set src = 'admin', by = excluded.by, at = now();
    update public.companies set onec_check = null where id = p_company and onec_check->>'code' = 'unconfirmed';
  else
    delete from private.onec_firm_ok where company_id = p_company;
  end if;
  insert into public.secret_log(company_id, kind, action, user_id, note)
  values (p_company, 'onec', case when p_on then 'accepted' else 'replaced' end, v_by,
          case when p_on then 'Администратор ESEP подтвердил фирму в базе 1С' else 'Подтверждение фирмы в базе 1С снято' end);
  return jsonb_build_object('ok', true, 'state', private.onec_firm_state(p_company));
end $$;
revoke all on function public.onec_firm_confirm(uuid, boolean, uuid) from public, anon;
grant execute on function public.onec_firm_confirm(uuid, boolean, uuid) to authenticated, service_role;

-- sync_take: список фирм заявки — через onec_robot_firms (вставка по опоре; метка onec_robot_firms в теле)
do $$
declare d text; d2 text; err text;
begin
  select pg_get_functiondef(p.oid) into d from pg_proc p join pg_namespace n on n.oid = p.pronamespace
   where n.nspname = 'public' and p.proname = 'sync_take' limit 1;
  if d is null then err := 'функция sync_take не найдена';
  elsif position('onec_robot_firms' in d) = 0 and d !~ 'v_robot\s+uuid' then
    err := 'в sync_take нет переменной v_robot uuid — вставку не делаем, функцию не трогаем';
  elsif position('onec_robot_firms' in d) = 0 then
    d2 := regexp_replace(d,
      $q$select\s+coalesce\(jsonb_agg\(jsonb_build_object\('bin',\s*co\.bin,\s*'onec_url',\s*co\.onec_url,\s*'name',\s*co\.name\)\s*order by co\.name\),\s*'\[\]'::jsonb\)\s+into v_firms from public\.companies co where co\.id = any\(s\.company_ids\);$q$,
      $q$v_firms := public.onec_robot_firms(v_robot, s.company_ids);  -- адрес 1С только фирмам, подтверждённым в базе (20261211_zzzzz_onec_robot_firms.sql)$q$);
    if d2 = d then err := 'не найдена опора «select coalesce(jsonb_agg(jsonb_build_object(''bin'', co.bin, ''onec_url'', co.onec_url, ''name'', co.name) … into v_firms …»';
    else
      begin execute d2;
      exception when others then err := 'create or replace не прошёл: ' || sqlerrm; end;
    end if;
  end if;
  select pg_get_functiondef(p.oid) into d from pg_proc p join pg_namespace n on n.oid = p.pronamespace
   where n.nspname = 'public' and p.proname = 'sync_take' limit 1;
  if d is null or position('onec_robot_firms' in d) = 0 then
    insert into private.settings (k, v) values ('schema_warn:sync_take',
      to_char(now() at time zone 'Asia/Almaty', 'DD.MM.YYYY HH24:MI') || ' · 20261211_zzzzz_onec_robot_firms.sql: ' || coalesce(err, 'правки нет в теле функции')
        || ' — «Диагностика» (UiPath) получает адрес 1С и у фирм, не подтверждённых в базе')
    on conflict (k) do update set v = excluded.v;
    raise notice 'sync_take: правки нет — %', coalesce(err, 'правки нет');
  else
    delete from private.settings where k = 'schema_warn:sync_take';
  end if;
end $$;
