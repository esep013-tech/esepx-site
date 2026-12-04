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
