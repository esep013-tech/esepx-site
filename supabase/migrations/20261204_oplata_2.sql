-- 04.12.2026 — оплата роботов, этап 2 «Оплатить» + автопродление (карточка docs/tasks/2026-12-04-oplata.md).
-- Цены — из «Калькулятора» (решение Жанны 04.12.2026 21:57): сумму считает общий модуль /calc-core.js в функции pay,
-- здесь — только хранение и проверки. Запись счёта — public.pay_invoice_write (только служебный ключ, вызывает функция pay).
-- Применять после 20261204_oplata_1.sql. Идемпотентно. Одинаково в esep-test и esep-cabinet.
-- Telegram администратору — через функцию tg-send {admin_text} (_shared/tg_admin.ts, без названий фирм; ветка помощника без данных).

-- ===== 1. Связь робота с «Калькулятором», автопродление, ступень объёма =====
alter table public.robots add column if not exists calc_key text;   -- ключ услуги в «Калькуляторе»: kn, stat, vat, snr, diag, debts, poa, unpaid, orig, vyp, inv, akt, kas
update public.robots set calc_key = m.k
  from (values ('kn_monitoring', 'kn'), ('statistics', 'stat'), ('vat_threshold', 'vat'), ('snr_threshold', 'snr'), ('esf_diagnostics', 'diag'),
               ('counterparty_debts', 'debts'), ('powers_of_attorney', 'poa'), ('unpaid_invoices', 'unpaid'), ('missing_docs', 'orig'), ('kaspi_1c', 'kas')) m(code, k)
 where public.robots.code = m.code and public.robots.calc_key is null;
alter table public.company_robots add column if not exists autorenew boolean not null default true;   -- «Не продлевать» = false
alter table public.company_robots add column if not exists calc_tier smallint not null default 0;      -- ступень объёма (выписки, счета, акты, Kaspi): 0 — первая

-- ===== 2. Право «Оплата» — у всех ролей фирмы (ответ Жанны 5). role_rights целиком из 20261203_dostup_po_rolyam.sql + pay =====
create or replace function public.role_rights()
returns jsonb
language sql
immutable
set search_path = public
as $$
  select jsonb_build_object(
    'bank_view',  jsonb_build_array('owner', 'chief_accountant', 'operator_1c', 'service'),
    'bank_write', jsonb_build_array('owner', 'chief_accountant', 'operator_1c'),
    'inv_view',   jsonb_build_array('owner', 'chief_accountant', 'operator_1c', 'service'),
    'inv_write',  jsonb_build_array('owner', 'chief_accountant', 'operator_1c'),
    'akt_view',   jsonb_build_array('owner', 'chief_accountant', 'operator_1c', 'service'),
    'akt_write',  jsonb_build_array('owner', 'chief_accountant', 'operator_1c'),
    'robot_run',  jsonb_build_array('owner', 'chief_accountant', 'operator_1c', 'service'),
    'robot_pick', jsonb_build_array('owner', 'chief_accountant', 'service'),
    'req_edit',   jsonb_build_array('owner', 'chief_accountant', 'service'),
    'mark',       jsonb_build_array('owner', 'chief_accountant', 'operator_1c', 'service'),
    'note',       jsonb_build_array('owner', 'manager', 'chief_accountant', 'operator_1c', 'service'),
    'ai',         jsonb_build_array('owner', 'manager', 'chief_accountant', 'operator_1c', 'service'),
    'pay',        jsonb_build_array('owner', 'manager', 'chief_accountant', 'operator_1c', 'service')
  );
$$;

-- может ли пользователь (не обязательно вошедший — для функции pay) оплачивать роботов фирмы
create or replace function private.user_can_pay(p_user uuid, p_company uuid)
 returns boolean language sql stable security definer set search_path = '' as $function$
  select exists (select 1 from public.memberships m join public.companies c on c.id = m.company_id and c.archived_at is null
                  where m.company_id = p_company and m.user_id = p_user and public.role_can(m.role::text, 'pay'));
$function$;
revoke all on function private.user_can_pay(uuid, uuid) from public, anon, authenticated;

-- ===== 3. Настройки: QR и ссылка Kaspi Pay, КНП, срок счёта =====
alter table public.pay_settings add column if not exists kaspi_qr text;                    -- картинка QR Kaspi Pay (data:image/…, до 300 КБ)
alter table public.pay_settings add column if not exists kaspi_link text;                  -- ссылка на оплату Kaspi Pay (если есть)
alter table public.pay_settings add column if not exists knp text not null default '859';  -- КНП в счёте
alter table public.pay_settings add column if not exists due_days integer not null default 5 check (due_days between 1 and 30);   -- оплатить в течение N рабочих дней
-- в неполном первом месяце осталось дней ≤ short_days — в счёт сразу добавляется следующий месяц отдельной строкой (решение Жанны 04.12.2026 22:17)
alter table public.pay_settings add column if not exists short_days integer not null default 10 check (short_days between 0 and 31);

create or replace function public.admin_pay_settings()
 returns jsonb language plpgsql stable security definer set search_path = '' as $function$
begin
  if not private.is_admin() then raise exception 'Только для администратора ESEP'; end if;
  return (select jsonb_build_object('seller_company_id', s.seller_company_id, 'auto_off', s.auto_off, 'remind_days', s.remind_days,
                                    'kaspi_qr', s.kaspi_qr, 'kaspi_link', s.kaspi_link, 'knp', s.knp, 'due_days', s.due_days, 'short_days', s.short_days,
                                    'updated_at', s.updated_at, 'who', p.full_name)
            from public.pay_settings s left join public.profiles p on p.id = s.updated_by where s.id = 1);
end $function$;
revoke all on function public.admin_pay_settings() from public, anon;
grant execute on function public.admin_pay_settings() to authenticated, service_role;

create or replace function public.admin_pay_settings_save(p jsonb)
 returns jsonb language plpgsql security definer set search_path = '' as $function$
declare s public.pay_settings; v_seller uuid; v_off boolean; v_days integer; v_qr text; v_link text; v_knp text; v_due integer; v_short integer; b jsonb := '{}'::jsonb; a jsonb := '{}'::jsonb;
begin
  if not private.is_admin() then raise exception 'Только для администратора ESEP'; end if;
  insert into public.pay_settings(id) values (1) on conflict (id) do nothing;
  select * into s from public.pay_settings where id = 1 for update;
  v_seller := case when p ? 'seller_company_id' then nullif(p ->> 'seller_company_id', '')::uuid else s.seller_company_id end;
  v_off := case when p ? 'auto_off' then coalesce((p ->> 'auto_off')::boolean, false) else s.auto_off end;
  v_days := case when p ? 'remind_days' then (p ->> 'remind_days')::integer else s.remind_days end;
  v_qr := case when p ? 'kaspi_qr' then nullif(p ->> 'kaspi_qr', '') else s.kaspi_qr end;
  v_link := case when p ? 'kaspi_link' then nullif(btrim(p ->> 'kaspi_link'), '') else s.kaspi_link end;
  v_knp := case when p ? 'knp' then coalesce(nullif(btrim(p ->> 'knp'), ''), '859') else s.knp end;
  v_due := case when p ? 'due_days' then (p ->> 'due_days')::integer else s.due_days end;
  v_short := case when p ? 'short_days' then (p ->> 'short_days')::integer else s.short_days end;
  if v_seller is not null and not exists (select 1 from public.companies where id = v_seller and archived_at is null) then
    raise exception 'Фирма-продавец не найдена или в архиве';
  end if;
  if v_days is null or v_days < 1 or v_days > 30 then raise exception 'Напоминание — за 1–30 дней'; end if;
  if v_due is null or v_due < 1 or v_due > 30 then raise exception 'Срок оплаты счёта — 1–30 рабочих дней'; end if;
  if v_short is null or v_short < 0 or v_short > 31 then raise exception 'Порог «мало дней до конца месяца» — 0–31'; end if;
  if v_qr is not null and (v_qr !~ '^data:image/(png|jpeg|gif|webp);base64,' or length(v_qr) > 400000) then raise exception 'QR — картинка PNG или JPG до 300 КБ'; end if;
  if v_link is not null and v_link !~ '^https://' then raise exception 'Ссылка Kaspi Pay — адрес https://…'; end if;
  if v_knp !~ '^\d{3}$' then raise exception 'КНП — три цифры'; end if;
  if v_seller is distinct from s.seller_company_id then b := b || jsonb_build_object('seller_company_id', s.seller_company_id); a := a || jsonb_build_object('seller_company_id', v_seller); end if;
  if v_off is distinct from s.auto_off then b := b || jsonb_build_object('auto_off', s.auto_off); a := a || jsonb_build_object('auto_off', v_off); end if;
  if v_days is distinct from s.remind_days then b := b || jsonb_build_object('remind_days', s.remind_days); a := a || jsonb_build_object('remind_days', v_days); end if;
  if v_qr is distinct from s.kaspi_qr then b := b || jsonb_build_object('kaspi_qr', s.kaspi_qr is not null); a := a || jsonb_build_object('kaspi_qr', v_qr is not null); end if;
  if v_link is distinct from s.kaspi_link then b := b || jsonb_build_object('kaspi_link', s.kaspi_link); a := a || jsonb_build_object('kaspi_link', v_link); end if;
  if v_knp is distinct from s.knp then b := b || jsonb_build_object('knp', s.knp); a := a || jsonb_build_object('knp', v_knp); end if;
  if v_due is distinct from s.due_days then b := b || jsonb_build_object('due_days', s.due_days); a := a || jsonb_build_object('due_days', v_due); end if;
  if v_short is distinct from s.short_days then b := b || jsonb_build_object('short_days', s.short_days); a := a || jsonb_build_object('short_days', v_short); end if;
  if a = '{}'::jsonb then return public.admin_pay_settings(); end if;
  update public.pay_settings set seller_company_id = v_seller, auto_off = v_off, remind_days = v_days, kaspi_qr = v_qr, kaspi_link = v_link,
         knp = v_knp, due_days = v_due, short_days = v_short, updated_at = now(), updated_by = auth.uid() where id = 1;
  perform private.pay_log('settings_edit', null, null, b, a);
  return public.admin_pay_settings();
