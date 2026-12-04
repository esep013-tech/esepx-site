-- 04.12.2026 — оплата роботов, этап 1 «основа» (карточка docs/tasks/2026-12-04-oplata.md, ответы Жанны 04.12.2026).
-- Фирма-продавец, «Оплачено до» у подключённых роботов, напоминания за 7 дней и за 1 рабочий день, выключение на следующий день
-- после конца подписки (выключатель auto_off, по умолчанию выключен; пустая дата — не выключать).
-- Цены, счета, «Оплатить», Kaspi, оферта — следующие этапы.
-- Идемпотентно: можно применять повторно. Одинаково в esep-test и esep-cabinet.
-- Зависит только от private.is_workday(date) и private.days_off (20261121_work_calendar_digest); prev_workday/next_workday не нужны.

-- ===== 1. Настройки оплаты (одна строка) и журнал =====
-- Реквизиты продавца не хранятся: берутся из «Реквизитов» выбранной фирмы (companies.requisites) на момент выставления счёта (этап 2).
create table if not exists public.pay_settings (
  id integer primary key default 1 check (id = 1),
  seller_company_id uuid references public.companies(id) on delete set null,   -- фирма-продавец (по умолчанию ИП «Бухгалтерская служба ЕСЕП»)
  auto_off boolean not null default false,                                      -- выключать роботов на следующий день после конца подписки
  remind_days integer not null default 7 check (remind_days between 1 and 30),  -- первое напоминание — за столько дней
  updated_at timestamptz not null default now(),
  updated_by uuid references auth.users(id) on delete set null
);
alter table public.pay_settings enable row level security;
revoke all on public.pay_settings from anon, authenticated;
grant all on public.pay_settings to service_role;
insert into public.pay_settings(id, seller_company_id)
  select 1, (select id from public.companies where bin = '850726400357' and archived_at is null order by created_at limit 1)
  on conflict (id) do nothing;

create table if not exists public.pay_log (
  id bigint generated always as identity primary key,
  at timestamptz not null default now(),
  user_id uuid references auth.users(id) on delete set null,   -- пусто — ежедневная проверка
  action text not null,                                        -- settings_edit, paid_until_edit, remind7, remind1, robot_off
  company_id uuid references public.companies(id) on delete set null,
  robot_id uuid references public.robots(id) on delete set null,
  before jsonb,
  after jsonb
);
create index if not exists pay_log_at_idx on public.pay_log(at desc);
create index if not exists pay_log_company_idx on public.pay_log(company_id);
alter table public.pay_log enable row level security;
revoke all on public.pay_log from anon, authenticated;
grant all on public.pay_log to service_role;

create or replace function private.pay_log(p_action text, p_company uuid default null, p_robot uuid default null, p_before jsonb default null, p_after jsonb default null)
 returns void language sql security definer set search_path = '' as $function$
  insert into public.pay_log(user_id, action, company_id, robot_id, before, after) values (auth.uid(), p_action, p_company, p_robot, p_before, p_after);
$function$;
revoke all on function private.pay_log(text, uuid, uuid, jsonb, jsonb) from public, anon, authenticated;

-- Управление → «Оплаты» → «Настройки»
create or replace function public.admin_pay_settings()
 returns jsonb language plpgsql stable security definer set search_path = '' as $function$
begin
  if not private.is_admin() then raise exception 'Только для администратора ESEP'; end if;
  return (select jsonb_build_object('seller_company_id', s.seller_company_id, 'auto_off', s.auto_off, 'remind_days', s.remind_days,
                                    'updated_at', s.updated_at, 'who', p.full_name)
            from public.pay_settings s left join public.profiles p on p.id = s.updated_by where s.id = 1);
end $function$;
revoke all on function public.admin_pay_settings() from public, anon;
grant execute on function public.admin_pay_settings() to authenticated, service_role;

create or replace function public.admin_pay_settings_save(p jsonb)
 returns jsonb language plpgsql security definer set search_path = '' as $function$
declare s public.pay_settings; v_seller uuid; v_off boolean; v_days integer; b jsonb := '{}'::jsonb; a jsonb := '{}'::jsonb;
begin
  if not private.is_admin() then raise exception 'Только для администратора ESEP'; end if;
  insert into public.pay_settings(id) values (1) on conflict (id) do nothing;
  select * into s from public.pay_settings where id = 1 for update;
  v_seller := case when p ? 'seller_company_id' then nullif(p ->> 'seller_company_id', '')::uuid else s.seller_company_id end;
  v_off := case when p ? 'auto_off' then coalesce((p ->> 'auto_off')::boolean, false) else s.auto_off end;
  v_days := case when p ? 'remind_days' then (p ->> 'remind_days')::integer else s.remind_days end;
  if v_seller is not null and not exists (select 1 from public.companies where id = v_seller and archived_at is null) then
    raise exception 'Фирма-продавец не найдена или в архиве';
  end if;
  if v_days is null or v_days < 1 or v_days > 30 then raise exception 'Напоминание — за 1–30 дней'; end if;
  if v_seller is distinct from s.seller_company_id then b := b || jsonb_build_object('seller_company_id', s.seller_company_id); a := a || jsonb_build_object('seller_company_id', v_seller); end if;
  if v_off is distinct from s.auto_off then b := b || jsonb_build_object('auto_off', s.auto_off); a := a || jsonb_build_object('auto_off', v_off); end if;
  if v_days is distinct from s.remind_days then b := b || jsonb_build_object('remind_days', s.remind_days); a := a || jsonb_build_object('remind_days', v_days); end if;
  if a = '{}'::jsonb then return public.admin_pay_settings(); end if;
  update public.pay_settings set seller_company_id = v_seller, auto_off = v_off, remind_days = v_days, updated_at = now(), updated_by = auth.uid() where id = 1;
  perform private.pay_log('settings_edit', null, null, b, a);
  return public.admin_pay_settings();
