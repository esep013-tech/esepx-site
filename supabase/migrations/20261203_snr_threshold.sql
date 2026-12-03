-- 03.12.2026 — два контролёра порогов (решение Жанны, карточка docs/tasks/2026-12-03-novyy-god-funkcii.md, переделка 3):
--   «Контроль порога НДС» (vat_threshold) — только ОУР без НДС, 10 000 МРП, поля companies.vat_turnover*;
--   «Контроль порога СНР» (snr_threshold, новый) — только СНР на основе упрощённой декларации, 600 000 МРП дохода, поля companies.snr_income*.
-- Оба можно купить отдельно (как любого робота, в т.ч. в пробный период), а к любому роботу, работающему с 1С фирмы (robots.needs_cloud_1c),
-- подходящий по режиму контролёр подключается в подарок (company_robots.gift = true). Отключили последний робот 1С — подарочный контролёр
-- отключается; купленный отдельно (gift = false) не трогается.
-- Расчёт — robot-1c (vatCheck), запуск — прежний: cron vat-threshold-daily → private.vat_check_kick(null), «↻ Обновить» → vat_check_mine / vat_check_now.
-- Идемпотентно. Применять одинаково в esep-test и esep-cabinet. Адресов проектов в файле нет.
-- Заменяет переименование из 20261203_vat_snr.sql («Контроль порога НДС и упрощёнки» → снова «Контроль порога НДС»).

-- 1. Поля
alter table public.robots add column if not exists gift_1c boolean not null default false;          -- контролёр-подарок к роботам 1С
alter table public.company_robots add column if not exists gift boolean not null default false;     -- подключён подарком (не куплен)
alter table public.companies add column if not exists snr_income numeric;
alter table public.companies add column if not exists snr_income_at timestamptz;
alter table public.companies add column if not exists snr_income_err text;
alter table public.companies add column if not exists snr_income_year integer;

-- 2. Роботы: прежнее имя у порога НДС, новый «Контроль порога СНР» — копия строки vat_threshold (режим запуска, исполнитель, human_minutes, trial_ok…)
update public.robots set name = 'Контроль порога НДС'
 where code = 'vat_threshold' and name is distinct from 'Контроль порога НДС';
insert into public.robots
select (jsonb_populate_record(null::public.robots,
          to_jsonb(r) || jsonb_build_object('id', gen_random_uuid(), 'code', 'snr_threshold', 'name', 'Контроль порога СНР',
                                            'sort_order', coalesce(r.sort_order, 0) + 1))).*
  from public.robots r
 where r.code = 'vat_threshold'
   and not exists (select 1 from public.robots where code = 'snr_threshold');
update public.robots
   set description = 'Каждое утро считает доход фирмы на СНР на основе упрощённой декларации с 1 января (все доходы 6000-х счетов, возвраты и скидки — минус) и сравнивает с порогом 600 000 МРП: в норме, близко к порогу (от 80 %) или превышен.'
 where code = 'snr_threshold' and (description is null or description !~ 'СНР');
update public.robots set prep_note = null where code = 'snr_threshold' and prep_note ~ 'НДС';
do $$ begin
  if exists (select 1 from information_schema.columns where table_schema = 'public' and table_name = 'robots' and column_name = 'finds') then
    execute $q$update public.robots set finds = 'Доход фирмы на СНР на основе упрощённой декларации с 1 января и сколько осталось до порога 600 000 МРП.'
               where code = 'snr_threshold' and (finds is null or finds !~ 'СНР')$q$;
  end if;
end $$;
update public.robots set gift_1c = true where code in ('vat_threshold', 'snr_threshold') and not gift_1c;
-- оба контролёра — в каталоге (до 03.12.2026 vat_threshold был выключен is_active = false; новый робот скопирован с ним), иначе gift_sync их не берёт
update public.robots set is_active = true where code in ('vat_threshold', 'snr_threshold') and not is_active;

