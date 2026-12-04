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
declare r record; n integer := 0; v_today date := (now() at time zone 'Asia/Almaty')::date; v_back boolean; names text[] := '{}'; v_firm text; v_days integer;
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
  select coalesce(max(remind_days), 7) into v_days from public.pay_settings where id = 1;
  if n > 0 and p_date is not null and p_date >= v_today and array_length(names, 1) > 0 then
    insert into public.events(company_id, title, body, severity, status, details)
    values (p_company, 'Роботы оплачены до ' || to_char(p_date, 'DD.MM.YYYY'),
            'Подписка на роботов по фирме «' || v_firm || '» оплачена до ' || to_char(p_date, 'DD.MM.YYYY') || ': ' || array_to_string(names, ', ') || '. '
              || 'За ' || v_days || ' дн. до конца придёт напоминание. Дата — во вкладке «Роботы и отчёты».',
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

-- ===== 3. Ежедневная проверка подписок (09:10 Алматы, после trials-daily и promo-daily) =====
-- E — «Оплачено до», D — последний рабочий день ≤ E (если E выпадает на выходные/праздники — раньше).
-- • за 7 дней (день E − 7, если он не рабочий — предыдущий рабочий): сообщение фирме «оплатите до D»;
-- • рабочий день перед D: второе сообщение «последний рабочий день для оплаты — D»;
-- • E + 1 (любой день, в т. ч. выходной), только при auto_off: роботы с этой датой на паузе, сообщение фирме, задача администраторам.
-- Одно сообщение на фирму и дату, а не на каждого робота. Повторный запуск не дублирует (отметки paid_warned7_at, paid_warned1_at, paid_off_at).
-- p_today — для проверки на тесте: select private.pay_tick('2026-12-10');
create or replace function private.pay_tick(p_today date default null)
 returns integer language plpgsql security definer set search_path = '' as $function$
declare s record; g record; a record; kid uuid; n integer := 0; v_today date; d_pay date; r1 date; r7 date; wk text; e_txt text; d_txt text; lead text;
begin
  v_today := coalesce(p_today, (now() at time zone 'Asia/Almaty')::date);
  select * into s from public.pay_settings where id = 1;
  -- напоминания
  for g in select cr.company_id, cr.paid_until as e, co.name as firm, string_agg(rb.name, ', ' order by rb.sort_order) as robots,
                  bool_or(cr.paid_warned7_at is null) as need7, bool_or(cr.paid_warned1_at is null) as need1,
                  bool_or(cr.paid_warned7_at is not null) as had7, bool_or(cr.paid_warned1_at is not null) as had1
             from public.company_robots cr
             join public.companies co on co.id = cr.company_id and co.archived_at is null
             join public.robots rb on rb.id = cr.robot_id
            where cr.paid_until is not null and cr.enabled and not cr.gift
              and cr.paid_until >= v_today and cr.paid_until <= v_today + coalesce(s.remind_days, 7) + 14
            group by cr.company_id, cr.paid_until, co.name loop
    d_pay := private.pay_workday_le(g.e);
    r1 := private.pay_workday_before(d_pay);
    r7 := private.pay_workday_le(g.e - coalesce(s.remind_days, 7));
    e_txt := to_char(g.e, 'DD.MM.YYYY'); d_txt := to_char(d_pay, 'DD.MM.YYYY');
    wk := case when d_pay + 1 = g.e then ' ' || to_char(g.e, 'DD.MM') || ' — выходной день, банк платежи не проводит.'
               when d_pay < g.e then ' С ' || to_char(d_pay + 1, 'DD.MM') || ' по ' || to_char(g.e, 'DD.MM') || ' — выходные и праздники, банк платежи не проводит.' else '' end;
    lead := case when coalesce(s.auto_off, false) then ' Если оплата не придёт, с ' || to_char(g.e + 1, 'DD.MM.YYYY') || ' роботы встанут на паузу; отчёты сохранятся.' else '' end;
    -- к фирме с той же датой, которой напоминание уже ушло, добавили робота: отмечаем молча, второе сообщение не шлём
    if g.need1 and v_today >= r1 and g.had1 then
      update public.company_robots set paid_warned1_at = now(), paid_warned7_at = coalesce(paid_warned7_at, now())
       where company_id = g.company_id and paid_until = g.e and enabled and not gift and paid_warned1_at is null;
    elsif g.need7 and v_today >= r7 and v_today < r1 and g.had7 then
      update public.company_robots set paid_warned7_at = now()
       where company_id = g.company_id and paid_until = g.e and enabled and not gift and paid_warned7_at is null;
    elsif g.need1 and v_today >= r1 then
      insert into public.events(company_id, title, body, severity, status, details)
      values (g.company_id,
              case when v_today > d_pay then 'Подписка на роботов заканчивается ' || e_txt
                   else 'Последний рабочий день для оплаты роботов — ' || case when v_today = d_pay then 'сегодня, ' when v_today + 1 = d_pay then 'завтра, ' else '' end || d_txt end,
              'Подписка на роботов по фирме «' || g.firm || '» оплачена до ' || e_txt || ': ' || g.robots || '. '
                || case when v_today > d_pay then 'Последний рабочий день для оплаты был ' || d_txt || ' — оплатите как можно скорее.' else 'Оплатите до ' || d_txt || ' включительно.' end
                || wk || lead || ' Дата подписки — во вкладке «Роботы и отчёты».',
              'warning', 'new', jsonb_build_object('kind', 'pay_sub', 'step', 'remind1', 'paid_until', g.e, 'pay_by', d_pay));
      update public.company_robots set paid_warned1_at = now(), paid_warned7_at = coalesce(paid_warned7_at, now())
       where company_id = g.company_id and paid_until = g.e and enabled and not gift and paid_warned1_at is null;
      perform private.pay_log('remind1', g.company_id, null, null, jsonb_build_object('paid_until', g.e, 'pay_by', d_pay, 'day', v_today));
      n := n + 1;
    elsif g.need7 and v_today >= r7 and v_today < r1 then
      insert into public.events(company_id, title, body, severity, status, details)
      values (g.company_id, 'Подписка на роботов до ' || e_txt || ' — оплатите до ' || d_txt,
              'Подписка на роботов по фирме «' || g.firm || '» оплачена до ' || e_txt || ': ' || g.robots || '. '
                || 'Чтобы роботы работали дальше, оплатите продление до ' || d_txt || ' (последний рабочий день).' || wk || lead
                || ' Дата подписки — во вкладке «Роботы и отчёты».',
              'warning', 'new', jsonb_build_object('kind', 'pay_sub', 'step', 'remind7', 'paid_until', g.e, 'pay_by', d_pay));
      update public.company_robots set paid_warned7_at = now()
       where company_id = g.company_id and paid_until = g.e and enabled and not gift and paid_warned7_at is null;
      perform private.pay_log('remind7', g.company_id, null, null, jsonb_build_object('paid_until', g.e, 'pay_by', d_pay, 'day', v_today));
      n := n + 1;
    end if;
  end loop;
  -- выключение на следующий день после конца подписки — только при auto_off; пустая дата не выключается
  if coalesce(s.auto_off, false) then
    for g in select cr.company_id, cr.paid_until as e, co.name as firm, co.bin, string_agg(rb.name, ', ' order by rb.sort_order) as robots,
                    bool_and(cr.paid_off_at is not null) as again
               from public.company_robots cr
               join public.companies co on co.id = cr.company_id and co.archived_at is null
               join public.robots rb on rb.id = cr.robot_id
              where cr.paid_until is not null and cr.paid_until < v_today and cr.enabled and not cr.gift
              group by cr.company_id, cr.paid_until, co.name, co.bin loop
      e_txt := to_char(g.e, 'DD.MM.YYYY');
      -- пауза: настройки и отчёты сохраняются; подарочные контролёры выключит gift_sync.
      -- Отбор — по enabled и дате; paid_off_at — только для текста и от дублей: робот, который уже стоял на паузе и был включён в обход, гасится молча
      update public.company_robots set enabled = false, paid_off_at = coalesce(paid_off_at, now())
       where company_id = g.company_id and paid_until = g.e and enabled and not gift;
      if g.again then continue; end if;
      insert into public.events(company_id, title, body, severity, status, details)
      values (g.company_id, 'Подписка на роботов закончилась ' || e_txt,
              'Подписка на роботов по фирме «' || g.firm || '» закончилась ' || e_txt || '. Роботы на паузе: ' || g.robots || '. '
                || 'Их отчёты сохранены в «Сообщениях». Роботы включатся сразу после оплаты.',
              'warning', 'new', jsonb_build_object('kind', 'pay_sub', 'step', 'off', 'paid_until', g.e));
      perform private.pay_log('robot_off', g.company_id, null, null, jsonb_build_object('paid_until', g.e, 'day', v_today, 'robots', g.robots));
      for a in select user_id from public.platform_admins loop
        kid := null;
        insert into public.user_tasks(title, body, created_by, assignee_id, due_date, need_review, auto_key)
        values ('Подписка закончилась: ' || g.firm,
                'Подписка на роботов закончилась ' || e_txt || ', роботы на паузе: ' || g.robots || '. Фирма «' || g.firm || '», БИН ' || coalesce(g.bin, '—') || '. '
                  || 'Связаться с клиентом. После оплаты поставьте новую дату — [«Управление → Оплаты»](#admin/pay) → «Подписки»; роботы включатся сами.',
                a.user_id, a.user_id, v_today, false, 'pay:off:' || g.company_id || ':' || g.e || ':' || a.user_id)
        on conflict (auto_key) where auto_key is not null do nothing returning id into kid;
        if kid is not null then insert into public.user_task_firms(task_id, company_id) values (kid, g.company_id); end if;
      end loop;
      n := n + 1;
    end loop;
  end if;
  return n;
end $function$;
revoke all on function private.pay_tick(date) from public, anon, authenticated;

-- задание пересоздаётся при каждом применении — так меняются время и команда
do $$ begin
  if exists (select 1 from cron.job where jobname = 'pay-daily') then perform cron.unschedule('pay-daily'); end if;
  perform cron.schedule('pay-daily', '10 4 * * *', 'select private.pay_tick()');   -- 04:10 UTC = 09:10 Алматы, после trials-daily и promo-daily
end $$;

-- ===== 4. Пауза из-за конца подписки не обходится (замечание контролёра 04.12.2026) =====
-- Клиент включает и выключает роботов через set_firm_robots (enabled), а у authenticated есть DELETE на company_robots.
-- а) Включить робота с прошедшей «Оплачено до» при auto_off может только администратор ESEP (или служебный вызов без пользователя) —
--    остальным ошибка «Подписка закончилась … — оплатите». Подарочные контролёры не проверяются: gift_sync включает их,
--    только пока у фирмы работает робот 1С (а его включение проверяется здесь же).
-- б) Удаление строки не стирает дату: перед удалением «Оплачено до» запоминается в private.pay_keep, при новом подключении
--    того же робота к фирме возвращается в строку (и проверка «а» срабатывает). Своей связи с companies нет — чтобы каскадное
--    удаление фирмы не ломалось; строки удалённых фирм лишь лежат в таблице.
create table if not exists private.pay_keep (
  company_id uuid not null,
  robot_id uuid not null,
  paid_until date not null,
  paid_off_at timestamptz,
  kept_at timestamptz not null default now(),
  primary key (company_id, robot_id)
);
revoke all on private.pay_keep from public, anon, authenticated;