end $function$;
revoke all on function public.admin_pay_settings_save(jsonb) from public, anon;
grant execute on function public.admin_pay_settings_save(jsonb) to authenticated, service_role;

create or replace function public.admin_pay_log(p_limit integer default 300)
 returns jsonb language plpgsql stable security definer set search_path = '' as $function$
begin
  if not private.is_admin() then raise exception 'Только для администратора ESEP'; end if;
  return coalesce((select jsonb_agg(x order by x.at desc) from (
      select l.at, l.action, l.before, l.after, l.company_id, co.name as firm, rb.name as robot, p.full_name as who,
             sc.name as seller_before, sa.name as seller_after
        from public.pay_log l
        left join public.companies co on co.id = l.company_id
        left join public.robots rb on rb.id = l.robot_id
        left join public.profiles p on p.id = l.user_id
        left join public.companies sc on sc.id = nullif(l.before ->> 'seller_company_id', '')::uuid
        left join public.companies sa on sa.id = nullif(l.after ->> 'seller_company_id', '')::uuid
       order by l.at desc limit greatest(1, least(coalesce(p_limit, 300), 1000))) x), '[]'::jsonb);
end $function$;
revoke all on function public.admin_pay_log(integer) from public, anon;
grant execute on function public.admin_pay_log(integer) to authenticated, service_role;

-- ===== 2. «Оплачено до» у подключённых роботов =====
-- paid_until — последний оплаченный день; пусто — подписки нет (текущие платные клиенты): робот не выключается.
-- Правило private.robot_on не меняется: после конца подписки робот выключается через enabled = false.
-- Подарочные контролёры (gift) своей даты не имеют — включаются и выключаются вместе с роботами 1С (gift_sync).
alter table public.company_robots add column if not exists paid_until date;
alter table public.company_robots add column if not exists paid_warned7_at timestamptz;   -- отправлено «за 7 дней»
alter table public.company_robots add column if not exists paid_warned1_at timestamptz;   -- отправлено «за 1 рабочий день»
alter table public.company_robots add column if not exists paid_off_at timestamptz;       -- выключен, потому что подписка закончилась
create index if not exists company_robots_paid_until_idx on public.company_robots(paid_until) where paid_until is not null;

-- Рабочие дни — только через private.is_workday (выходные, праздники РК из private.days_off, рабочие субботы)
-- последний рабочий день не позже даты
create or replace function private.pay_workday_le(p_d date)
 returns date language plpgsql stable security definer set search_path = '' as $function$
declare d date := p_d; i integer := 0;
begin
  if d is null then return null; end if;
  while not private.is_workday(d) and i < 31 loop d := d - 1; i := i + 1; end loop;
  return d;
end $function$;
revoke all on function private.pay_workday_le(date) from public, anon, authenticated;
-- рабочий день строго раньше даты
create or replace function private.pay_workday_before(p_d date)
 returns date language sql stable security definer set search_path = '' as $function$
  select private.pay_workday_le(p_d - 1);
$function$;
revoke all on function private.pay_workday_before(date) from public, anon, authenticated;

-- Управление → «Оплаты» → «Подписки»: дата вручную. p_robot = null — всем подключённым роботам фирмы (кроме подарочных).
-- Новая дата не раньше сегодня возвращает роботов, выключенных из-за конца подписки; напоминания по новой дате придут заново.
create or replace function public.admin_set_paid_until(p_company uuid, p_robot uuid, p_date date)
 returns integer language plpgsql security definer set search_path = '' as $function$
