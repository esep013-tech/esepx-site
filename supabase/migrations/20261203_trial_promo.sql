-- 03.12.2026 — новогодняя акция «+14 дней к пробному периоду до 31.12» (решение Жанны 03.12.2026;
-- карточки docs/tasks/2026-12-03-novyy-god-funkcii.md, часть 5, и docs/tasks/2026-12-03-besplatno-i-probnyy-period.md).
-- Пробный, начатый (первый «Готов к работе») по последний день акции включительно (дата Asia/Almaty), длится 14 + trial_promo_days дней.
-- Даты акции — в private.settings: trial_promo_until (ГГГГ-ММ-ДД, последний день), trial_promo_days (сколько дней добавить).
-- Следующая акция — без программиста: update private.settings set v = '…' where k in ('trial_promo_until', 'trial_promo_days').
-- Идемпотентно: можно применять повторно. Одинаково в esep-test и esep-cabinet. Дополняет 20261203_trial_stage1.sql.

-- 1. Настройки акции (если уже есть — не трогаем)
insert into private.settings (k, v) select 'trial_promo_until', '2026-12-31' where not exists (select 1 from private.settings where k = 'trial_promo_until');
insert into private.settings (k, v) select 'trial_promo_days', '14' where not exists (select 1 from private.settings where k = 'trial_promo_days');

-- 2. Сколько дней акции добавляется к пробному, начатому в момент p_at (0 — акции нет)
create or replace function private.trial_promo_days(p_at timestamptz default now())
 returns integer language sql stable security definer set search_path = '' as $function$
  select case when u.d is not null and (p_at at time zone 'Asia/Almaty')::date <= u.d then coalesce(n.d, 0) else 0 end
    from (select (select case when trim(v) ~ '^\d{4}-\d{2}-\d{2}$' then trim(v)::date end from private.settings where k = 'trial_promo_until') as d) u,
         (select (select case when trim(v) ~ '^\d{1,2}$' then trim(v)::int end from private.settings where k = 'trial_promo_days') as d) n;
$function$;
revoke all on function private.trial_promo_days(timestamptz) from public, anon, authenticated;
grant execute on function private.trial_promo_days(timestamptz) to service_role;

-- 3. Одна длительность пробного периода (14 дней + акция) — её читают все места, где было зашито 14
create or replace function private.trial_days(p_at timestamptz default now())
 returns integer language sql stable security definer set search_path = '' as $function$
  select 14 + private.trial_promo_days(p_at);
$function$;
revoke all on function private.trial_days(timestamptz) from public, anon, authenticated;
grant execute on function private.trial_days(timestamptz) to service_role;

-- 4. Признак «акция уже учтена» у пробного: сколько дней добавлено по акции (0 — не добавлялось).
--    Ставится при старте отсчёта и при разовом продлении ниже — повторное применение миграции не продлит второй раз.
alter table public.robot_trials add column if not exists promo_days integer not null default 0;

-- 5. Для кабинета: длительность пробного сейчас, акция и использован ли пробный текущим пользователем
create or replace function public.trial_offer()
 returns jsonb language plpgsql stable security definer set search_path = '' as $function$
declare me uuid := auth.uid(); pd int := private.trial_promo_days();
begin
  if me is null then raise exception 'Нужно войти в кабинет'; end if;
  return jsonb_build_object(
    'base', 14,
    'days', 14 + pd,
    'promo_days', pd,
    'promo_until', case when pd > 0 then (select trim(v) from private.settings where k = 'trial_promo_until') end,
    'used', exists (select 1 from public.robot_trials where user_id = me));
end $function$;
revoke all on function public.trial_offer() from public, anon;
grant execute on function public.trial_offer() to authenticated, service_role;

-- 6. Включить пробный на фирму — как в trial_stage1, в задаче администраторам — длительность из private.trial_days()
create or replace function public.start_firm_trial(p_company uuid)
 returns jsonb language plpgsql security definer set search_path = '' as $function$
