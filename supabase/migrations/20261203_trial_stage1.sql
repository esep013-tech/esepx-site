-- 03.12.2026 — пробный период роботов на фирму целиком (этап 1, карточка docs/tasks/2026-12-03-besplatno-i-probnyy-period.md).
-- Решения Жанны: 14 дней с первого «Готов к работе» по фирме (одна дата на всех роботов); один пробный на БИН и на пользователя;
-- «Продажи Kaspi Магазина в 1С» в пробный не входит (robots.trial_ok = false); после конца — роботы на паузе, отчёты остаются.
-- Идемпотентно: можно применять повторно. Одинаково в esep-test и esep-cabinet.

-- 1. Каталог роботов: допуск к пробному и «что найдёт робот» (для пустой вкладки «Роботы и отчёты»)
alter table public.robots add column if not exists trial_ok boolean not null default true;
alter table public.robots add column if not exists finds text;
update public.robots set trial_ok = false where code = 'kaspi_1c' and trial_ok;
update public.robots r set finds = v.f
  from (values
    ('kn_monitoring', 'Новые уведомления и сообщения КГД в кабинете налогоплательщика, документы, не исполненные за 2 месяца, долги на лицевом счёте по КБК и налоговые отчёты к сдаче.'),
    ('statistics', 'Какие отчёты в статистику фирма должна сдать и в какие сроки — по кабинету респондента.'),
    ('counterparty_debts', 'Кто должен фирме и кому должна фирма по данным 1С, долги старше года и долги к списанию.'),
    ('unpaid_invoices', 'Выданные счета на оплату в 1С, которые не оплачены или не отгружены.'),
    ('powers_of_attorney', 'Доверенности в 1С, по которым не проведено поступление, и просроченные доверенности.'),
    ('missing_docs', 'Документы в 1С, по которым нет оригиналов: поступления, реализации, банки, документы с ЭАВР.'),
    ('esf_diagnostics', 'Расхождения поступлений и реализаций в 1С с ЭСФ, СНТ и ЭАВР; ЭСФ, которые пора выписать, и просроченные.'),
    ('tax_debts', 'Долги фирмы по налогам и взносам.'),
    ('kaspi_1c', 'Продажи и возвраты Kaspi Магазина — сразу документами в 1С.')
  ) v(code, f)
 where r.code = v.code and r.finds is null;

-- 2. Учёт пробных: по БИН и по пользователю; строка не удаляется вместе с фирмой
create table if not exists public.robot_trials (
  id uuid primary key default gen_random_uuid(),
  bin text not null check (bin ~ '^\d{12}$'),
  company_id uuid references public.companies(id) on delete set null,
  user_id uuid references auth.users(id) on delete set null,
  created_at timestamptz not null default now(),
  started_at timestamptz,          -- первый «Готов к работе» по фирме
  ends_at timestamptz,             -- started_at + 14 дней (+ продления)
  warned_at timestamptz,           -- отправлено «закончится через 3 дня»
  ended_at timestamptz,            -- пробный закончился (роботы на паузе) или стал платным
  paid_at timestamptz,             -- администратор: «Сделать платным»
  extended_by integer not null default 0,   -- на сколько дней продлён
  note text
);
create unique index if not exists robot_trials_bin_uq on public.robot_trials(bin);
create unique index if not exists robot_trials_user_uq on public.robot_trials(user_id);
create index if not exists robot_trials_company_idx on public.robot_trials(company_id);
alter table public.robot_trials enable row level security;
do $$ begin
  if not exists (select 1 from pg_policies where schemaname = 'public' and tablename = 'robot_trials' and policyname = 'robot_trials_read') then
    create policy robot_trials_read on public.robot_trials for select to authenticated
      using (user_id = auth.uid() or private.is_admin()
             or exists (select 1 from public.memberships m where m.company_id = robot_trials.company_id and m.user_id = auth.uid()));
  end if;
end $$;
revoke all on public.robot_trials from anon, authenticated;
grant select on public.robot_trials to authenticated;
grant all on public.robot_trials to service_role;

-- 3. Одна проверка «робот работает у фирмы» (то же правило — _shared/robot_on.ts и robotOn() в кабинете)
create or replace function private.robot_on(p_company uuid, p_robot uuid)
 returns boolean language sql stable security definer set search_path = '' as $function$
  select exists (select 1 from public.company_robots cr
                  where cr.company_id = p_company and cr.robot_id = p_robot and cr.enabled and cr.status = 'active'
                    and (not cr.is_trial or cr.trial_until is null or cr.trial_until > now()));