-- 3. Чужие поля порогов меняет только сервер (robot-1c под service_role) — как было для vat_turnover*
create or replace function private.guard_vat_turnover() returns trigger language plpgsql set search_path to '' as $function$
begin
  if coalesce(auth.role(),'') <> 'service_role' and current_user not in ('postgres','service_role','supabase_admin') then
    new.vat_turnover := old.vat_turnover; new.vat_turnover_at := old.vat_turnover_at; new.vat_turnover_err := old.vat_turnover_err; new.vat_turnover_year := old.vat_turnover_year;
    new.snr_income := old.snr_income; new.snr_income_at := old.snr_income_at; new.snr_income_err := old.snr_income_err; new.snr_income_year := old.snr_income_year;
  end if;
  return new;
end $function$;

-- 4. Учёт работы: порог НДС — снова только ОУР без НДС; порог СНР — своим роботом
create or replace function private.vat_work() returns trigger language plpgsql security definer set search_path to '' as $function$
declare v_robot uuid;
begin
  if new.vat_turnover_at is distinct from old.vat_turnover_at and new.vat_turnover_err is null and new.vat_turnover is not null
     and new.tax_regime = 'general' and new.vat_payer = false and new.archived_at is null then
    select id into v_robot from public.robots where code = 'vat_threshold';
    if v_robot is not null then
      insert into public.robot_work(company_id, robot_id, task, day, minutes)
      values (new.id, v_robot, 'vat', (new.vat_turnover_at at time zone 'Asia/Qyzylorda')::date, (select human_minutes from public.robots where id = v_robot))
      on conflict do nothing;
    end if;
  end if;
  return new;
end $function$;

create or replace function private.snr_work() returns trigger language plpgsql security definer set search_path to '' as $function$
declare v_robot uuid;
begin
  if new.snr_income_at is distinct from old.snr_income_at and new.snr_income_err is null and new.snr_income is not null
     and new.tax_regime = 'simplified' and new.archived_at is null then
    select id into v_robot from public.robots where code = 'snr_threshold';
    if v_robot is not null then
      insert into public.robot_work(company_id, robot_id, task, day, minutes)
      values (new.id, v_robot, 'snr', (new.snr_income_at at time zone 'Asia/Qyzylorda')::date, (select human_minutes from public.robots where id = v_robot))
      on conflict do nothing;
    end if;
  end if;
  return new;
end $function$;
revoke all on function private.snr_work() from public, anon, authenticated;
drop trigger if exists snr_work on public.companies;
create trigger snr_work after update of snr_income_at on public.companies for each row execute function private.snr_work();

-- 5. Подарок к роботам 1С: подходящий по режиму контролёр включается, пока у фирмы включён хоть один робот 1С (не контролёр)
create or replace function private.gift_sync(p_company uuid) returns void language plpgsql security definer set search_path to '' as $function$
declare c record; g record; cur record; has1c boolean; want boolean;
begin
  select id, tax_regime, vat_payer, archived_at into c from public.companies where id = p_company;
  if c.id is null then return; end if;
  -- «робот 1С работает» — то же правило, что private.robot_on: включён, «Готов к работе», пробный — не истёк
  has1c := c.archived_at is null and exists (
    select 1 from public.company_robots cr join public.robots r on r.id = cr.robot_id
     where cr.company_id = p_company and cr.enabled and cr.status = 'active' and (not cr.is_trial or cr.trial_until is null or cr.trial_until > now())
       and r.needs_cloud_1c and not r.gift_1c);
  perform set_config('esep.gift_sync', '1', true);   -- свои изменения: триггер gift_bought их не считает покупкой
  for g in select id, code from public.robots where gift_1c and is_active loop
    want := has1c and case g.code
      when 'vat_threshold' then c.tax_regime = 'general' and c.vat_payer = false
      when 'snr_threshold' then c.tax_regime = 'simplified'
      else false end;
    select * into cur from public.company_robots where company_id = p_company and robot_id = g.id;
    if want then
      if cur.robot_id is null then
        insert into public.company_robots(company_id, robot_id, enabled, status, is_trial, gift) values (p_company, g.id, true, 'active', false, true)
        on conflict (company_id, robot_id) do nothing;
      elsif cur.gift or not cur.enabled or cur.is_trial then
        -- отключённый или пробный контролёр становится подарком; купленный отдельно (включён, не пробный, не подарок) — не трогаем
        update public.company_robots set enabled = true, status = 'active', is_trial = false, trial_until = null, gift = true
         where company_id = p_company and robot_id = g.id and not (enabled and status = 'active' and not is_trial and gift);
      end if;
    elsif cur.robot_id is not null and cur.gift and cur.enabled then
      update public.company_robots set enabled = false where company_id = p_company and robot_id = g.id;
    end if;
  end loop;
  perform set_config('esep.gift_sync', '', true);
