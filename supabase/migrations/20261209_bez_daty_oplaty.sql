-- Роботов без даты оплаты быть не должно (решения Жанны 09.12.2026, карточка 2026-12-09-podarok-peredacha.md):
-- 1) «Готов к работе» ставит дату «Оплачено до» сам: подарок владельца → пробный период фирмы.
--    Оплаты нет — робот не включается: «ждёт оплаты» (enabled = false, paid_off_at, даты нет), фирме — «оплатите в «Оплате»»; включится после оплаты.
--    Решения Жанны 09.12 вечер: основания «оплаченный период фирмы» нет — новый робот у платящего клиента ждёт оплаты своего счёта;
--    при «ждёт оплаты» прежнее «Робот готов к работе» не отправляется (п. 4); «Сделать платным» в «Пробных» ставит дату = конец пробного (п. 5).
-- 2) В «Подписках» дату нельзя убрать (пустая дата не сохраняется).
-- 3) Старые подключения без даты — список для администратора admin_paid_until_missing() с предлагаемой датой и
--    admin_paid_until_fill() «Проставить даты отмеченным». Сама миграция данные НЕ меняет.
-- Без DROP. Существующие функции меняются только в п. 4 (admin_set_robot_status — вставкой по опоре) и п. 5 (admin_trial_make_paid — тело из 20261204_oplata_2e.sql + дата).

-- какую дату «Оплачено до» дать подключению: подарок владельца, пробный период фирмы (null — оплаты нет).
-- p_robot не используется (основание «оплаченный период фирмы» убрано решением Жанны 09.12); подпись прежняя, без DROP.
create or replace function private.paid_until_suggest(p_company uuid, p_robot uuid, out d date, out basis text)
language plpgsql stable security definer set search_path = '' as $$
declare v_today date := (now() at time zone 'Asia/Almaty')::date;
begin
  select g.paid_until into d from public.companies c join public.user_gifts g on g.user_id = c.owner_id
   where c.id = p_company and g.paid_until >= v_today;
  if d is not null then basis := 'gift'; return; end if;
  select max((cr.trial_until at time zone 'Asia/Almaty')::date) into d from public.company_robots cr
   where cr.company_id = p_company and cr.is_trial and cr.trial_until is not null
     and (cr.trial_until at time zone 'Asia/Almaty')::date >= v_today;
  if d is not null then basis := 'trial'; return; end if;
  basis := null;
end $$;
revoke all on function private.paid_until_suggest(uuid, uuid) from public, anon, authenticated;

-- 1) «Готов к работе» (status setup → active, любым путём): дата по подарку / пробному, иначе «ждёт оплаты»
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
                            jsonb_build_object('paid_until', s.d, 'ready', true, 'basis', s.basis)
                              || case when s.basis = 'gift' then jsonb_build_object('user_gift', true) else '{}'::jsonb end);   -- подарок: снимается при передаче
    if not new.enabled and new.paid_off_at is not null then new.enabled := true; end if;   -- была пауза по оплате (ждёт оплаты) — дата есть, работает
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