$function$;
grant execute on function private.robot_on(uuid, uuid) to authenticated, service_role;

-- 4. Состояние пробного для фирмы — что показать пользователю на вкладке «Роботы и отчёты»
-- state: here (пробный этой фирмы) | bin_used (по этому БИН уже был) | mine_other (у пользователя — на другой фирме)
--        | no_bin | paid (есть платные роботы) | available
create or replace function public.firm_trial_info(p_company uuid)
 returns jsonb language plpgsql stable security definer set search_path = '' as $function$
declare c record; t record; me uuid := auth.uid(); can boolean; nm text;
begin
  if me is null then raise exception 'Нужно войти в кабинет'; end if;
  if not (private.is_admin() or exists (select 1 from public.memberships m where m.company_id = p_company and m.user_id = me)) then
    raise exception 'Нет доступа к фирме';
  end if;
  select id, bin, name into c from public.companies where id = p_company;
  if c.id is null then raise exception 'Фирма не найдена'; end if;
  can := exists (select 1 from public.memberships m where m.company_id = p_company and m.user_id = me
                  and m.role in ('owner'::public.member_role, 'chief_accountant'::public.member_role, 'service'::public.member_role));
  select * into t from public.robot_trials where company_id = p_company order by created_at desc limit 1;
  if t.id is not null then
    return jsonb_build_object('state', 'here', 'can', can, 'started_at', t.started_at, 'ends_at', t.ends_at, 'ended_at', t.ended_at, 'paid_at', t.paid_at);
  end if;
  if c.bin ~ '^\d{12}$' then
    select * into t from public.robot_trials where bin = c.bin;
    if t.id is not null then return jsonb_build_object('state', 'bin_used', 'can', can, 'ends_at', t.ends_at); end if;
  end if;
  select * into t from public.robot_trials where user_id = me;
  if t.id is not null then
    select co.name into nm from public.companies co
     where co.id = t.company_id and exists (select 1 from public.memberships m where m.company_id = co.id and m.user_id = me);
    return jsonb_build_object('state', 'mine_other', 'can', can, 'firm', nm, 'company_id', case when nm is not null then t.company_id end, 'ends_at', t.ends_at);
  end if;
  if coalesce(c.bin, '') !~ '^\d{12}$' then return jsonb_build_object('state', 'no_bin', 'can', can); end if;
  if exists (select 1 from public.company_robots cr where cr.company_id = p_company and cr.enabled and cr.status = 'active' and not cr.is_trial) then
    return jsonb_build_object('state', 'paid', 'can', can);
  end if;
  return jsonb_build_object('state', 'available', 'can', can);
end $function$;
revoke all on function public.firm_trial_info(uuid) from public, anon;
grant execute on function public.firm_trial_info(uuid) to authenticated, service_role;

-- 5. Включить пробный на фирму: все роботы с trial_ok встают в «Ждёт настройки» с пометкой «пробный»
create or replace function public.start_firm_trial(p_company uuid)
 returns jsonb language plpgsql security definer set search_path = '' as $function$
