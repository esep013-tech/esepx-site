-- Снимок функций с боевого esep-cabinet на 03.12.2026 (для доработки «пробный период»). Только для чтения.
CREATE OR REPLACE FUNCTION public.start_robot_trial(p_company uuid, p_robot uuid)
 RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path TO ''
AS $function$
declare v_need text[];
begin
  if not private.has_role(p_company, array['owner'::public.member_role, 'chief_accountant','service'::public.member_role]) then
    raise exception 'Пробный период могут включить владелец и главный бухгалтер';
  end if;
  select needs_access into v_need from public.robots where id = p_robot and is_active;
  if v_need is null then raise exception 'Робот не найден'; end if;
  if exists (select 1 from unnest(v_need) k where not exists
       (select 1 from public.company_accesses a where a.company_id = p_company and a.kind = k)) then
    raise exception 'Для пробного периода нужны настроенные доступы';
  end if;
  if exists (select 1 from public.company_robots where company_id = p_company and robot_id = p_robot) then
    raise exception 'Этот робот уже подключён или был на пробном периоде';
  end if;
  insert into public.company_robots(company_id, robot_id, enabled, status, is_trial, requested_by)
  values (p_company, p_robot, true, 'setup', true, auth.uid());
end $function$;

CREATE OR REPLACE FUNCTION public.admin_set_robot_status(p_company uuid, p_robot uuid, p_status robot_setup_status)
 RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path TO ''
AS $function$
declare v_name text; v_need text[]; v_trial boolean;
begin
  if not private.is_admin() then raise exception 'Только для администратора ESEP'; end if;
  update public.company_robots
     set status = p_status,
         activated_at = case when p_status = 'active' then now() end,
         activated_by = case when p_status = 'active' then auth.uid() end,
         trial_until = case when p_status = 'active' and is_trial then now() + interval '14 days' else null end
   where company_id = p_company and robot_id = p_robot
   returning is_trial into v_trial;
  if not found then raise exception 'Подключение не найдено'; end if;
  if p_status = 'active' then
    select name, needs_access into v_name, v_need from public.robots where id = p_robot;
    insert into public.company_accesses(company_id, kind)
      select p_company, k from unnest(v_need) k on conflict do nothing;
    insert into public.events(company_id, robot_id, title, body, severity, status)
    values (p_company, p_robot, 'Робот «' || v_name || '» готов к работе',
            case when v_trial then 'Пробный период — 14 дней. Сообщения робота будут появляться здесь.'
                 else 'Настройка завершена. Сообщения робота будут появляться здесь.' end, 'info', 'new');
  end if;
end $function$;

CREATE OR REPLACE FUNCTION public.robot_connect_many(p_robot uuid, p_companies uuid[], p_on boolean DEFAULT true)
 RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path TO ''
AS $function$
declare c uuid; cur uuid[]; ok int := 0; bad jsonb := '[]'; nm text;
begin
  if cardinality(coalesce(p_companies, '{}')) > 500 then raise exception 'Не больше 500 фирм за раз'; end if;
  foreach c in array coalesce(p_companies, '{}') loop
    begin
      select coalesce(array_agg(robot_id), '{}') into cur from public.company_robots where company_id = c and enabled and private.sees_robot(c, robot_id);
      if p_on then cur := array(select distinct x from unnest(cur || p_robot) x); else cur := array_remove(cur, p_robot); end if;
      perform public.set_firm_robots(c, cur);
      ok := ok + 1;
    exception when others then
      select name into nm from public.companies where id = c;
      bad := bad || jsonb_build_object('name', coalesce(nm, '?'), 'why', sqlerrm);
    end;
  end loop;
  return jsonb_build_object('ok', ok, 'bad', bad);
end $function$;
