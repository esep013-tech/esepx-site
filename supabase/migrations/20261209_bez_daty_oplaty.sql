-- Роботов без даты оплаты быть не должно (решения Жанны 09.12.2026, карточка 2026-12-09-podarok-peredacha.md):
-- 1) «Готов к работе» ставит дату «Оплачено до» сам: подарок владельца → оплаченный период фирмы → пробный период фирмы.
--    Оплаты нет — робот не включается: «ждёт оплаты» (enabled = false, paid_off_at, даты нет), фирме — «оплатите в «Оплате»»; включится после оплаты.
-- 2) В «Подписках» дату нельзя убрать (пустая дата не сохраняется).
-- 3) Старые подключения без даты — список для администратора admin_paid_until_missing() с предлагаемой датой и
--    admin_paid_until_fill() «Проставить даты отмеченным». Сама миграция данные НЕ меняет.
-- Существующие функции не меняются: новые функции и триггеры, без DROP.

-- какую дату «Оплачено до» дать подключению: подарок владельца, оплаченный период фирмы, пробный период фирмы (null — оплаты нет)
create or replace function private.paid_until_suggest(p_company uuid, p_robot uuid, out d date, out basis text)
language plpgsql stable security definer set search_path = '' as $$
declare v_today date := (now() at time zone 'Asia/Almaty')::date;
begin
  select g.paid_until into d from public.companies c join public.user_gifts g on g.user_id = c.owner_id
   where c.id = p_company and g.paid_until >= v_today;
  if d is not null then basis := 'gift'; return; end if;
  select max(cr.paid_until) into d from public.company_robots cr
   where cr.company_id = p_company and cr.robot_id <> p_robot and not cr.gift and not cr.is_trial
     and cr.paid_until >= v_today and cr.paid_off_at is null;
  if d is not null then basis := 'firm'; return; end if;
  select max((cr.trial_until at time zone 'Asia/Almaty')::date) into d from public.company_robots cr
   where cr.company_id = p_company and cr.is_trial and cr.trial_until is not null
     and (cr.trial_until at time zone 'Asia/Almaty')::date >= v_today;
  if d is not null then basis := 'trial'; return; end if;
  basis := null;
end $$;
revoke all on function private.paid_until_suggest(uuid, uuid) from public, anon, authenticated;

-- 1) «Готов к работе» (status setup → active, любым путём): дата по подарку / оплате / пробному, иначе «ждёт оплаты»
create or replace function private.ready_paid_until()
returns trigger language plpgsql security definer set search_path = '' as $$
declare v_today date := (now() at time zone 'Asia/Almaty')::date; s record; v_name text; v_firm text;
begin
  if new.status is distinct from 'active' or old.status = 'active' then return new; end if;
  if coalesce(new.gift, false) or coalesce(new.is_trial, false) then return new; end if;   -- подарочный контролёр и пробный — по своим правилам
  if new.paid_until is not null and new.paid_until >= v_today then return new; end if;      -- уже оплачен (оплата до настройки)
  select * into s from private.paid_until_suggest(new.company_id, new.robot_id);
  if s.d is not null then
    perform private.pay_log('paid_until_edit', new.company_id, new.robot_id, jsonb_build_object('paid_until', new.paid_until),
                            jsonb_build_object('paid_until', s.d, 'ready', true, 'basis', s.basis));
    new.paid_until := s.d; new.paid_off_at := null; new.paid_warned7_at := null; new.paid_warned1_at := null;
    return new;
  end if;
  -- оплаты нет: робот не включается, ждёт оплаты; включит его оплата (pay_confirm) или дата администратора
  new.enabled := false; new.paid_off_at := coalesce(new.paid_off_at, now());
  select name into v_name from public.robots where id = new.robot_id;
  select name into v_firm from public.companies where id = new.company_id;
  perform private.pay_log('wait_pay', new.company_id, new.robot_id, null, jsonb_build_object('paid_until', new.paid_until, 'robot', v_name));
  insert into public.events(company_id, robot_id, title, body, severity, status, details)
  values (new.company_id, new.robot_id, 'Робот «' || coalesce(v_name, '') || '» ждёт оплаты',
          'Робот «' || coalesce(v_name, '') || '» по фирме «' || coalesce(v_firm, '') || '» настроен, но не оплачен, поэтому пока не работает. '
            || 'Оплатите его в разделе «Оплата» — робот включится сразу после оплаты.',
          'warning', 'new', jsonb_build_object('kind', 'pay_sub', 'step', 'wait_pay'));
  return new;
end $$;
revoke all on function private.ready_paid_until() from public, anon, authenticated;
create or replace trigger zz_ready_paid_until before update of status on public.company_robots
  for each row execute function private.ready_paid_until();

-- робот «ждёт оплаты» (даты нет, на паузе) клиент сам не включает: остаётся выключенным до оплаты (без ошибки — сохраняются остальные роботы)
create or replace function private.wait_pay_keep_off()
returns trigger language plpgsql security definer set search_path = '' as $$
begin
  if new.enabled and not old.enabled and new.paid_until is null and new.paid_off_at is not null
     and not coalesce(new.gift, false) and not coalesce(new.is_trial, false) and new.status = 'active'
     and auth.uid() is not null and not private.is_admin() then
    new.enabled := false;
  end if;
  return new;