declare me uuid := auth.uid(); c record; t record; tid uuid; codes text[] := '{}'; r record; a record; kid uuid; nm text;
begin
  if me is null then raise exception 'Нужно войти в кабинет'; end if;
  if not exists (select 1 from public.memberships m where m.company_id = p_company and m.user_id = me
                  and m.role in ('owner'::public.member_role, 'chief_accountant'::public.member_role, 'service'::public.member_role)) then
    raise exception 'Пробный период могут включить владелец, главный бухгалтер или сопровождение фирмы';
  end if;
  select id, name, bin, archived_at, onec_url into c from public.companies where id = p_company;
  if c.id is null then raise exception 'Фирма не найдена'; end if;
  if c.archived_at is not null then raise exception 'Фирма в архиве — сначала верните её из архива'; end if;
  if coalesce(c.bin, '') !~ '^\d{12}$' then raise exception 'Укажите БИН фирмы (12 цифр) в «Настройках фирмы» — пробный период привязан к БИН'; end if;
  perform pg_advisory_xact_lock(hashtext('robot_trial:' || c.bin));
  perform pg_advisory_xact_lock(hashtext('robot_trial:' || me::text));
  select * into t from public.robot_trials where bin = c.bin;
  if t.id is not null then
    raise exception '%', 'Пробный период уже был у этой фирмы' || coalesce(' (до ' || to_char(t.ends_at at time zone 'Asia/Almaty', 'DD.MM.YYYY') || ')', '');
  end if;
  select * into t from public.robot_trials where user_id = me;
  if t.id is not null then
    select co.name into nm from public.companies co where co.id = t.company_id;
    raise exception '%', 'Ваш пробный период уже использован' || coalesce(' — у фирмы «' || nm || '»', '') || coalesce(' (до ' || to_char(t.ends_at at time zone 'Asia/Almaty', 'DD.MM.YYYY') || ')', '');
  end if;
  if exists (select 1 from public.company_robots cr where cr.company_id = p_company and cr.enabled and cr.status = 'active' and not cr.is_trial) then
    raise exception 'У фирмы уже работают подключённые роботы — пробный период для фирм без роботов';
  end if;
  insert into public.robot_trials(bin, company_id, user_id) values (c.bin, p_company, me) returning id into tid;
  for r in select id, code from public.robots where is_active and trial_ok order by sort_order loop
    -- уже настроенные (status = 'active', в том числе на паузе) не трогаем: иначе пробный включил бы платного робота без срока
    if exists (select 1 from public.company_robots cr where cr.company_id = p_company and cr.robot_id = r.id and cr.status = 'active') then continue; end if;
    update public.company_robots set enabled = true, status = 'setup', is_trial = true, trial_until = null, requested_by = me
     where company_id = p_company and robot_id = r.id;
    if not found then
      insert into public.company_robots(company_id, robot_id, enabled, status, is_trial, requested_by)
      values (p_company, r.id, true, 'setup', true, me);
    end if;
    codes := codes || r.code;
  end loop;
  -- задача администраторам ESEP: настроить роботов пробного периода
  for a in select user_id from public.platform_admins loop
    kid := null;
    insert into public.user_tasks(title, body, created_by, assignee_id, due_date, need_review, auto_key)
    values ('Пробный период: настроить роботов — ' || c.name,
            'Клиент включил пробный период (14 дней) для фирмы «' || c.name || '», БИН ' || c.bin || '. Роботы ждут настройки: [«Управление»](#admin/tasks). '
              || '14 дней начнутся с первого «Готов к работе».' || case when c.onec_url is null then ' Адрес облачной 1С у фирмы пока не указан.' else '' end,
            a.user_id, a.user_id, (now() at time zone 'Asia/Almaty')::date, false, 'trial:setup:' || tid || ':' || a.user_id)
    on conflict (auto_key) where auto_key is not null do nothing returning id into kid;
    if kid is not null then insert into public.user_task_firms(task_id, company_id) values (kid, p_company); end if;
  end loop;
  return jsonb_build_object('trial_id', tid, 'codes', to_jsonb(codes), 'need_1c', c.onec_url is null);
end $function$;
revoke all on function public.start_firm_trial(uuid) from public, anon;
grant execute on function public.start_firm_trial(uuid) to authenticated, service_role;

-- 6. Старый пробный «по одному роботу» — через те же правила (один пробный на БИН и на пользователя)
create or replace function public.start_robot_trial(p_company uuid, p_robot uuid)
 returns void language plpgsql security definer set search_path = '' as $function$
begin
  perform public.start_firm_trial(p_company);
end $function$;

-- 7. «Готов к работе»: у пробного фирмы первый запуск ставит одну дату окончания на всех роботов фирмы
create or replace function public.admin_set_robot_status(p_company uuid, p_robot uuid, p_status public.robot_setup_status)
 returns void language plpgsql security definer set search_path = '' as $function$
declare v_name text; v_need text[]; v_trial boolean; t record; v_ends timestamptz;
begin
  if not private.is_admin() then raise exception 'Только для администратора ESEP'; end if;
  select is_trial into v_trial from public.company_robots where company_id = p_company and robot_id = p_robot;
  if not found then raise exception 'Подключение не найдено'; end if;
  select * into t from public.robot_trials where company_id = p_company and paid_at is null order by created_at desc limit 1;
  if v_trial and t.id is not null then
    if p_status = 'active' and t.started_at is null then
      update public.robot_trials set started_at = now(), ends_at = now() + interval '14 days' where id = t.id returning ends_at into v_ends;
    else v_ends := t.ends_at; end if;
  end if;
  update public.company_robots
     set status = p_status,
         activated_at = case when p_status = 'active' then now() end,
         activated_by = case when p_status = 'active' then auth.uid() end,
         trial_until = case when not is_trial then null
                            when t.id is not null then v_ends
                            when p_status = 'active' then now() + interval '14 days' else null end
   where company_id = p_company and robot_id = p_robot;
  -- одна дата окончания на всех пробных роботов фирмы
  if v_trial and v_ends is not null then
    update public.company_robots set trial_until = v_ends where company_id = p_company and is_trial and trial_until is distinct from v_ends;
  end if;
  if p_status = 'active' then
    select name, needs_access into v_name, v_need from public.robots where id = p_robot;
    insert into public.company_accesses(company_id, kind)
      select p_company, k from unnest(v_need) k on conflict do nothing;
    insert into public.events(company_id, robot_id, title, body, severity, status)
    values (p_company, p_robot, 'Робот «' || v_name || '» готов к работе',
            case when v_trial then 'Пробный период — до ' || coalesce(to_char(coalesce(v_ends, now() + interval '14 days') at time zone 'Asia/Almaty', 'DD.MM.YYYY'), '') || '. Сообщения робота будут появляться здесь.'
                 else 'Настройка завершена. Сообщения робота будут появляться здесь.' end, 'info', 'new');
  end if;