end $function$;
revoke all on function public.admin_pay_settings_save(jsonb) from public, anon;
grant execute on function public.admin_pay_settings_save(jsonb) to authenticated, service_role;

-- Управление → «Оплаты» → «Настройки»: какому роботу какая услуга «Калькулятора»
create or replace function public.admin_robot_calc_set(p_robot uuid, p_key text)
 returns void language plpgsql security definer set search_path = '' as $function$
declare v_old text;
begin
  if not private.is_admin() then raise exception 'Только для администратора ESEP'; end if;
  if p_key is not null and p_key !~ '^[a-z]{2,10}$' then raise exception 'Ключ услуги «Калькулятора» — латинские буквы'; end if;
  select calc_key into v_old from public.robots where id = p_robot;
  if not found then raise exception 'Робот не найден'; end if;
  if v_old is not distinct from nullif(p_key, '') then return; end if;
  update public.robots set calc_key = nullif(p_key, '') where id = p_robot;
  perform private.pay_log('settings_edit', null, p_robot, jsonb_build_object('calc_key', v_old), jsonb_build_object('calc_key', nullif(p_key, '')));
end $function$;
revoke all on function public.admin_robot_calc_set(uuid, text) from public, anon;
grant execute on function public.admin_robot_calc_set(uuid, text) to authenticated, service_role;

-- Управление → «Оплаты» → «Подписки»: ступень объёма у подключения (выписки, счета, акты, Kaspi)
create or replace function public.admin_set_calc_tier(p_company uuid, p_robot uuid, p_tier integer)
 returns void language plpgsql security definer set search_path = '' as $function$
declare v_old smallint;
begin
  if not private.is_admin() then raise exception 'Только для администратора ESEP'; end if;
  if p_tier is null or p_tier < 0 or p_tier > 9 then raise exception 'Ступень — 0–9'; end if;
  select calc_tier into v_old from public.company_robots where company_id = p_company and robot_id = p_robot;
  if not found then raise exception 'Робот к фирме не подключён'; end if;
  if v_old = p_tier then return; end if;
  update public.company_robots set calc_tier = p_tier where company_id = p_company and robot_id = p_robot;
  perform private.pay_log('paid_until_edit', p_company, p_robot, jsonb_build_object('calc_tier', v_old), jsonb_build_object('calc_tier', p_tier));
end $function$;
revoke all on function public.admin_set_calc_tier(uuid, uuid, integer) from public, anon;
grant execute on function public.admin_set_calc_tier(uuid, uuid, integer) to authenticated, service_role;

-- «Подписки» в «Управлении»: + услуга «Калькулятора», ступень объёма, «Не продлевать» (тело — из 20261204_oplata_1.sql)
create or replace function public.admin_pay_subs()
 returns jsonb language plpgsql stable security definer set search_path = '' as $function$
begin
  if not private.is_admin() then raise exception 'Только для администратора ESEP'; end if;
  return coalesce((select jsonb_agg(jsonb_build_object(
      'company_id', cr.company_id, 'firm', co.name, 'bin', co.bin, 'robot_id', cr.robot_id, 'robot', rb.name,
      'status', cr.status, 'enabled', cr.enabled, 'is_trial', cr.is_trial, 'trial_until', cr.trial_until, 'gift', cr.gift,
      'paid_until', cr.paid_until, 'pay_by', private.pay_workday_le(cr.paid_until), 'paid_off_at', cr.paid_off_at,
      'calc_key', rb.calc_key, 'calc_tier', cr.calc_tier, 'autorenew', cr.autorenew)
      order by co.name, rb.sort_order)
    from public.company_robots cr
    join public.companies co on co.id = cr.company_id and co.archived_at is null
    join public.robots rb on rb.id = cr.robot_id), '[]'::jsonb);
end $function$;
revoke all on function public.admin_pay_subs() from public, anon;
grant execute on function public.admin_pay_subs() to authenticated, service_role;