end $$;
revoke all on function private.wait_pay_keep_off() from public, anon, authenticated;
create or replace trigger zz_wait_pay_keep_off before update of enabled on public.company_robots
  for each row execute function private.wait_pay_keep_off();

-- 2) дату «Оплачено до» нельзя убрать (было: «Подписки» → стереть дату → робот бессрочный)
create or replace function private.paid_until_no_clear()
returns trigger language plpgsql security definer set search_path = '' as $$
begin
  if old.paid_until is not null and new.paid_until is null and not coalesce(new.gift, false) then
    raise exception 'Дату «Оплачено до» нельзя убрать — роботов без даты оплаты быть не должно. Поставьте дату.' using errcode = 'P0001';
  end if;
  return new;
end $$;
revoke all on function private.paid_until_no_clear() from public, anon, authenticated;
create or replace trigger zz_paid_until_no_clear before update of paid_until on public.company_robots
  for each row execute function private.paid_until_no_clear();

-- 3) список подключений без даты (настроенные, не пробные, не подарочные контролёры) и предлагаемая дата
create or replace function public.admin_paid_until_missing()
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare v_eom date := (date_trunc('month', (now() at time zone 'Asia/Almaty')) + interval '1 month - 1 day')::date;
begin
  if not private.is_admin() then raise exception 'Только для администратора ESEP'; end if;
  return coalesce((select jsonb_agg(jsonb_build_object(
      'company_id', x.company_id, 'firm', x.firm, 'bin', x.bin, 'robot_id', x.robot_id, 'robot', x.robot,
      'enabled', x.enabled, 'activated_at', x.activated_at, 'created_at', x.created_at,
      'date', coalesce(x.d, v_eom), 'basis', coalesce(x.basis, 'month'))
      order by x.firm, x.sort_order)
    from (select cr.company_id, co.name as firm, co.bin, cr.robot_id, rb.name as robot, rb.sort_order, cr.enabled, cr.activated_at, cr.created_at, s.d, s.basis
            from public.company_robots cr
            join public.companies co on co.id = cr.company_id and co.archived_at is null
            join public.robots rb on rb.id = cr.robot_id
            cross join lateral private.paid_until_suggest(cr.company_id, cr.robot_id) s
           where cr.paid_until is null and not cr.gift and not cr.is_trial and cr.status = 'active' and cr.paid_off_at is null) x), '[]'::jsonb);
end $$;
revoke all on function public.admin_paid_until_missing() from public, anon;
grant execute on function public.admin_paid_until_missing() to authenticated;

-- «Проставить даты отмеченным»: p_items = [{company_id, robot_id, date}]; только где даты всё ещё нет; журнал; фирме — одно сообщение
create or replace function public.admin_paid_until_fill(p_items jsonb)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare v_today date := (now() at time zone 'Asia/Almaty')::date; it record; n integer := 0; f record; v_days integer; v_done jsonb := '[]'::jsonb;
begin
  if not private.is_admin() then raise exception 'Только для администратора ESEP'; end if;
  if jsonb_typeof(p_items) is distinct from 'array' or jsonb_array_length(p_items) = 0 then raise exception 'Отметьте подключения'; end if;
  for it in select (e->>'company_id')::uuid as c, (e->>'robot_id')::uuid as r, (e->>'date')::date as d from jsonb_array_elements(p_items) e loop
    if it.d is null or it.d < v_today or it.d > v_today + 1100 then raise exception 'Проверьте дату «Оплачено до»: не раньше сегодня и не дальше трёх лет'; end if;
    update public.company_robots set paid_until = it.d, paid_warned7_at = null, paid_warned1_at = null
     where company_id = it.c and robot_id = it.r and paid_until is null and not gift and not is_trial;
    if found then
      n := n + 1;
      perform private.pay_log('paid_until_edit', it.c, it.r, jsonb_build_object('paid_until', null), jsonb_build_object('paid_until', it.d, 'fill', true));
      v_done := v_done || jsonb_build_object('c', it.c, 'd', it.d, 'name', (select rb.name from public.robots rb where rb.id = it.r));
    end if;
  end loop;
  select coalesce(max(remind_days), 7) into v_days from public.pay_settings where id = 1;
  for f in select x.c as company_id, x.d, co.name as firm, string_agg(x.name, ', ' order by x.name) as names
             from jsonb_to_recordset(v_done) as x(c uuid, d date, name text) join public.companies co on co.id = x.c
            group by x.c, x.d, co.name loop
    insert into public.events(company_id, title, body, severity, status, details)
    values (f.company_id, 'Роботы оплачены до ' || to_char(f.d, 'DD.MM.YYYY'),
            'Подписка на роботов по фирме «' || f.firm || '» оплачена до ' || to_char(f.d, 'DD.MM.YYYY') || ': ' || f.names || '. '
              || 'За ' || v_days || ' дн. до конца придёт напоминание. Дата — во вкладке «Роботы и отчёты».',
            'info', 'new', jsonb_build_object('kind', 'pay_sub', 'step', 'paid', 'paid_until', f.d));
  end loop;
  return jsonb_build_object('robots', n);
end $$;
revoke all on function public.admin_paid_until_fill(jsonb) from public, anon;
grant execute on function public.admin_paid_until_fill(jsonb) to authenticated;