declare r record; n integer := 0; v_today date := (now() at time zone 'Asia/Almaty')::date; v_back boolean; names text[] := '{}'; v_firm text;
begin
  if not private.is_admin() then raise exception 'Только для администратора ESEP'; end if;
  if p_date is not null and (p_date < date '2020-01-01' or p_date > v_today + 1100) then raise exception 'Проверьте дату «Оплачено до»'; end if;
  select name into v_firm from public.companies where id = p_company;
  if v_firm is null then raise exception 'Фирма не найдена'; end if;
  if p_robot is not null and not exists (select 1 from public.company_robots where company_id = p_company and robot_id = p_robot) then
    raise exception 'Робот к фирме не подключён';
  end if;
  if p_robot is not null and exists (select 1 from public.company_robots where company_id = p_company and robot_id = p_robot and gift) then
    raise exception 'Подарочный контролёр работает вместе с роботами 1С — дату ставьте им';
  end if;
  for r in select cr.robot_id, cr.paid_until, cr.paid_off_at, cr.enabled, rb.name
             from public.company_robots cr join public.robots rb on rb.id = cr.robot_id
            where cr.company_id = p_company and (p_robot is null or cr.robot_id = p_robot) and not cr.gift
            order by rb.sort_order loop
    if r.paid_until is not distinct from p_date then continue; end if;
    v_back := r.paid_off_at is not null and (p_date is null or p_date >= v_today);
    update public.company_robots
       set paid_until = p_date, paid_warned7_at = null, paid_warned1_at = null,
           enabled = case when v_back then true else enabled end,
           paid_off_at = case when v_back then null else paid_off_at end
     where company_id = p_company and robot_id = r.robot_id;
    perform private.pay_log('paid_until_edit', p_company, r.robot_id, jsonb_build_object('paid_until', r.paid_until),
                            jsonb_build_object('paid_until', p_date) || case when v_back then jsonb_build_object('resumed', true) else '{}'::jsonb end);
    if r.enabled or v_back then names := names || r.name; end if;
    n := n + 1;
  end loop;
  -- фирме: подписка продлена (только если дата в будущем и есть работающие роботы)
  if n > 0 and p_date is not null and p_date >= v_today and array_length(names, 1) > 0 then
    insert into public.events(company_id, title, body, severity, status, details)
    values (p_company, 'Роботы оплачены до ' || to_char(p_date, 'DD.MM.YYYY'),
            'Подписка на роботов по фирме «' || v_firm || '» оплачена до ' || to_char(p_date, 'DD.MM.YYYY') || ': ' || array_to_string(names, ', ') || '. '
              || 'За неделю до конца придёт напоминание. Дата — во вкладке «Роботы и отчёты».',
            'info', 'new', jsonb_build_object('kind', 'pay_sub', 'step', 'paid', 'paid_until', p_date));
  end if;
  return n;
end $function$;
revoke all on function public.admin_set_paid_until(uuid, uuid, date) from public, anon;
grant execute on function public.admin_set_paid_until(uuid, uuid, date) to authenticated, service_role;

create or replace function public.admin_pay_subs()
 returns jsonb language plpgsql stable security definer set search_path = '' as $function$
begin
  if not private.is_admin() then raise exception 'Только для администратора ESEP'; end if;
  return coalesce((select jsonb_agg(jsonb_build_object(
      'company_id', cr.company_id, 'firm', co.name, 'bin', co.bin, 'robot_id', cr.robot_id, 'robot', rb.name,
      'status', cr.status, 'enabled', cr.enabled, 'is_trial', cr.is_trial, 'trial_until', cr.trial_until, 'gift', cr.gift,
      'paid_until', cr.paid_until, 'pay_by', private.pay_workday_le(cr.paid_until), 'paid_off_at', cr.paid_off_at)
      order by co.name, rb.sort_order)
    from public.company_robots cr
    join public.companies co on co.id = cr.company_id and co.archived_at is null
    join public.robots rb on rb.id = cr.robot_id), '[]'::jsonb);
end $function$;
revoke all on function public.admin_pay_subs() from public, anon;
grant execute on function public.admin_pay_subs() to authenticated, service_role;

-- Клиенту («Главная» → «Требует решения», «Роботы и отчёты»): подписки его фирм, которые кончаются в ближайшие дни или кончились за последнюю неделю.
-- pay_by — последний рабочий день для оплаты (если конец подписки выпадает на выходные и праздники РК — раньше).
create or replace function public.my_pay_soon()
 returns jsonb language plpgsql stable security definer set search_path = '' as $function$
declare v_today date := (now() at time zone 'Asia/Almaty')::date; v_days integer;
begin
  select remind_days into v_days from public.pay_settings where id = 1;
  v_days := coalesce(v_days, 7);
  return coalesce((select jsonb_agg(jsonb_build_object('company_id', x.company_id, 'firm', x.firm, 'paid_until', x.e,
                                                       'pay_by', private.pay_workday_le(x.e), 'robots', x.robots, 'off', x.off)
                                    order by x.e, x.firm)
    from (select cr.company_id, co.name as firm, cr.paid_until as e,
                 string_agg(rb.name, ', ' order by rb.sort_order) as robots, bool_or(cr.paid_off_at is not null) as off
            from public.company_robots cr
            join public.companies co on co.id = cr.company_id and co.archived_at is null
            join public.robots rb on rb.id = cr.robot_id
           where cr.paid_until is not null and not cr.gift and (cr.enabled or cr.paid_off_at is not null)
             and cr.paid_until between v_today - 7 and v_today + v_days
             and exists (select 1 from public.memberships m where m.company_id = cr.company_id and m.user_id = auth.uid())
           group by cr.company_id, co.name, cr.paid_until) x), '[]'::jsonb);
end $function$;
revoke all on function public.my_pay_soon() from public, anon;
grant execute on function public.my_pay_soon() to authenticated, service_role;