end $function$;

-- 8. Управление: список пробных, продление, «Сделать платным»
create or replace function public.admin_trials()
 returns jsonb language plpgsql stable security definer set search_path = '' as $function$
begin
  if not private.is_admin() then raise exception 'Только для администратора ESEP'; end if;
  return coalesce((select jsonb_agg(jsonb_build_object(
      'id', t.id, 'company_id', t.company_id, 'firm', co.name, 'bin', t.bin, 'client', p.full_name,
      'created_at', t.created_at, 'started_at', t.started_at, 'ends_at', t.ends_at, 'ended_at', t.ended_at, 'paid_at', t.paid_at,
      'extended_by', t.extended_by,
      'robots', (select count(*) from public.company_robots cr where cr.company_id = t.company_id and cr.is_trial),
      'active', (select count(*) from public.company_robots cr where cr.company_id = t.company_id and cr.is_trial and cr.status = 'active'))
      order by (t.ended_at is not null or t.paid_at is not null), t.ends_at nulls first, t.created_at desc)
    from public.robot_trials t
    left join public.companies co on co.id = t.company_id
    left join public.profiles p on p.id = t.user_id), '[]'::jsonb);
end $function$;
revoke all on function public.admin_trials() from public, anon;
grant execute on function public.admin_trials() to authenticated, service_role;

create or replace function public.admin_trial_extend(p_company uuid, p_days integer default 7)
 returns timestamptz language plpgsql security definer set search_path = '' as $function$
declare t record; v_ends timestamptz;
begin
  if not private.is_admin() then raise exception 'Только для администратора ESEP'; end if;
  if p_days is null or p_days < 1 or p_days > 60 then raise exception 'Продлить можно на 1–60 дней'; end if;
  select * into t from public.robot_trials where company_id = p_company and paid_at is null order by created_at desc limit 1;
  if t.id is null then raise exception 'У фирмы нет пробного периода'; end if;
  if t.started_at is null then raise exception 'Пробный ещё не начался — дата появится после первого «Готов к работе»'; end if;
  update public.robot_trials
     set ends_at = greatest(ends_at, now()) + make_interval(days => p_days), ended_at = null, warned_at = null, extended_by = extended_by + p_days
   where id = t.id returning ends_at into v_ends;
  -- пробные роботы фирмы снова работают (после конца пробного они стояли на паузе)
  update public.company_robots set trial_until = v_ends, enabled = true where company_id = p_company and is_trial;
  insert into public.events(company_id, title, body, severity, status)
  values (p_company, 'Пробный период продлён до ' || to_char(v_ends at time zone 'Asia/Almaty', 'DD.MM.YYYY'),
          'Администратор ESEP продлил пробный период роботов. Роботы работают до ' || to_char(v_ends at time zone 'Asia/Almaty', 'DD.MM.YYYY') || '.', 'info', 'new');
  return v_ends;
end $function$;
revoke all on function public.admin_trial_extend(uuid, integer) from public, anon;
grant execute on function public.admin_trial_extend(uuid, integer) to authenticated, service_role;

create or replace function public.admin_trial_make_paid(p_company uuid)
 returns void language plpgsql security definer set search_path = '' as $function$
begin
  if not private.is_admin() then raise exception 'Только для администратора ESEP'; end if;
  update public.robot_trials set paid_at = now(), ended_at = coalesce(ended_at, now())
   where company_id = p_company and paid_at is null;
  -- настроенные пробные роботы становятся платными и снова работают; ненастроенные остаются в «Ждут настройки»
  update public.company_robots set is_trial = false, trial_until = null,
         enabled = case when status = 'active' then true else enabled end
   where company_id = p_company and is_trial;
end $function$;
revoke all on function public.admin_trial_make_paid(uuid) from public, anon;
grant execute on function public.admin_trial_make_paid(uuid) to authenticated, service_role;