declare me uuid := auth.uid(); c record; t record; tid uuid; codes text[] := '{}'; r record; a record; kid uuid; nm text; nd int := private.trial_days();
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
            'Клиент включил пробный период (' || nd || ' дней) для фирмы «' || c.name || '», БИН ' || c.bin || '. Роботы ждут настройки: [«Управление»](#admin/tasks). '
              || 'Дни пробного начнутся с первого «Готов к работе»'
              || case when private.trial_promo_days() > 0 then ' (по акции — ' || nd || ' дней, если первый робот заработает до '
                        || to_char((select trim(v)::date from private.settings where k = 'trial_promo_until'), 'DD.MM.YYYY') || ' включительно)' else '' end || '.'
              || case when c.onec_url is null then ' Адрес облачной 1С у фирмы пока не указан.' else '' end,
            a.user_id, a.user_id, (now() at time zone 'Asia/Almaty')::date, false, 'trial:setup:' || tid || ':' || a.user_id)
    on conflict (auto_key) where auto_key is not null do nothing returning id into kid;
    if kid is not null then insert into public.user_task_firms(task_id, company_id) values (kid, p_company); end if;
  end loop;
  return jsonb_build_object('trial_id', tid, 'codes', to_jsonb(codes), 'need_1c', c.onec_url is null, 'days', nd);
end $function$;
revoke all on function public.start_firm_trial(uuid) from public, anon;
grant execute on function public.start_firm_trial(uuid) to authenticated, service_role;

-- 7. «Готов к работе»: первый запуск ставит дату окончания = сейчас + private.trial_days() и запоминает дни акции
create or replace function public.admin_set_robot_status(p_company uuid, p_robot uuid, p_status public.robot_setup_status)
 returns void language plpgsql security definer set search_path = '' as $function$
declare v_name text; v_need text[]; v_trial boolean; t record; v_ends timestamptz; v_len interval := make_interval(days => private.trial_days());
begin
  if not private.is_admin() then raise exception 'Только для администратора ESEP'; end if;
  select is_trial into v_trial from public.company_robots where company_id = p_company and robot_id = p_robot;
  if not found then raise exception 'Подключение не найдено'; end if;
  select * into t from public.robot_trials where company_id = p_company and paid_at is null order by created_at desc limit 1;
  if v_trial and t.id is not null then
    if p_status = 'active' and t.started_at is null then
      update public.robot_trials set started_at = now(), ends_at = now() + v_len, promo_days = private.trial_promo_days()
       where id = t.id returning ends_at into v_ends;
    else v_ends := t.ends_at; end if;
  end if;
  update public.company_robots
     set status = p_status,
         activated_at = case when p_status = 'active' then now() end,
         activated_by = case when p_status = 'active' then auth.uid() end,
         trial_until = case when not is_trial then null
                            when t.id is not null then v_ends
                            when p_status = 'active' then now() + v_len else null end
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
            case when v_trial then 'Пробный период — до ' || coalesce(to_char(coalesce(v_ends, now() + v_len) at time zone 'Asia/Almaty', 'DD.MM.YYYY'), '') || '. Сообщения робота будут появляться здесь.'
                 else 'Настройка завершена. Сообщения робота будут появляться здесь.' end, 'info', 'new');
  end if;
end $function$;

-- 8. Разово: уже идущие пробные, начатые в месяце акции и ещё не закончившиеся, продлеваются на дни акции.
--    Только пока акция действует; признак promo_days > 0 — повторное применение их не трогает.
do $$
declare pd int := private.trial_promo_days(); r record;
begin
  if pd <= 0 then return; end if;
  for r in
    update public.robot_trials rt
       set ends_at = rt.ends_at + make_interval(days => pd), promo_days = pd, warned_at = null
     where rt.promo_days = 0 and rt.started_at is not null and rt.ended_at is null and rt.paid_at is null and rt.ends_at > now()
       and (rt.started_at at time zone 'Asia/Almaty')::date
           >= date_trunc('month', (select trim(v)::date from private.settings where k = 'trial_promo_until'))::date
    returning rt.id, rt.company_id, rt.ends_at
  loop
    if r.company_id is null then continue; end if;
    update public.company_robots set trial_until = r.ends_at where company_id = r.company_id and is_trial;
    insert into public.events(company_id, title, body, severity, status)
    values (r.company_id, 'Пробный период продлён до ' || to_char(r.ends_at at time zone 'Asia/Almaty', 'DD.MM.YYYY'),
            'Новогодняя акция: пробный период роботов — ' || (14 + pd) || ' дней вместо 14. Роботы работают до ' || to_char(r.ends_at at time zone 'Asia/Almaty', 'DD.MM.YYYY') || '.', 'info', 'new');
  end loop;
end $$;