create or replace function private.pay_keep_del() returns trigger language plpgsql security definer set search_path = '' as $function$
begin
  if old.paid_until is not null and not old.gift then
    insert into private.pay_keep(company_id, robot_id, paid_until, paid_off_at) values (old.company_id, old.robot_id, old.paid_until, old.paid_off_at)
    on conflict (company_id, robot_id) do update set paid_until = excluded.paid_until, paid_off_at = excluded.paid_off_at, kept_at = now();
  end if;
  return old;
end $function$;
revoke all on function private.pay_keep_del() from public, anon, authenticated;
drop trigger if exists pay_keep_del on public.company_robots;
create trigger pay_keep_del before delete on public.company_robots for each row execute function private.pay_keep_del();

create or replace function private.pay_guard() returns trigger language plpgsql security definer set search_path = '' as $function$
declare k record; v_today date := (now() at time zone 'Asia/Almaty')::date; v_name text;
begin
  if tg_op = 'INSERT' and new.paid_until is null then
    delete from private.pay_keep where company_id = new.company_id and robot_id = new.robot_id returning * into k;
    if k.paid_until is not null then new.paid_until := k.paid_until; new.paid_off_at := k.paid_off_at; end if;
  end if;
  if new.enabled and not new.gift and new.paid_until is not null and new.paid_until < v_today
     and (tg_op = 'INSERT' or not old.enabled)
     and auth.uid() is not null and not private.is_admin()
     and coalesce((select auto_off from public.pay_settings where id = 1), false) then
    select name into v_name from public.robots where id = new.robot_id;
    raise exception 'Робот «%»: подписка закончилась % — оплатите, чтобы включить робота', coalesce(v_name, ''), to_char(new.paid_until, 'DD.MM.YYYY')
      using errcode = 'P0001';
  end if;
  return new;
end $function$;
revoke all on function private.pay_guard() from public, anon, authenticated;
drop trigger if exists pay_guard on public.company_robots;
create trigger pay_guard before insert or update of enabled, paid_until on public.company_robots for each row execute function private.pay_guard();

-- Проверка после применения (esep-test):
--   select private.is_workday('2026-12-16'), private.is_workday('2026-12-12'), private.pay_workday_le('2026-12-13'), private.pay_workday_le('2026-12-16');
--     ожидается: false, false, 2026-12-11, 2026-12-15 (16.12 — праздник из private.days_off)
--   select * from cron.job where jobname = 'pay-daily';