-- ===== 4. Плательщики, счета, оплаты, платёжки =====
create table if not exists public.payers (
  id uuid primary key default gen_random_uuid(),
  bin text not null unique check (bin ~ '^\d{12}$'),
  name text not null,
  address text,
  kind text check (kind in ('IP', 'UL')),
  company_id uuid references public.companies(id) on delete set null,   -- если это фирма кабинета
  registry jsonb,                                                       -- что ответил реестр (функция registry, действие payer)
  created_by uuid references auth.users(id) on delete set null,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create table if not exists private.pay_seq (year integer primary key, n integer not null default 0);   -- номер счёта: с 1 каждый год
revoke all on private.pay_seq from public, anon, authenticated;

create table if not exists public.invoices (
  id uuid primary key default gen_random_uuid(),
  number text not null unique,                       -- ESEP-2026-000123
  payer_id uuid not null references public.payers(id),
  payer jsonb not null,                              -- плательщик на момент выставления: name, bin, address, kind
  seller jsonb not null,                             -- продавец из «Реквизитов» фирмы-продавца на момент выставления
  created_by uuid references auth.users(id) on delete set null,   -- пусто — автосчёт
  kind text not null default 'manual' check (kind in ('manual', 'renew')),
  renew_of uuid references public.invoices(id) on delete set null,
  status text not null default 'issued' check (status in ('issued', 'partly', 'paid', 'expired', 'cancelled')),
  issued_on date not null,
  due_on date not null,
  months integer not null default 1 check (months in (1, 6, 12)),
  period_from date,
  period_to date,
  subtotal numeric(14, 2) not null default 0,
  discount numeric(14, 2) not null default 0,
  total numeric(14, 2) not null check (total > 0),
  paid_sum numeric(14, 2) not null default 0,
  vat_text text not null default 'Без НДС',
  knp text,
  calc jsonb,                                        -- скидки «Калькулятора», применённые в счёте (предоплата, объём, потолок)
  paid_at timestamptz,
  cancelled_at timestamptz,
  cancelled_by uuid references auth.users(id) on delete set null,
  onec_sale_key text,                                -- этап 5
  onec_sale_at timestamptz,
  created_at timestamptz not null default now()
);
create index if not exists invoices_status_idx on public.invoices(status);
create index if not exists invoices_payer_idx on public.invoices(payer_id);

create table if not exists public.invoice_lines (
  id bigint generated always as identity primary key,
  invoice_id uuid not null references public.invoices(id) on delete cascade,
  company_id uuid not null references public.companies(id),
  robot_id uuid references public.robots(id),
  kind text not null default 'sub' check (kind in ('sub', 'gift', 'setup')),   -- подписка / в подарок / подключение Kaspi разово
  title text not null,
  calc_key text,
  period_from date,
  period_to date,
  days integer,
  days_in_month integer,
  price numeric(14, 2) not null default 0,          -- цена «Калькулятора» за фирму в месяц на момент выставления
  calc_pct numeric(5, 2) not null default 0,        -- скидка «Калькулятора» (предоплата, объём; у Kaspi — своя)
  promo_pct integer not null default 0,             -- скидка по акции (на первый месяц строки)
  promo_sum numeric(14, 2) not null default 0,
  grant_id uuid references public.promotion_grants(id) on delete set null,
  gift boolean not null default false,
  full_sum numeric(14, 2) not null default 0,       -- без скидок
  sum numeric(14, 2) not null default 0
);
create index if not exists invoice_lines_inv_idx on public.invoice_lines(invoice_id);
create index if not exists invoice_lines_cr_idx on public.invoice_lines(company_id, robot_id);

create table if not exists public.payments (
  id uuid primary key default gen_random_uuid(),
  source text not null check (source in ('bank', 'kaspi_pay', 'kaspi_api', 'manual')),
  amount numeric(14, 2) not null check (amount > 0),
  paid_at date not null,
  payer_bin text,
  payer_name text,
  purpose text,
  ref text not null unique,                          -- ключ от дублей
  status text not null default 'matched' check (status in ('matched', 'review', 'ignored')),
  note text,
  matched_by uuid references auth.users(id) on delete set null,
  matched_at timestamptz,
  created_at timestamptz not null default now()
);
create table if not exists public.payment_alloc (
  payment_id uuid not null references public.payments(id) on delete cascade,
  invoice_id uuid not null references public.invoices(id) on delete cascade,
  amount numeric(14, 2) not null check (amount > 0),
  primary key (payment_id, invoice_id)
);

create table if not exists public.payment_proofs (
  id uuid primary key default gen_random_uuid(),
  invoice_id uuid not null references public.invoices(id) on delete cascade,
  path text not null unique,                         -- pay-proofs/<invoice_id>/<…>
  file_name text not null,
  size integer not null,
  mime text not null,
  uploaded_by uuid references auth.users(id) on delete set null,
  uploaded_at timestamptz not null default now(),
  status text not null default 'new' check (status in ('new', 'accepted', 'rejected')),
  note text,
  reviewed_by uuid references auth.users(id) on delete set null,
  reviewed_at timestamptz
);
create index if not exists payment_proofs_inv_idx on public.payment_proofs(invoice_id);

-- ограничение частоты проверки плательщика в реестре (функция registry, действие payer)
create table if not exists public.pay_payer_hits (user_id uuid not null, at timestamptz not null default now());
create index if not exists pay_payer_hits_idx on public.pay_payer_hits(user_id, at desc);

alter table public.promotion_grants add column if not exists used_invoice_id uuid references public.invoices(id) on delete set null;
alter table public.promotion_grants add column if not exists used_at timestamptz;

-- RLS: напрямую — ничего; чтение и запись — только функциями ниже (security definer) и служебным ключом
do $$ declare t text; begin
  foreach t in array array['payers', 'invoices', 'invoice_lines', 'payments', 'payment_alloc', 'payment_proofs', 'pay_payer_hits'] loop
    execute format('alter table public.%I enable row level security', t);
    execute format('revoke all on public.%I from anon, authenticated', t);
    execute format('grant all on public.%I to service_role', t);
  end loop;
end $$;

-- ===== 5. Платёжки — приватный бакет pay-proofs (PDF, JPG, PNG до 5 МБ) =====
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('pay-proofs', 'pay-proofs', false, 5242880, array['application/pdf', 'image/jpeg', 'image/png'])
on conflict (id) do update set public = false, file_size_limit = 5242880, allowed_mime_types = array['application/pdf', 'image/jpeg', 'image/png'];

-- видит ли вошедший счёт: администратор ESEP или участник хоть одной фирмы счёта с правом «Оплата»
create or replace function public.pay_inv_visible(p_invoice uuid)
 returns boolean language sql stable security definer set search_path = '' as $function$
  select private.is_admin() or exists (select 1 from public.invoice_lines l where l.invoice_id = p_invoice and public.firm_can(l.company_id, 'pay'));
$function$;
revoke all on function public.pay_inv_visible(uuid) from public, anon;
grant execute on function public.pay_inv_visible(uuid) to authenticated, service_role;

-- путь в бакете: <id счёта>/<имя>; пользователь — только к своим неоплаченным счетам, читать — свои и администратор
create or replace function public.pay_proof_path_ok(p_name text, p_write boolean)
 returns boolean language plpgsql stable security definer set search_path = '' as $function$
declare v_id uuid; v_st text;
begin
  begin v_id := split_part(p_name, '/', 1)::uuid; exception when others then return false; end;
  select status into v_st from public.invoices where id = v_id;
  if v_st is null then return false; end if;
  if p_write then return v_st in ('issued', 'partly', 'expired') and exists (select 1 from public.invoice_lines l where l.invoice_id = v_id and public.firm_can(l.company_id, 'pay')); end if;
  return public.pay_inv_visible(v_id);
end $function$;
revoke all on function public.pay_proof_path_ok(text, boolean) from public, anon;
grant execute on function public.pay_proof_path_ok(text, boolean) to authenticated, service_role;

do $$ begin
  if not exists (select 1 from pg_policies where schemaname = 'storage' and tablename = 'objects' and policyname = 'pay_proofs_insert') then
    create policy pay_proofs_insert on storage.objects for insert to authenticated
      with check (bucket_id = 'pay-proofs' and public.pay_proof_path_ok(name, true));
  end if;
  if not exists (select 1 from pg_policies where schemaname = 'storage' and tablename = 'objects' and policyname = 'pay_proofs_select') then
    create policy pay_proofs_select on storage.objects for select to authenticated
      using (bucket_id = 'pay-proofs' and public.pay_proof_path_ok(name, false));
  end if;
end $$;

-- ===== 6. Рабочие дни: N-й рабочий день после даты; сумма «12 345» для текстов =====
create or replace function private.pay_money(p numeric)
 returns text language sql immutable set search_path = '' as $function$
  select regexp_replace(round(coalesce(p, 0))::bigint::text, '(\d)(?=(\d{3})+$)', '\1 ', 'g');
$function$;
revoke all on function private.pay_money(numeric) from public, anon, authenticated;
create or replace function private.pay_workday_add(p_d date, p_n integer)
 returns date language plpgsql stable security definer set search_path = '' as $function$
declare d date := p_d; k integer := 0; i integer := 0;
begin
  while k < p_n and i < 90 loop d := d + 1; i := i + 1; if private.is_workday(d) then k := k + 1; end if; end loop;
  return d;
end $function$;
revoke all on function private.pay_workday_add(date, integer) from public, anon, authenticated;

-- ===== 7. Запись счёта (только функция pay служебным ключом: сумму считает /calc-core.js) =====
-- p: { user_id | null (автосчёт), kind, renew_of, months, payer: {bin, name, address, kind, company_id, registry},
--      lines: [{company_id, robot_id, kind, title, calc_key, period_from, period_to, days, days_in_month, price, calc_pct, promo_pct, promo_sum, grant_id, gift, full, sum}],
--      subtotal, discount, total, calc }
create or replace function public.pay_invoice_write(p jsonb)
 returns jsonb language plpgsql security definer set search_path = '' as $function$
declare
  v_user uuid := nullif(p ->> 'user_id', '')::uuid; v_kind text := coalesce(p ->> 'kind', 'manual'); v_today date := (now() at time zone 'Asia/Almaty')::date;
  s record; sc record; R jsonb; bk jsonb; v_seller jsonb; v_payer uuid; pj jsonb := p -> 'payer'; v_bin text; v_year integer; v_n integer; v_num text;
  v_inv uuid; v_due date; l jsonb; v_total numeric := 0; v_dup text; v_from date; v_to date; c uuid; v_months integer := coalesce((p ->> 'months')::integer, 1);
begin
  if coalesce(auth.role(), '') <> 'service_role' and current_user not in ('postgres', 'service_role', 'supabase_admin') then raise exception 'Нет доступа'; end if;
  if jsonb_typeof(p -> 'lines') <> 'array' or jsonb_array_length(p -> 'lines') = 0 then raise exception 'Отметьте роботов для оплаты'; end if;
  if v_kind not in ('manual', 'renew') then raise exception 'Вид счёта'; end if;
  if v_months not in (1, 6, 12) then raise exception 'Период — 1, 6 или 12 месяцев'; end if;
  -- права: каждая фирма счёта — с правом «Оплата» у того, кто выставляет
  if v_user is not null then
    for c in select distinct (x ->> 'company_id')::uuid from jsonb_array_elements(p -> 'lines') x loop
      if not private.user_can_pay(v_user, c) then raise exception 'Нет права оплачивать роботов этой фирмы'; end if;
    end loop;
  elsif v_kind <> 'renew' then raise exception 'Нет пользователя';
  end if;
  for l in select * from jsonb_array_elements(p -> 'lines') loop
    if l ->> 'kind' in ('sub', 'gift') and not exists (select 1 from public.company_robots where company_id = (l ->> 'company_id')::uuid and robot_id = (l ->> 'robot_id')::uuid) then
      raise exception 'Робот к фирме не подключён';
    end if;
    -- робот уже в другом неоплаченном счёте на тот же период
    if l ->> 'kind' = 'sub' then
      select i.number into v_dup from public.invoice_lines il join public.invoices i on i.id = il.invoice_id
       where il.company_id = (l ->> 'company_id')::uuid and il.robot_id = (l ->> 'robot_id')::uuid and il.kind = 'sub'
         and i.status in ('issued', 'partly') and il.period_to >= (l ->> 'period_from')::date limit 1;
      if v_dup is not null then
        raise exception 'Робот «%» фирмы «%» уже в счёте % — оплатите его или отмените', (select name from public.robots where id = (l ->> 'robot_id')::uuid),
          (select name from public.companies where id = (l ->> 'company_id')::uuid), v_dup;
      end if;
    end if;
    if coalesce((l ->> 'sum')::numeric, -1) < 0 then raise exception 'Сумма строки'; end if;
    v_total := v_total + (l ->> 'sum')::numeric;
    v_from := least(v_from, (l ->> 'period_from')::date); v_to := greatest(v_to, (l ->> 'period_to')::date);
  end loop;
  if v_total <> (p ->> 'total')::numeric or v_total <= 0 then raise exception 'Сумма счёта не сходится — обновите страницу'; end if;
  -- продавец: «Реквизиты» фирмы-продавца на сегодня (замораживаются в счёте)
  select * into s from public.pay_settings where id = 1;
  select id, name, full_name, bin, requisites into sc from public.companies where id = s.seller_company_id;
  if sc.id is null then raise exception 'Продавец не настроен — сообщите ESEP'; end if;
  R := coalesce(sc.requisites, '{}'::jsonb);
  select b into bk from jsonb_array_elements(case when jsonb_typeof(R -> 'banks') = 'array' then R -> 'banks' else '[]'::jsonb end) b
   order by (coalesce(b ->> 3, '') not in ('', 'false', '0')) desc limit 1;
  if coalesce(bk ->> 1, '') = '' or coalesce(bk ->> 2, '') = '' then raise exception 'В «Реквизитах» продавца нет ИИК или БИК — счёт не выставить, сообщите ESEP'; end if;
  v_seller := jsonb_build_object('company_id', sc.id, 'name', coalesce(nullif(sc.full_name, ''), sc.name), 'bin', sc.bin,
    'address', coalesce(nullif(R -> 'f' ->> 'addr_legal', ''), R -> 'f' ->> 'addr_fact'), 'bank', bk ->> 0, 'bik', bk ->> 1, 'iik', bk ->> 2,
    'kbe', coalesce(nullif(R -> 'f' ->> 'kbe', ''), case when substr(coalesce(sc.bin, ''), 5, 1) in ('4', '5', '6') then '17' else '19' end),
    'kaspi_link', s.kaspi_link);
  -- плательщик
  v_bin := regexp_replace(coalesce(pj ->> 'bin', ''), '\D', '', 'g');
  if v_bin !~ '^\d{12}$' then raise exception 'БИН/ИИН плательщика — 12 цифр'; end if;
  if coalesce(btrim(pj ->> 'name'), '') = '' then raise exception 'Впишите название плательщика'; end if;
  insert into public.payers(bin, name, address, kind, company_id, registry, created_by)
  values (v_bin, btrim(pj ->> 'name'), nullif(btrim(pj ->> 'address'), ''), case when substr(v_bin, 5, 1) in ('4', '5', '6') then 'UL' else 'IP' end,
          nullif(pj ->> 'company_id', '')::uuid, pj -> 'registry', v_user)
  on conflict (bin) do update set name = excluded.name, address = coalesce(excluded.address, public.payers.address),
     company_id = coalesce(excluded.company_id, public.payers.company_id), registry = coalesce(excluded.registry, public.payers.registry), updated_at = now()
  returning id into v_payer;
  -- номер: ESEP-ГГГГ-NNNNNN, с 1 каждый год
  v_year := extract(year from v_today)::integer;
  insert into private.pay_seq(year, n) values (v_year, 1) on conflict (year) do update set n = private.pay_seq.n + 1 returning n into v_n;
  v_num := 'ESEP-' || v_year || '-' || lpad(v_n::text, 6, '0');
  -- срок: обычный счёт — N рабочих дней; автосчёт — последний рабочий день до конца текущей подписки
  v_due := case when v_kind = 'renew' then greatest(v_today, private.pay_workday_le(v_from - 1)) else private.pay_workday_add(v_today, coalesce(s.due_days, 5)) end;
  insert into public.invoices(number, payer_id, payer, seller, created_by, kind, renew_of, issued_on, due_on, months, period_from, period_to,
                              subtotal, discount, total, knp, calc)
  values (v_num, v_payer, jsonb_build_object('name', btrim(pj ->> 'name'), 'bin', v_bin, 'address', nullif(btrim(pj ->> 'address'), ''),
                                             'kind', case when substr(v_bin, 5, 1) in ('4', '5', '6') then 'UL' else 'IP' end),
          v_seller, v_user, v_kind, nullif(p ->> 'renew_of', '')::uuid, v_today, v_due, v_months, v_from, v_to,
          coalesce((p ->> 'subtotal')::numeric, v_total), coalesce((p ->> 'discount')::numeric, 0), v_total, s.knp, p -> 'calc')
  returning id into v_inv;
  insert into public.invoice_lines(invoice_id, company_id, robot_id, kind, title, calc_key, period_from, period_to, days, days_in_month, price, calc_pct,
                                   promo_pct, promo_sum, grant_id, gift, full_sum, sum)
  select v_inv, (x ->> 'company_id')::uuid, nullif(x ->> 'robot_id', '')::uuid, x ->> 'kind', x ->> 'title', x ->> 'calc_key',
         nullif(x ->> 'period_from', '')::date, nullif(x ->> 'period_to', '')::date, nullif(x ->> 'days', '')::integer, nullif(x ->> 'days_in_month', '')::integer,
         coalesce((x ->> 'price')::numeric, 0), coalesce((x ->> 'calc_pct')::numeric, 0), coalesce((x ->> 'promo_pct')::integer, 0), coalesce((x ->> 'promo_sum')::numeric, 0),
         nullif(x ->> 'grant_id', '')::uuid, coalesce((x ->> 'gift')::boolean, false), coalesce((x ->> 'full')::numeric, 0), (x ->> 'sum')::numeric
    from jsonb_array_elements(p -> 'lines') x;
  insert into public.pay_log(user_id, action, company_id, before, after)
  select v_user, case when v_kind = 'renew' then 'invoice_renew' else 'invoice_create' end, c2, null,
         jsonb_build_object('invoice', v_num, 'total', v_total, 'months', v_months)
    from (select distinct (x ->> 'company_id')::uuid as c2 from jsonb_array_elements(p -> 'lines') x) q;
  return jsonb_build_object('id', v_inv, 'number', v_num, 'total', v_total, 'due_on', v_due);
end $function$;
revoke all on function public.pay_invoice_write(jsonb) from public, anon, authenticated;
grant execute on function public.pay_invoice_write(jsonb) to service_role;

-- ===== 8. Клиент: «Оплата» (#pay) =====
-- подключения фирм пользователя с правом «Оплата»: что можно оплатить
create or replace function public.my_pay_rows()
 returns jsonb language plpgsql stable security definer set search_path = '' as $function$
begin
  return coalesce((select jsonb_agg(jsonb_build_object(
      'company_id', cr.company_id, 'firm', co.name, 'bin', co.bin, 'robot_id', cr.robot_id, 'robot', rb.name, 'code', rb.code,
      'calc_key', rb.calc_key, 'calc_tier', cr.calc_tier, 'one_c', coalesce(rb.needs_cloud_1c, false) and not coalesce(rb.gift_1c, false), 'gift_1c', coalesce(rb.gift_1c, false),
      'status', cr.status, 'enabled', cr.enabled, 'is_trial', cr.is_trial, 'trial_until', cr.trial_until, 'gift', cr.gift,
      'paid_until', cr.paid_until, 'pay_by', private.pay_workday_le(cr.paid_until), 'paid_off_at', cr.paid_off_at, 'autorenew', cr.autorenew,
      'open_invoice', (select i.number from public.invoice_lines il join public.invoices i on i.id = il.invoice_id
                        where il.company_id = cr.company_id and il.robot_id = cr.robot_id and il.kind = 'sub' and i.status in ('issued', 'partly')
                        order by i.created_at desc limit 1))
      order by co.name, rb.sort_order)
    from public.company_robots cr
    join public.companies co on co.id = cr.company_id and co.archived_at is null
    join public.robots rb on rb.id = cr.robot_id
   where public.firm_can(cr.company_id, 'pay')), '[]'::jsonb);
end $function$;
revoke all on function public.my_pay_rows() from public, anon;
grant execute on function public.my_pay_rows() to authenticated, service_role;

create or replace function public.pay_autorenew_set(p_company uuid, p_robot uuid, p_on boolean)
 returns integer language plpgsql security definer set search_path = '' as $function$
declare n integer;
begin
  if not public.firm_can(p_company, 'pay') then raise exception 'Нет права оплачивать роботов этой фирмы'; end if;
  update public.company_robots set autorenew = coalesce(p_on, true)
   where company_id = p_company and (p_robot is null or robot_id = p_robot) and autorenew is distinct from coalesce(p_on, true);
  get diagnostics n = row_count;
  if n > 0 then perform private.pay_log('autorenew', p_company, p_robot, null, jsonb_build_object('autorenew', coalesce(p_on, true))); end if;
  return n;
end $function$;
revoke all on function public.pay_autorenew_set(uuid, uuid, boolean) from public, anon;
grant execute on function public.pay_autorenew_set(uuid, uuid, boolean) to authenticated, service_role;

-- счета, которые видит пользователь (администратор — все)
create or replace function public.my_invoices()
 returns jsonb language plpgsql stable security definer set search_path = '' as $function$
begin
  return coalesce((select jsonb_agg(jsonb_build_object('id', i.id, 'number', i.number, 'kind', i.kind, 'status', i.status, 'issued_on', i.issued_on, 'due_on', i.due_on,
      'period_from', i.period_from, 'period_to', i.period_to, 'months', i.months, 'total', i.total, 'paid_sum', i.paid_sum,
      'payer_name', i.payer ->> 'name', 'payer_bin', i.payer ->> 'bin',
      'firms', (select jsonb_agg(distinct co.name) from public.invoice_lines l join public.companies co on co.id = l.company_id where l.invoice_id = i.id),
      'proofs', (select count(*) from public.payment_proofs pp where pp.invoice_id = i.id),
      'proof_new', (select count(*) from public.payment_proofs pp where pp.invoice_id = i.id and pp.status = 'new'))
      order by i.created_at desc)
    from public.invoices i
   where exists (select 1 from public.invoice_lines l where l.invoice_id = i.id and public.firm_can(l.company_id, 'pay'))), '[]'::jsonb);
end $function$;
revoke all on function public.my_invoices() from public, anon;
grant execute on function public.my_invoices() to authenticated, service_role;

-- один счёт целиком (для окна, PDF и «Управления»)
create or replace function public.pay_invoice_get(p_id uuid)
 returns jsonb language plpgsql stable security definer set search_path = '' as $function$
declare i public.invoices; s record;
begin
  if not public.pay_inv_visible(p_id) then raise exception 'Счёт не найден или нет доступа'; end if;
  select * into i from public.invoices where id = p_id;
  select kaspi_qr, kaspi_link into s from public.pay_settings where id = 1;
  return to_jsonb(i) - 'onec_sale_key' - 'onec_sale_at' - 'created_by' - 'cancelled_by'
    || jsonb_build_object('kaspi_qr', s.kaspi_qr, 'kaspi_link', s.kaspi_link,
       'lines', (select jsonb_agg(jsonb_build_object('company_id', l.company_id, 'firm', co.name, 'firm_bin', co.bin, 'robot_id', l.robot_id, 'kind', l.kind,
                  'title', l.title, 'period_from', l.period_from, 'period_to', l.period_to, 'days', l.days, 'days_in_month', l.days_in_month,
                  'price', l.price, 'calc_pct', l.calc_pct, 'promo_pct', l.promo_pct, 'promo_sum', l.promo_sum, 'gift', l.gift, 'full', l.full_sum, 'sum', l.sum) order by co.name, l.id)
                 from public.invoice_lines l join public.companies co on co.id = l.company_id where l.invoice_id = p_id),
       'proofs', coalesce((select jsonb_agg(jsonb_build_object('id', pp.id, 'path', pp.path, 'file_name', pp.file_name, 'size', pp.size, 'at', pp.uploaded_at,
                  'status', pp.status, 'note', pp.note) order by pp.uploaded_at) from public.payment_proofs pp where pp.invoice_id = p_id), '[]'::jsonb),
       'can_pay', exists (select 1 from public.invoice_lines l where l.invoice_id = p_id and public.firm_can(l.company_id, 'pay')));
end $function$;
revoke all on function public.pay_invoice_get(uuid) from public, anon;
grant execute on function public.pay_invoice_get(uuid) to authenticated, service_role;

create or replace function public.pay_invoice_cancel(p_id uuid)
 returns void language plpgsql security definer set search_path = '' as $function$
declare i public.invoices;
begin
  select * into i from public.invoices where id = p_id for update;
  if i.id is null or not (private.is_admin() or exists (select 1 from public.invoice_lines l where l.invoice_id = p_id and public.firm_can(l.company_id, 'pay'))) then
    raise exception 'Счёт не найден или нет доступа';
  end if;
  if i.status not in ('issued', 'expired') or i.paid_sum > 0 then raise exception 'Отменить можно только неоплаченный счёт'; end if;
  update public.invoices set status = 'cancelled', cancelled_at = now(), cancelled_by = auth.uid() where id = p_id;
  insert into public.pay_log(user_id, action, company_id, after)
  select auth.uid(), 'invoice_cancel', c, jsonb_build_object('invoice', i.number) from (select distinct company_id as c from public.invoice_lines where invoice_id = p_id) q;
end $function$;
revoke all on function public.pay_invoice_cancel(uuid) from public, anon;
grant execute on function public.pay_invoice_cancel(uuid) to authenticated, service_role;

-- служебное сообщение администраторам в Telegram — через tg-send {admin_text} (_shared/tg_admin.ts: без названий фирм и людей, выключатель tg_admin)
create or replace function private.pay_tg_admin(p_text text)
 returns void language plpgsql security definer set search_path = '' as $function$
declare v_key text; v_url text;
begin
  select v into v_key from private.settings where k = 'server_robot_key';
  select nullif(v, '') into v_url from private.settings where k = 'functions_url';
  if v_key is null or v_url is null then return; end if;
  perform net.http_post(url := v_url || '/tg-send',
    headers := jsonb_build_object('Content-Type', 'application/json', 'x-server-key', v_key),
    body := jsonb_build_object('admin_text', p_text, 'link', 'admin/pay'), timeout_milliseconds := 5000);
exception when others then
  return;   -- Telegram не должен мешать записи
end $function$;
revoke all on function private.pay_tg_admin(text) from public, anon, authenticated;

-- «Прикрепить платёжку»: файл уже в бакете pay-proofs (политика pay_proofs_insert), здесь — запись, задача и Telegram администраторам
create or replace function public.pay_proof_add(p_invoice uuid, p_path text, p_name text, p_size integer, p_mime text)
 returns uuid language plpgsql security definer set search_path = '' as $function$
declare i public.invoices; v_id uuid; a record; kid uuid; n_firms integer;
begin
  select * into i from public.invoices where id = p_invoice;
  if i.id is null or not exists (select 1 from public.invoice_lines l where l.invoice_id = p_invoice and public.firm_can(l.company_id, 'pay')) then
    raise exception 'Счёт не найден или нет доступа';
  end if;
  if i.status not in ('issued', 'partly', 'expired') then raise exception 'Счёт уже оплачен или отменён'; end if;
  if split_part(coalesce(p_path, ''), '/', 1) <> p_invoice::text then raise exception 'Файл не от этого счёта'; end if;
  if coalesce(p_size, 0) <= 0 or p_size > 5242880 then raise exception 'Файл — до 5 МБ'; end if;
  if p_mime not in ('application/pdf', 'image/jpeg', 'image/png') then raise exception 'Платёжка — PDF, JPG или PNG'; end if;
  if not exists (select 1 from storage.objects where bucket_id = 'pay-proofs' and name = p_path) then raise exception 'Файл не загрузился — попробуйте ещё раз'; end if;
  insert into public.payment_proofs(invoice_id, path, file_name, size, mime, uploaded_by)
  values (p_invoice, p_path, left(coalesce(nullif(btrim(p_name), ''), 'платёжка'), 200), p_size, p_mime, auth.uid())
  on conflict (path) do nothing returning id into v_id;
  if v_id is null then select id into v_id from public.payment_proofs where path = p_path; return v_id; end if;
  select count(distinct company_id) into n_firms from public.invoice_lines where invoice_id = p_invoice;
  insert into public.pay_log(user_id, action, company_id, after)
  select auth.uid(), 'proof_upload', c, jsonb_build_object('invoice', i.number) from (select distinct company_id as c from public.invoice_lines where invoice_id = p_invoice) q;
  -- задача администраторам: без названия фирмы в заголовке; ссылка на «Управление → Оплаты»
  for a in select user_id from public.platform_admins loop
    kid := null;
    insert into public.user_tasks(title, body, created_by, assignee_id, due_date, need_review, auto_key)
    values ('Платёжка по счёту ' || i.number,
            'Клиент прикрепил платёжку по счёту ' || i.number || ' на ' || private.pay_money(i.total) || ' ₸ (фирм: ' || n_firms || '). '
              || 'Проверьте поступление и подтвердите оплату — [«Управление → Оплаты»](#admin/pay) → «Ждут подтверждения».',
            a.user_id, a.user_id, (now() at time zone 'Asia/Almaty')::date, false, 'pay:proof:' || v_id || ':' || a.user_id)
    on conflict (auto_key) where auto_key is not null do nothing returning id into kid;
  end loop;
  perform private.pay_tg_admin('Платёжка по счёту ' || i.number || ' (фирм: ' || n_firms || ') — Управление → Оплаты → «Ждут подтверждения».');
  return v_id;
end $function$;
revoke all on function public.pay_proof_add(uuid, text, text, integer, text) from public, anon;
grant execute on function public.pay_proof_add(uuid, text, text, integer, text) to authenticated, service_role;

-- ===== 9. Управление → «Оплаты»: счета, подтверждение, отказ =====
create or replace function public.admin_invoices(p_scope text default 'wait')
 returns jsonb language plpgsql stable security definer set search_path = '' as $function$
begin
  if not private.is_admin() then raise exception 'Только для администратора ESEP'; end if;
  return coalesce((select jsonb_agg(jsonb_build_object('id', i.id, 'number', i.number, 'kind', i.kind, 'status', i.status, 'issued_on', i.issued_on, 'due_on', i.due_on,
      'period_from', i.period_from, 'period_to', i.period_to, 'months', i.months, 'total', i.total, 'paid_sum', i.paid_sum, 'paid_at', i.paid_at,
      'payer_name', i.payer ->> 'name', 'payer_bin', i.payer ->> 'bin', 'who', p.full_name,
      'firms', (select jsonb_agg(distinct co.name) from public.invoice_lines l join public.companies co on co.id = l.company_id where l.invoice_id = i.id),
      'proofs', coalesce((select jsonb_agg(jsonb_build_object('id', pp.id, 'path', pp.path, 'file_name', pp.file_name, 'size', pp.size, 'at', pp.uploaded_at, 'status', pp.status, 'note', pp.note)
                 order by pp.uploaded_at) from public.payment_proofs pp where pp.invoice_id = i.id), '[]'::jsonb))
      order by (exists (select 1 from public.payment_proofs pp where pp.invoice_id = i.id and pp.status = 'new')) desc, i.created_at desc)
    from public.invoices i left join public.profiles p on p.id = i.created_by
   where case when p_scope = 'all' then true else i.status in ('issued', 'partly', 'expired') end
   limit 1000), '[]'::jsonb);
end $function$;
revoke all on function public.admin_invoices(text) from public, anon;
grant execute on function public.admin_invoices(text) to authenticated, service_role;

-- «Оплата пришла» — одно место (идемпотентно): платёж + разнесение; счёт закрыт полностью → «Оплачено до» = конец периода строки,
-- роботы включаются, пробный — «Сделать платным» (admin_trial_make_paid, вызов), скидка по акции использована, сообщение фирме.
-- Недоплата → «Оплачен частично», роботы не включаются, фирме — сколько доплатить.
create or replace function public.admin_pay_confirm(p_invoice uuid, p_amount numeric, p_paid_at date, p_note text default null)
 returns jsonb language plpgsql security definer set search_path = '' as $function$
declare i public.invoices; v_pay uuid; v_alloc numeric; v_paid numeric; v_left numeric; f record; a record; kid uuid; v_names text; v_until date; v_wait text;
begin
  if not private.is_admin() then raise exception 'Только для администратора ESEP'; end if;
  select * into i from public.invoices where id = p_invoice for update;
  if i.id is null then raise exception 'Счёт не найден'; end if;
  if i.status = 'paid' then raise exception 'Счёт % уже оплачен', i.number; end if;
  if i.status = 'cancelled' then raise exception 'Счёт % отменён', i.number; end if;
  if p_amount is null or p_amount <= 0 then raise exception 'Сумма оплаты'; end if;
  if p_paid_at is null or p_paid_at > (now() at time zone 'Asia/Almaty')::date + 1 then raise exception 'Дата оплаты'; end if;
  v_alloc := least(p_amount, i.total - i.paid_sum);
  insert into public.payments(source, amount, paid_at, payer_bin, payer_name, purpose, ref, status, note, matched_by, matched_at)
  values ('manual', p_amount, p_paid_at, i.payer ->> 'bin', i.payer ->> 'name', 'Оплата по счёту ' || i.number,
          'manual:' || i.id || ':' || gen_random_uuid(), 'matched', nullif(btrim(p_note), ''), auth.uid(), now())
  returning id into v_pay;
  insert into public.payment_alloc(payment_id, invoice_id, amount) values (v_pay, i.id, v_alloc);
  v_paid := i.paid_sum + v_alloc; v_left := i.total - v_paid;
  update public.payment_proofs set status = 'accepted', reviewed_by = auth.uid(), reviewed_at = now() where invoice_id = i.id and status = 'new';
  if v_left > 0 then
    update public.invoices set paid_sum = v_paid, status = 'partly' where id = i.id;
    for f in select distinct company_id from public.invoice_lines where invoice_id = i.id loop
      insert into public.events(company_id, title, body, severity, status, details)
      values (f.company_id, 'Счёт ' || i.number || ' оплачен частично',
              'По счёту ' || i.number || ' оплачено ' || private.pay_money(v_paid) || ' из ' || private.pay_money(i.total) || ' ₸. '
                || 'Доплатите ' || private.pay_money(v_left) || ' ₸ — роботы включатся после полной оплаты. Счёт — в разделе «Оплата».',
              'warning', 'new', jsonb_build_object('kind', 'pay_sub', 'step', 'partly', 'invoice', i.number));
    end loop;
    perform private.pay_log('confirm', null, null, jsonb_build_object('paid_sum', i.paid_sum), jsonb_build_object('invoice', i.number, 'amount', p_amount, 'paid_sum', v_paid, 'left', v_left));
    return jsonb_build_object('status', 'partly', 'paid_sum', v_paid, 'left', v_left);
  end if;
  update public.invoices set paid_sum = v_paid, status = 'paid', paid_at = now() where id = i.id;
  -- пробный по фирмам счёта — платный (та же логика, что кнопка «Сделать платным»)
  for f in select distinct l.company_id from public.invoice_lines l
            where l.invoice_id = i.id and (exists (select 1 from public.robot_trials t where t.company_id = l.company_id and t.paid_at is null)
                                          or exists (select 1 from public.company_robots cr where cr.company_id = l.company_id and cr.is_trial)) loop
    perform public.admin_trial_make_paid(f.company_id);
  end loop;
  -- «Оплачено до» = конец оплаченного периода строки; настроенные роботы работают, ненастроенные ждут настройки
  -- у робота может быть несколько строк (неполный месяц + следующий) — берём конец последнего оплаченного месяца
  update public.company_robots cr set paid_until = greatest(coalesce(cr.paid_until, l.until), l.until),
         enabled = case when cr.status = 'active' then true else cr.enabled end,
         paid_off_at = null, paid_warned7_at = null, paid_warned1_at = null
    from (select company_id, robot_id, max(period_to) as until from public.invoice_lines
           where invoice_id = i.id and kind in ('sub', 'gift') group by company_id, robot_id) l
   where cr.company_id = l.company_id and cr.robot_id = l.robot_id and not cr.gift;
  update public.promotion_grants g set used_invoice_id = i.id, used_at = now()
   where g.used_at is null and g.id in (select grant_id from public.invoice_lines where invoice_id = i.id and grant_id is not null);
  for f in select l.company_id, co.name as firm, max(l.period_to) as until,
                  (select string_agg(rb2.name, ', ' order by rb2.sort_order) from public.robots rb2 where rb2.id in (select l2.robot_id from public.invoice_lines l2 where l2.invoice_id = i.id and l2.company_id = l.company_id and l2.kind = 'sub')) as names
             from public.invoice_lines l join public.companies co on co.id = l.company_id where l.invoice_id = i.id group by l.company_id, co.name loop
    select string_agg(rb.name, ', ' order by rb.sort_order) into v_wait
      from public.invoice_lines l join public.company_robots cr on cr.company_id = l.company_id and cr.robot_id = l.robot_id
      join public.robots rb on rb.id = l.robot_id
     where l.invoice_id = i.id and l.company_id = f.company_id and l.kind = 'sub' and cr.status <> 'active' and l.period_to = (select max(l3.period_to) from public.invoice_lines l3 where l3.invoice_id = i.id and l3.company_id = l.company_id and l3.robot_id = l.robot_id);
    insert into public.events(company_id, title, body, severity, status, details)
    values (f.company_id, 'Оплата по счёту ' || i.number || ' получена',
            'Оплата по счёту ' || i.number || ' получена. Роботы фирмы «' || f.firm || '» оплачены до ' || to_char(f.until, 'DD.MM.YYYY')
              || coalesce(': ' || f.names, '') || '.' || coalesce(' Ждут настройки ESEP: ' || v_wait || ' — заработают после настройки.', '')
              || ' Дата — во вкладке «Роботы и отчёты».',
            'info', 'new', jsonb_build_object('kind', 'pay_sub', 'step', 'paid', 'invoice', i.number, 'paid_until', f.until));
    if v_wait is not null then
      for a in select user_id from public.platform_admins loop
        kid := null;
        insert into public.user_tasks(title, body, created_by, assignee_id, due_date, need_review, auto_key)
        values ('Оплачено, ждёт настройки: ' || f.firm,
                'Счёт ' || i.number || ' оплачен. Роботы фирмы «' || f.firm || '» ждут настройки: ' || v_wait || '. Настройте и поставьте «Готов к работе».',
                a.user_id, a.user_id, (now() at time zone 'Asia/Almaty')::date, false, 'pay:setup:' || i.id || ':' || f.company_id || ':' || a.user_id)
        on conflict (auto_key) where auto_key is not null do nothing returning id into kid;
        if kid is not null then insert into public.user_task_firms(task_id, company_id) values (kid, f.company_id); end if;
      end loop;
    end if;
    perform private.pay_log('robot_on', f.company_id, null, null, jsonb_build_object('invoice', i.number, 'paid_until', f.until));
  end loop;
  perform private.pay_log('confirm', null, null, jsonb_build_object('paid_sum', i.paid_sum), jsonb_build_object('invoice', i.number, 'amount', p_amount, 'paid_sum', v_paid, 'over', greatest(0, p_amount - v_alloc)));
  return jsonb_build_object('status', 'paid', 'paid_sum', v_paid, 'over', greatest(0, p_amount - v_alloc));
end $function$;
revoke all on function public.admin_pay_confirm(uuid, numeric, date, text) from public, anon;
grant execute on function public.admin_pay_confirm(uuid, numeric, date, text) to authenticated, service_role;

create or replace function public.admin_pay_reject(p_proof uuid, p_note text)
 returns void language plpgsql security definer set search_path = '' as $function$
declare pp public.payment_proofs; i public.invoices; f record;
begin
  if not private.is_admin() then raise exception 'Только для администратора ESEP'; end if;
  if coalesce(btrim(p_note), '') = '' then raise exception 'Напишите причину — её увидит клиент'; end if;
  select * into pp from public.payment_proofs where id = p_proof for update;
  if pp.id is null then raise exception 'Платёжка не найдена'; end if;
  if pp.status <> 'new' then raise exception 'Платёжка уже разобрана'; end if;
  select * into i from public.invoices where id = pp.invoice_id;
  update public.payment_proofs set status = 'rejected', note = btrim(p_note), reviewed_by = auth.uid(), reviewed_at = now() where id = p_proof;
  for f in select distinct company_id from public.invoice_lines where invoice_id = i.id loop
    insert into public.events(company_id, title, body, severity, status, details)
    values (f.company_id, 'Платёжка по счёту ' || i.number || ' не подтверждена',
            'Платёжка по счёту ' || i.number || ' не подтверждена: ' || btrim(p_note) || '. Проверьте оплату и прикрепите платёжку заново — раздел «Оплата».',
            'warning', 'new', jsonb_build_object('kind', 'pay_sub', 'step', 'reject', 'invoice', i.number));
  end loop;
  perform private.pay_log('reject', null, null, null, jsonb_build_object('invoice', i.number, 'note', btrim(p_note)));
end $function$;
revoke all on function public.admin_pay_reject(uuid, text) from public, anon;
grant execute on function public.admin_pay_reject(uuid, text) to authenticated, service_role;

-- ===== 10. Автопродление: какие счета выставить (функция pay, служебный ключ) =====
-- Подписка по оплаченному счёту, у которой наступил день первого напоминания (E − remind_days, рабочий): новый счёт тому же плательщику
-- на те же фирмы и роботов (кроме «Не продлевать» и отключённых), на столько же месяцев. Повторно не выставляется (есть счёт на E + 1).
create or replace function public.pay_renew_due(p_today date default null)
 returns jsonb language plpgsql stable security definer set search_path = '' as $function$
declare v_today date := coalesce(p_today, (now() at time zone 'Asia/Almaty')::date); v_days integer;
begin
  if coalesce(auth.role(), '') <> 'service_role' and current_user not in ('postgres', 'service_role', 'supabase_admin') then raise exception 'Нет доступа'; end if;
  select coalesce(remind_days, 7) into v_days from public.pay_settings where id = 1;
  return coalesce((select jsonb_agg(jsonb_build_object('renew_of', q.invoice_id, 'payer', q.payer, 'payer_id', q.payer_id, 'months', q.months, 'lines', q.lines))
    from (select i.id as invoice_id, i.payer, i.payer_id, i.months,
                 jsonb_agg(jsonb_build_object('company_id', cr.company_id, 'robot_id', cr.robot_id, 'start', cr.paid_until + 1, 'gift', cr.gift)) as lines
            from public.company_robots cr
            join public.companies co on co.id = cr.company_id and co.archived_at is null
            join lateral (select il.invoice_id from public.invoice_lines il join public.invoices ii on ii.id = il.invoice_id and ii.status = 'paid'
                           where il.company_id = cr.company_id and il.robot_id = cr.robot_id and il.kind = 'sub' and il.period_to = cr.paid_until
                           order by ii.paid_at desc limit 1) last on true
            join public.invoices i on i.id = last.invoice_id
           where cr.autorenew and cr.enabled and not cr.gift and cr.paid_until is not null and cr.paid_until >= v_today
             and v_today >= private.pay_workday_le(cr.paid_until - v_days)
             and not exists (select 1 from public.invoice_lines nl join public.invoices ni on ni.id = nl.invoice_id
                              where nl.company_id = cr.company_id and nl.robot_id = cr.robot_id and nl.kind = 'sub'
                                and ni.status <> 'cancelled' and nl.period_to > cr.paid_until)
           group by i.id, i.payer, i.payer_id, i.months) q), '[]'::jsonb);
end $function$;
revoke all on function public.pay_renew_due(date) from public, anon, authenticated;
grant execute on function public.pay_renew_due(date) to service_role;

create or replace function private.pay_renew_kick()
 returns void language plpgsql security definer set search_path = '' as $function$
declare v_key text; v_url text;
begin
  select v into v_key from private.settings where k = 'server_robot_key';
  select nullif(v, '') into v_url from private.settings where k = 'functions_url';
  if v_key is null or v_url is null then return; end if;
  perform net.http_post(url := v_url || '/pay',
    headers := jsonb_build_object('Content-Type', 'application/json', 'x-server-key', v_key),
    body := jsonb_build_object('renew', true), timeout_milliseconds := 60000);
end $function$;
revoke all on function private.pay_renew_kick() from public, anon, authenticated;

do $$ begin
  if exists (select 1 from cron.job where jobname = 'pay-renew') then perform cron.unschedule('pay-renew'); end if;
  perform cron.schedule('pay-renew', '55 3 * * *', 'select private.pay_renew_kick()');   -- 03:55 UTC = 08:55 Алматы, до pay-daily (09:10): напоминание уже со счётом
end $$;

-- ===== 11. Ежедневная проверка (из 20261204_oplata_1.sql) + счёт продления в напоминании, просроченные счета =====
create or replace function private.pay_tick(p_today date default null)
 returns integer language plpgsql security definer set search_path = '' as $function$
declare s record; g record; a record; kid uuid; n integer := 0; v_today date; d_pay date; r1 date; r7 date; wk text; e_txt text; d_txt text; lead text; inv text; inv_txt text;
begin
  v_today := coalesce(p_today, (now() at time zone 'Asia/Almaty')::date);
  select * into s from public.pay_settings where id = 1;
  -- просроченные счета: обычный — после «оплатить до», автосчёт — после конца текущей подписки (начала своего периода)
  update public.invoices set status = 'expired'
   where status = 'issued' and ((kind = 'manual' and due_on < v_today) or (kind = 'renew' and period_from <= v_today and due_on < v_today));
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
    -- счёт на продление (автосчёт или выставленный клиентом), если есть
    select i.number into inv from public.invoice_lines il join public.invoices i on i.id = il.invoice_id
     where il.company_id = g.company_id and il.kind = 'sub' and il.period_from = g.e + 1 and i.status in ('issued', 'partly') order by i.created_at desc limit 1;
    inv_txt := case when inv is not null then ' Счёт ' || inv || ' на продление выставлен — раздел «Оплата».' else ' Оплатить — раздел «Оплата».' end;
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
                || wk || lead || inv_txt,
              'warning', 'new', jsonb_build_object('kind', 'pay_sub', 'step', 'remind1', 'paid_until', g.e, 'pay_by', d_pay, 'invoice', inv));
      update public.company_robots set paid_warned1_at = now(), paid_warned7_at = coalesce(paid_warned7_at, now())
       where company_id = g.company_id and paid_until = g.e and enabled and not gift and paid_warned1_at is null;
      perform private.pay_log('remind1', g.company_id, null, null, jsonb_build_object('paid_until', g.e, 'pay_by', d_pay, 'day', v_today, 'invoice', inv));
      n := n + 1;
    elsif g.need7 and v_today >= r7 and v_today < r1 then
      insert into public.events(company_id, title, body, severity, status, details)
      values (g.company_id, 'Подписка на роботов до ' || e_txt || ' — оплатите до ' || d_txt,
              'Подписка на роботов по фирме «' || g.firm || '» оплачена до ' || e_txt || ': ' || g.robots || '. '
                || 'Чтобы роботы работали дальше, оплатите продление до ' || d_txt || ' (последний рабочий день).' || wk || lead || inv_txt,
              'warning', 'new', jsonb_build_object('kind', 'pay_sub', 'step', 'remind7', 'paid_until', g.e, 'pay_by', d_pay, 'invoice', inv));
      update public.company_robots set paid_warned7_at = now()
       where company_id = g.company_id and paid_until = g.e and enabled and not gift and paid_warned7_at is null;
      perform private.pay_log('remind7', g.company_id, null, null, jsonb_build_object('paid_until', g.e, 'pay_by', d_pay, 'day', v_today, 'invoice', inv));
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
                || 'Их отчёты сохранены в «Сообщениях». Роботы включатся сразу после оплаты — раздел «Оплата».',
              'warning', 'new', jsonb_build_object('kind', 'pay_sub', 'step', 'off', 'paid_until', g.e));
      perform private.pay_log('robot_off', g.company_id, null, null, jsonb_build_object('paid_until', g.e, 'day', v_today, 'robots', g.robots));
      for a in select user_id from public.platform_admins loop
        kid := null;
        insert into public.user_tasks(title, body, created_by, assignee_id, due_date, need_review, auto_key)
        values ('Подписка закончилась: ' || g.firm,
                'Подписка на роботов закончилась ' || e_txt || ', роботы на паузе: ' || g.robots || '. Фирма «' || g.firm || '», БИН ' || coalesce(g.bin, '—') || '. '
                  || 'Связаться с клиентом. После оплаты подтвердите её — [«Управление → Оплаты»](#admin/pay) → «Ждут подтверждения» (или поставьте новую дату в «Подписках»); роботы включатся сами.',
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

-- Журнал «Управления» понимает новые действия (admin_pay_log из этапа 1 отдаёт action и after как есть — кабинет подписывает их сам).

-- Проверка после применения (esep-test):
--   select code, calc_key from public.robots order by sort_order;
--   select public.role_can('manager', 'pay'), public.role_can('operator_1c', 'pay');            -- true, true
--   select id, public, file_size_limit, allowed_mime_types from storage.buckets where id = 'pay-proofs';
--   select jobname, schedule from cron.job where jobname in ('pay-daily', 'pay-renew');
--   select private.pay_workday_add('2026-12-14', 5);                                            -- 2026-12-22 (16.12 и 17.12 — праздники, если есть в days_off)