-- 4) одно сообщение: робот встал «ждёт оплаты» (в этой же транзакции записан wait_pay) — «Робот готов к работе» не отправляется.
-- Тело admin_set_robot_status в репозитории есть (20261203_trial_stage1.sql / _trial_promo.sql), но порядок их применения
-- в базах мог быть разным, поэтому правка — вставкой по опоре, без DROP и без raise (sync.sh — одна транзакция на файл).
-- Итог проверяется ПОСЛЕ правки: нет метки ready_wait_pay в теле — след private.settings 'schema_warn:admin_set_robot_status'
-- («Управление» → «Ошибки», admin_schema_warn); правка на месте — след снимается. Повторяемо: исправленное не трогает.
do $$
declare d text; d2 text; err text; v_end constant text := $q$'info', 'new');$q$;
begin
  select pg_get_functiondef(p.oid) into d from pg_proc p join pg_namespace n on n.oid = p.pronamespace
   where n.nspname = 'public' and p.proname = 'admin_set_robot_status' limit 1;
  if d is null then err := 'функция admin_set_robot_status не найдена';
  elsif position('ready_wait_pay' in d) = 0 then
    if (length(d) - length(replace(d, v_end, ''))) / length(v_end) <> 1 then
      err := $q$опора «'info', 'new');» встречается не один раз$q$;
    else
      d2 := regexp_replace(d, $q$values\s*\((\s*p_company,\s*p_robot,\s*'Робот «')$q$, 'select \1');
      if d2 = d then err := $q$не найдена опора «values (p_company, p_robot, 'Робот «…» готов к работе'»$q$;
      else
        d2 := replace(d2, v_end, $q$'info', 'new'$q$ || chr(10)
          || $q$     where not exists (select 1 from public.pay_log l where l.action = 'wait_pay' and l.company_id = p_company$q$
          || $q$ and l.robot_id = p_robot and l.at = now());  -- ready_wait_pay: робот ждёт оплаты — сообщение «ждёт оплаты» уже ушло$q$);
        begin execute d2;
        exception when others then err := 'create or replace не прошёл: ' || sqlerrm; end;
      end if;
    end if;
  end if;
  select pg_get_functiondef(p.oid) into d from pg_proc p join pg_namespace n on n.oid = p.pronamespace
   where n.nspname = 'public' and p.proname = 'admin_set_robot_status' limit 1;
  if d is null or position('ready_wait_pay' in d) = 0 then
    insert into private.settings (k, v) values ('schema_warn:admin_set_robot_status',
      to_char(now() at time zone 'Asia/Almaty', 'DD.MM.YYYY HH24:MI') || ' · 20261209_bez_daty_oplaty.sql: ' || coalesce(err, 'правки нет в теле функции')
        || ' — при «ждёт оплаты» фирме уходит и «Робот готов к работе»')
    on conflict (k) do update set v = excluded.v;
    raise notice 'admin_set_robot_status: правки нет — %', coalesce(err, 'правки нет');
  else
    delete from private.settings where k = 'schema_warn:admin_set_robot_status';
  end if;
end $$;

-- 5) «Сделать платным» в «Пробных» (кнопка администратора; pay_confirm сюда не ходит — он зовёт private.trial_make_paid с роботами
--    счёта и ставит дату по строкам счёта): «Оплачено до» = конец пробного периода фирмы, дальше — по оплате (напоминание, пауза pay_tick).
--    Тело — как в 20261204_oplata_2e.sql + дата. Подарочные контролёры (gift) — по своим правилам.
--    У владельца действует подарок (paid_until_suggest, как «Готов к работе») — дата подарка, если она позже конца пробного.
--    Пробный уже кончился (дата прошла) — настроенные роботы не включаются: «ждёт оплаты», фирме одно сообщение.
--    Ненастроенным (setup) прошедшую дату не ставим: pay_tick не пришлёт по ним «Подписка закончилась» и задачу администратору,
--    а заявка остаётся в «Настройке» (там только enabled); дату или «ждёт оплаты» даст «Готов к работе».
create or replace function public.admin_trial_make_paid(p_company uuid)
 returns void language plpgsql security definer set search_path = '' as $function$
declare v_end date; v_ids uuid[]; r record; v_today date := (now() at time zone 'Asia/Almaty')::date; v_names text[] := '{}'; v_firm text; s record;
begin
  if not private.is_admin() then raise exception 'Только для администратора ESEP'; end if;
  -- конец пробного фирмы — до того, как trial_make_paid снимет отметку и trial_until
  select max((cr.trial_until at time zone 'Asia/Almaty')::date), array_agg(cr.robot_id) into v_end, v_ids
    from public.company_robots cr where cr.company_id = p_company and cr.is_trial and not cr.gift;
  if v_end is null then
    select max((t.ends_at at time zone 'Asia/Almaty')::date) into v_end from public.robot_trials t where t.company_id = p_company and t.paid_at is null;
  end if;
  perform private.trial_make_paid(p_company, null);
  if v_end is null or v_ids is null then return; end if;   -- пробный не начинался: дату поставит «Готов к работе» (иначе — «ждёт оплаты»)
  select * into s from private.paid_until_suggest(p_company, null);   -- пробных уже нет: подарок владельца или ничего
  if s.basis = 'gift' and s.d > v_end then v_end := s.d; end if;
  for r in select cr.robot_id, cr.paid_until from public.company_robots cr
            where cr.company_id = p_company and cr.robot_id = any(v_ids) and not cr.gift and not cr.is_trial
              and (cr.paid_until is null or cr.paid_until < v_end)
              and (cr.status = 'active' or v_end >= v_today) loop
    update public.company_robots set paid_until = v_end, paid_warned7_at = null, paid_warned1_at = null
     where company_id = p_company and robot_id = r.robot_id;
    perform private.pay_log('paid_until_edit', p_company, r.robot_id, jsonb_build_object('paid_until', r.paid_until),
                            jsonb_build_object('paid_until', v_end, 'trial_paid', true)
                              || case when v_end = s.d and s.basis = 'gift' then jsonb_build_object('user_gift', true) else '{}'::jsonb end);
  end loop;
  if v_end >= v_today then return; end if;
  -- пробный уже кончился: с прошедшей датой не включаем — ждёт оплаты (включит оплата счёта или дата администратора)
  for r in select cr.robot_id, rb.name from public.company_robots cr join public.robots rb on rb.id = cr.robot_id
            where cr.company_id = p_company and cr.robot_id = any(v_ids) and not cr.gift and not cr.is_trial
              and cr.status = 'active' and cr.paid_until < v_today order by rb.sort_order loop
    update public.company_robots set enabled = false, paid_off_at = coalesce(paid_off_at, now())
     where company_id = p_company and robot_id = r.robot_id;
    perform private.pay_log('wait_pay', p_company, r.robot_id, null, jsonb_build_object('paid_until', v_end, 'robot', r.name, 'trial_paid', true));
    v_names := v_names || r.name;
  end loop;
  if array_length(v_names, 1) > 0 then
    select name into v_firm from public.companies where id = p_company;
    insert into public.events(company_id, title, body, severity, status, details)
    values (p_company, 'Роботы ждут оплаты',
            'Пробный период по фирме «' || coalesce(v_firm, '') || '» закончился ' || to_char(v_end, 'DD.MM.YYYY') || '. Роботы ждут оплаты: '
              || array_to_string(v_names, ', ') || '. Оплатите их в разделе «Оплата» — роботы включатся сразу после оплаты.',
            'warning', 'new', jsonb_build_object('kind', 'pay_sub', 'step', 'wait_pay'));
  end if;
end $function$;
revoke all on function public.admin_trial_make_paid(uuid) from public, anon;
grant execute on function public.admin_trial_make_paid(uuid) to authenticated, service_role;