end $function$;
revoke all on function private.gift_sync(uuid) from public, anon, authenticated;

create or replace function private.gift_sync_cr() returns trigger language plpgsql security definer set search_path to '' as $function$
declare cid uuid; rid uuid;
begin
  if tg_op = 'DELETE' then cid := old.company_id; rid := old.robot_id; else cid := new.company_id; rid := new.robot_id; end if;
  -- изменения самих контролёров синхронизацию не запускают (иначе подарок включал бы себя сам)
  if exists (select 1 from public.robots where id = rid and gift_1c) then return null; end if;
  perform private.gift_sync(cid);
  return null;
end $function$;
revoke all on function private.gift_sync_cr() from public, anon, authenticated;
drop trigger if exists gift_sync on public.company_robots;
create trigger gift_sync after insert or delete or update of enabled, status, is_trial, trial_until on public.company_robots for each row execute function private.gift_sync_cr();

create or replace function private.gift_sync_co() returns trigger language plpgsql security definer set search_path to '' as $function$
begin
  perform private.gift_sync(new.id);
  return null;
end $function$;
revoke all on function private.gift_sync_co() from public, anon, authenticated;
drop trigger if exists gift_sync on public.companies;
create trigger gift_sync after update of tax_regime, vat_payer, archived_at on public.companies for each row
  when (old.tax_regime is distinct from new.tax_regime or old.vat_payer is distinct from new.vat_payer or old.archived_at is distinct from new.archived_at)
  execute function private.gift_sync_co();

-- 5а. Контролёр куплен: администратор (или пользователь) включает его не через gift_sync — подарочная метка снимается.
--     Пробный период: контролёр, не подходящий фирме по режиму (НДС — только ОУР без НДС, СНР — только упрощённая декларация), не добавляется
--     (start_firm_trial / start_robot_trial — строка просто не пишется, остальные роботы пробного ставятся как обычно).
create or replace function private.gift_bought() returns trigger language plpgsql security definer set search_path to '' as $function$
declare v_code text; c record;
begin
  select code into v_code from public.robots where id = new.robot_id and gift_1c;
  if v_code is null then return new; end if;
  if new.is_trial and new.enabled then
    select tax_regime, vat_payer into c from public.companies where id = new.company_id;
    -- case в скобках: без них PL/pgSQL обрезает условие if на первом then внутри case
    if not (case v_code when 'vat_threshold' then c.tax_regime = 'general' and c.vat_payer = false
                        when 'snr_threshold' then c.tax_regime = 'simplified' else true end) then
      return null;
    end if;
  end if;
  if coalesce(current_setting('esep.gift_sync', true), '') <> '1' and new.gift
     and (tg_op = 'INSERT' or (new.enabled and not old.enabled) or (new.status = 'active' and old.status is distinct from 'active') or new.is_trial) then
    new.gift := false;
  end if;
  return new;
end $function$;
revoke all on function private.gift_bought() from public, anon, authenticated;
drop trigger if exists gift_bought on public.company_robots;
create trigger gift_bought before insert or update on public.company_robots for each row execute function private.gift_bought();

-- 6. Разовая досинхронизация существующих фирм
do $$ declare r record; begin
  for r in select id from public.companies loop perform private.gift_sync(r.id); end loop;
end $$;