-- 9. Ежедневная проверка (09:00 Алматы): за 3 дня — напоминание; после конца — роботы на паузе, сообщение фирме, задача администраторам
create or replace function private.trials_tick()
 returns integer language plpgsql security definer set search_path = '' as $function$
declare t record; a record; kid uuid; n int := 0; d text; who text;
begin
  for t in select rt.*, co.name as firm from public.robot_trials rt join public.companies co on co.id = rt.company_id
            where rt.started_at is not null and rt.ended_at is null and rt.paid_at is null and rt.warned_at is null
              and rt.ends_at > now() and rt.ends_at <= now() + interval '3 days' loop
    d := to_char(t.ends_at at time zone 'Asia/Almaty', 'DD.MM.YYYY');
    insert into public.events(company_id, title, body, severity, status)
    values (t.company_id, 'Пробный период роботов закончится ' || d,
            'Пробный период роботов по фирме «' || t.firm || '» закончится ' || d || '. Чтобы роботы продолжили работу, подключите их: вкладка «Роботы и отчёты» → «Посмотреть цены».', 'warning', 'new');
    update public.robot_trials set warned_at = now() where id = t.id;
    n := n + 1;
  end loop;
  for t in select rt.*, co.name as firm from public.robot_trials rt left join public.companies co on co.id = rt.company_id
            where rt.started_at is not null and rt.ended_at is null and rt.paid_at is null and rt.ends_at <= now() loop
    d := to_char(t.ends_at at time zone 'Asia/Almaty', 'DD.MM.YYYY');
    update public.robot_trials set ended_at = now() where id = t.id;
    if t.company_id is null then continue; end if;
    -- пауза: настройки и отчёты сохраняются
    update public.company_robots set enabled = false where company_id = t.company_id and is_trial and enabled;
    insert into public.events(company_id, title, body, severity, status)
    values (t.company_id, 'Пробный период роботов закончился',
            'Пробный период по фирме «' || t.firm || '» закончился ' || d || '. Роботы на паузе, их отчёты сохранены в «Сообщениях». Чтобы роботы снова работали, подключите их: вкладка «Роботы и отчёты» → «Посмотреть цены».', 'warning', 'new');
    select full_name into who from public.profiles where id = t.user_id;
    for a in select user_id from public.platform_admins loop
      kid := null;
      insert into public.user_tasks(title, body, created_by, assignee_id, due_date, need_review, auto_key)
      values ('Пробный закончился: ' || t.firm,
              'Пробный период роботов закончился ' || d || '. Фирма «' || t.firm || '», БИН ' || t.bin || coalesce(', клиент: ' || who, '') || '. Связаться с клиентом. Пробные — [«Управление»](#admin/tasks) → «Пробные».',
              a.user_id, a.user_id, (now() at time zone 'Asia/Almaty')::date, false, 'trial:end:' || t.id || ':' || a.user_id)
      on conflict (auto_key) where auto_key is not null do nothing returning id into kid;
      if kid is not null then insert into public.user_task_firms(task_id, company_id) values (kid, t.company_id); end if;
    end loop;
    n := n + 1;
  end loop;
  return n;
end $function$;
revoke all on function private.trials_tick() from public, anon, authenticated;

do $$ begin
  if not exists (select 1 from cron.job where jobname = 'trials-daily') then
    perform cron.schedule('trials-daily', '0 4 * * *', 'select private.trials_tick()');   -- 04:00 UTC = 09:00 Алматы
  end if;
end $$;

-- 10. Запуск по кнопке у фирмы, где пробный уже закончился, не ставится в очередь (серверные роботы и robot-api тоже проверяют)
create or replace function private.robot_runs_trial_gate()
 returns trigger language plpgsql security definer set search_path = '' as $function$
declare keep uuid[];
begin
  if auth.uid() is null or private.is_admin() or new.company_ids is null or cardinality(new.company_ids) = 0 then return new; end if;
  keep := array(select x from unnest(new.company_ids) x
                 where not exists (select 1 from public.company_robots cr where cr.company_id = x and cr.robot_id = new.robot_id
                                    and cr.is_trial and cr.trial_until is not null and cr.trial_until <= now()));
  if cardinality(keep) = 0 then raise exception 'Пробный период закончился — робот на паузе. Подключить: вкладка «Роботы и отчёты» → «Посмотреть цены»'; end if;
  new.company_ids := keep;
  return new;
end $function$;
drop trigger if exists robot_runs_trial_gate on public.robot_runs;
create trigger robot_runs_trial_gate before insert on public.robot_runs for each row execute function private.robot_runs_trial_gate();
