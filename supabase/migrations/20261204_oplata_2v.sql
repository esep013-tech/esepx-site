-- 04.12.2026 — оплата, этап 2в: объём по предоплате и контроль в момент загрузки (ответ Жанны 21, карточка docs/tasks/2026-12-04-oplata.md).
-- Применять после 20261204_oplata_2e.sql. Идемпотентно. Одинаково в esep-test и esep-cabinet.
-- «Разноска выписок» (строки выписки), «Счета от поставщиков» (счета), «Акты сверки» (акты) — подписки фирмы со ступенью из «Калькулятора»:
--   pay_volume_subs — выбранная ступень и «Оплачено до»; строки счёта kind = 'vol' (подписка) и 'vol_up' (доплата до ступени выше, счёт kind = 'upgrade');
--   pay_volume — счётчик по фирме, функции и месяцу + оплаченная ступень месяца (ступени и цены заморожены из счёта);
--   public.pay_volume_take — служебный: проверка остатка и резерв ДО записи в 1С (функции bank-write, inv-1c, akt-1c через _shared/pay_volume.ts), возврат резерва при неудаче;
--   pay_settings.pay_volume_on (по умолчанию выключен): выключен — загрузки не останавливаются, счётчик всё равно считает;
--   private.pay_volume_close — 1-го числа: факт меньше оплаченной ступени → разница (не ниже первой ступени) на лицевой счёт плательщика (refund_diff).
-- Kaspi → 1С: число заказов в базу не приходит — контроль не делается (что нужно — в карточке).

-- ===== 1. Выключатель =====
alter table public.pay_settings add column if not exists pay_volume_on boolean not null default false;

create or replace function public.admin_pay_settings()
 returns jsonb language plpgsql stable security definer set search_path = '' as $function$
begin
  if not private.is_admin() then raise exception 'Только для администратора ESEP'; end if;
  return (select jsonb_build_object('seller_company_id', s.seller_company_id, 'auto_off', s.auto_off, 'remind_days', s.remind_days,
                                    'kaspi_qr', s.kaspi_qr, 'kaspi_link', s.kaspi_link, 'knp', s.knp, 'due_days', s.due_days, 'short_days', s.short_days,
                                    'pay_volume_on', s.pay_volume_on, 'updated_at', s.updated_at, 'who', p.full_name)
            from public.pay_settings s left join public.profiles p on p.id = s.updated_by where s.id = 1);
end $function$;
revoke all on function public.admin_pay_settings() from public, anon;
grant execute on function public.admin_pay_settings() to authenticated, service_role;

-- тело из 20261204_oplata_2.sql + pay_volume_on
create or replace function public.admin_pay_settings_save(p jsonb)
 returns jsonb language plpgsql security definer set search_path = '' as $function$
declare s public.pay_settings; v_seller uuid; v_off boolean; v_days integer; v_qr text; v_link text; v_knp text; v_due integer; v_short integer; v_vol boolean; b jsonb := '{}'::jsonb; a jsonb := '{}'::jsonb;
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
  v_vol := case when p ? 'pay_volume_on' then coalesce((p ->> 'pay_volume_on')::boolean, false) else s.pay_volume_on end;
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
  if v_vol is distinct from s.pay_volume_on then b := b || jsonb_build_object('pay_volume_on', s.pay_volume_on); a := a || jsonb_build_object('pay_volume_on', v_vol); end if;
  if a = '{}'::jsonb then return public.admin_pay_settings(); end if;
  update public.pay_settings set seller_company_id = v_seller, auto_off = v_off, remind_days = v_days, kaspi_qr = v_qr, kaspi_link = v_link,
         knp = v_knp, due_days = v_due, short_days = v_short, pay_volume_on = v_vol, updated_at = now(), updated_by = auth.uid() where id = 1;
  perform private.pay_log('settings_edit', null, null, b, a);
  return public.admin_pay_settings();
end $function$;
revoke all on function public.admin_pay_settings_save(jsonb) from public, anon;
grant execute on function public.admin_pay_settings_save(jsonb) to authenticated, service_role;

-- ===== 2. Подписки на объём, счётчик, строки счёта =====
create or replace function private.pay_fn_name(p_fn text)
 returns text language sql immutable set search_path = '' as $function$
  select case p_fn when 'vyp' then 'Разноска выписок' when 'inv' then 'Счета от поставщиков' when 'akt' then 'Акты сверки' when 'kas' then 'Kaspi → 1С' else p_fn end;
$function$;
revoke all on function private.pay_fn_name(text) from public, anon, authenticated;

create or replace function private.pay_month_name(p_d date)
 returns text language sql immutable set search_path = '' as $function$
  select (array['январь', 'февраль', 'март', 'апрель', 'май', 'июнь', 'июль', 'август', 'сентябрь', 'октябрь', 'ноябрь', 'декабрь'])[extract(month from p_d)::integer] || ' ' || extract(year from p_d)::integer;
$function$;
revoke all on function private.pay_month_name(date) from public, anon, authenticated;

-- выбранная ступень (для следующего счёта) и «Оплачено до» по фирме и функции
create table if not exists public.pay_volume_subs (
  company_id uuid not null references public.companies(id) on delete cascade,
  fn text not null check (fn in ('vyp', 'inv', 'akt')),
  tier smallint not null default 0 check (tier between 0 and 9),
  paid_until date,
  updated_at timestamptz not null default now(),
  primary key (company_id, fn)
);
-- счётчик месяца и оплаченная ступень месяца (ступени, цены, доля месяца и скидка — из оплаченной строки счёта)
create table if not exists public.pay_volume (
  company_id uuid not null references public.companies(id) on delete cascade,
  fn text not null check (fn in ('vyp', 'inv', 'akt', 'kas')),
  month date not null check (extract(day from month) = 1),
  used integer not null default 0 check (used >= 0),
  paid_tier smallint,                   -- пусто — месяц не оплачен
  paid_limit integer,                   -- граница оплаченной ступени; пусто при оплаченной ступени — без ограничения
  tiers jsonb,                          -- [{n, lim, p}] — ступени и цены «Калькулятора» на момент счёта
  share numeric(6, 4),                  -- доля месяца, за которую заплачено (неполный первый месяц)
  pct numeric(5, 2),                    -- скидка «Калькулятора» в строке (предоплата, объём)
  invoice_id uuid references public.invoices(id) on delete set null,   -- счёт, которым оплачен месяц: его плательщику — возврат разницы
  refund_sum numeric(14, 2),
  refund_at timestamptz,                -- месяц закрыт (возврат разницы посчитан)
  updated_at timestamptz not null default now(),
  primary key (company_id, fn, month)
);
-- что уже посчитано (акт сверки: тот же контрагент и период — один раз в месяц)
create table if not exists public.pay_volume_keys (
  company_id uuid not null, fn text not null, month date not null, key text not null, at timestamptz not null default now(),
  primary key (company_id, fn, month, key)
);
do $$ declare t text; begin
  foreach t in array array['pay_volume_subs', 'pay_volume', 'pay_volume_keys'] loop
    execute format('alter table public.%I enable row level security', t);
    execute format('revoke all on public.%I from anon, authenticated', t);
    execute format('grant all on public.%I to service_role', t);
  end loop;
end $$;

alter table public.invoice_lines add column if not exists fn text;            -- vyp / inv / akt — строка объёма (robot_id пусто)
alter table public.invoice_lines add column if not exists vol_tier smallint;   -- ступень (0 — первая)
alter table public.invoice_lines add column if not exists vol_limit integer;   -- её граница; пусто — без ограничения
alter table public.invoice_lines add column if not exists vol_tiers jsonb;     -- все ступени с ценами на момент счёта
alter table public.invoice_lines drop constraint if exists invoice_lines_kind_check;
alter table public.invoice_lines add constraint invoice_lines_kind_check check (kind in ('sub', 'gift', 'setup', 'vol', 'vol_up'));
alter table public.invoices drop constraint if exists invoices_kind_check;
alter table public.invoices add constraint invoices_kind_check check (kind in ('manual', 'renew', 'upgrade'));
create index if not exists invoice_lines_fn_idx on public.invoice_lines(company_id, fn) where fn is not null;

-- ===== 3. Остаток месяца: проверка, резерв, возврат резерва — одно место =====
-- p_write = false — только посмотреть; p_qty < 0 — вернуть резерв (запись в 1С не удалась).
-- Ответ: ok, on, used, limit, left, paid, tier_name; при отказе — code = 'volume', need_tier, need_name, need_sum, open_invoice, text.
create or replace function private.pay_vol_state(p_company uuid, p_fn text, p_qty integer, p_write boolean, p_key text default null)
 returns jsonb language plpgsql security definer set search_path = '' as $function$
declare v_month date := date_trunc('month', (now() at time zone 'Asia/Almaty'))::date; v public.pay_volume; v_on boolean; v_need integer; v_sum numeric; v_open text;
        k integer; n integer; v_name text := private.pay_fn_name(p_fn); v_text text; v_left integer;
begin
  if p_fn is null or p_fn not in ('vyp', 'inv', 'akt') then raise exception 'Вид объёма'; end if;
  if p_qty is null or p_qty = 0 or abs(p_qty) > 100000 then raise exception 'Количество'; end if;
  select coalesce(pay_volume_on, false) into v_on from public.pay_settings where id = 1;
  v_on := coalesce(v_on, false);
  if p_write then
    insert into public.pay_volume(company_id, fn, month) values (p_company, p_fn, v_month) on conflict do nothing;
    select * into v from public.pay_volume where company_id = p_company and fn = p_fn and month = v_month for update;
  else
    select * into v from public.pay_volume where company_id = p_company and fn = p_fn and month = v_month;
  end if;
  -- возврат резерва
  if p_qty < 0 then
    if not p_write then raise exception 'Количество'; end if;
    if p_key is not null then
      delete from public.pay_volume_keys where company_id = p_company and fn = p_fn and month = v_month and key = p_key;
      get diagnostics n = row_count;
      if n = 0 then return jsonb_build_object('ok', true); end if;
    end if;
    update public.pay_volume set used = greatest(0, used + p_qty), updated_at = now() where company_id = p_company and fn = p_fn and month = v_month;
    return jsonb_build_object('ok', true);
  end if;
  -- уже посчитано (тот же акт сверки в этом месяце)
  if p_key is not null and exists (select 1 from public.pay_volume_keys where company_id = p_company and fn = p_fn and month = v_month and key = p_key) then
    return jsonb_build_object('ok', true, 'dup', true, 'on', v_on, 'used', coalesce(v.used, 0));
  end if;
  v_left := case when v.paid_tier is null then 0 when v.paid_limit is null then null else greatest(0, v.paid_limit - coalesce(v.used, 0)) end;
  if v_on and (v.paid_tier is null or (v.paid_limit is not null and coalesce(v.used, 0) + p_qty > v.paid_limit)) then
    if v.paid_tier is not null then
      for k in 0 .. jsonb_array_length(v.tiers) - 1 loop
        if k > v.paid_tier and ((v.tiers -> k ->> 'lim') is null or (v.tiers -> k ->> 'lim')::integer >= coalesce(v.used, 0) + p_qty) then v_need := k; exit; end if;
      end loop;
      if v_need is not null then
        v_sum := round(((v.tiers -> v_need ->> 'p')::numeric - (v.tiers -> v.paid_tier::integer ->> 'p')::numeric) * coalesce(v.share, 1) * (1 - coalesce(v.pct, 0) / 100));
      end if;
    end if;
    select i.number into v_open from public.invoice_lines l join public.invoices i on i.id = l.invoice_id
     where l.company_id = p_company and l.fn = p_fn and l.kind in ('vol', 'vol_up') and i.status in ('issued', 'partly') and l.period_to >= v_month
     order by i.created_at desc limit 1;
    v_text := case p_fn when 'vyp' then 'В выписке ' || p_qty || ' строк' when 'inv' then 'Счетов поставщиков к записи: ' || p_qty else 'Актов сверки: ' || p_qty end;
    if v.paid_tier is null then
      v_text := '«' || v_name || '» за ' || private.pay_month_name(v_month) || ' не оплачена — выберите ступень на странице «Оплата» и оплатите счёт. ' || v_text || '.';
    else
      v_text := v_text || ', оплачено и осталось ' || coalesce(v_left, 0) || '.'
        || case when v_need is not null then ' Нужно доплатить до ступени «' || (v.tiers -> v_need ->> 'n') || '» — ' || private.pay_money(v_sum) || ' ₸.' else '' end
        || case when v_open is not null then ' Счёт ' || v_open || ' уже выставлен — оплатите его на странице «Оплата».' else '' end;
    end if;
    v_text := v_text || ' Если ожидаете большой объём в этом месяце — выберите ступень выше. Неиспользованное вернётся на лицевой счёт.';
    return jsonb_build_object('ok', false, 'code', 'volume', 'on', true, 'fn', p_fn, 'name', v_name, 'month', v_month, 'qty', p_qty,
      'used', coalesce(v.used, 0), 'limit', v.paid_limit, 'left', coalesce(v_left, 0), 'paid', v.paid_tier is not null,
      'tier', v.paid_tier, 'tier_name', v.tiers -> v.paid_tier::integer ->> 'n', 'need_tier', v_need, 'need_name', v.tiers -> v_need ->> 'n', 'need_sum', v_sum,
      'open_invoice', v_open, 'text', v_text);
  end if;
  if p_write then
    update public.pay_volume set used = used + p_qty, updated_at = now() where company_id = p_company and fn = p_fn and month = v_month returning * into v;
    if p_key is not null then insert into public.pay_volume_keys(company_id, fn, month, key) values (p_company, p_fn, v_month, p_key) on conflict do nothing; end if;
  end if;
  return jsonb_build_object('ok', true, 'on', v_on, 'used', coalesce(v.used, 0), 'limit', v.paid_limit, 'paid', v.paid_tier is not null,
    'left', case when v.paid_tier is null then null when v.paid_limit is null then null else greatest(0, v.paid_limit - coalesce(v.used, 0)) end,
    'tier_name', v.tiers -> v.paid_tier::integer ->> 'n');
end $function$;
revoke all on function private.pay_vol_state(uuid, text, integer, boolean, text) from public, anon, authenticated;

-- служебный (функции bank-write, inv-1c, akt-1c): резерв до записи в 1С / возврат резерва
create or replace function public.pay_volume_take(p_company uuid, p_fn text, p_qty integer, p_key text default null)
 returns jsonb language plpgsql security definer set search_path = '' as $function$
begin
  if coalesce(auth.role(), '') <> 'service_role' and current_user not in ('postgres', 'service_role', 'supabase_admin') then raise exception 'Нет доступа'; end if;
  return private.pay_vol_state(p_company, p_fn, p_qty, true, left(p_key, 300));
end $function$;
revoke all on function public.pay_volume_take(uuid, text, integer, text) from public, anon, authenticated;
grant execute on function public.pay_volume_take(uuid, text, integer, text) to service_role;

-- кабинет: проверка перед загрузкой (вся выписка целиком) — ничего не пишет
create or replace function public.pay_volume_check(p_company uuid, p_fn text, p_qty integer)
 returns jsonb language plpgsql stable security definer set search_path = '' as $function$
begin
  if not (private.is_admin() or public.firm_can(p_company, case p_fn when 'vyp' then 'bank_view' when 'inv' then 'inv_view' else 'akt_view' end)) then
    raise exception 'Нет доступа к фирме';
  end if;
  return private.pay_vol_state(p_company, p_fn, greatest(1, p_qty), false, null);
end $function$;
revoke all on function public.pay_volume_check(uuid, text, integer) from public, anon;
grant execute on function public.pay_volume_check(uuid, text, integer) to authenticated, service_role;

-- ===== 4. «Выставить счёт на доплату»: разница цен ступеней (из оплаченной строки) × оплаченная доля месяца, тому же плательщику =====
create or replace function public.pay_volume_upgrade(p_company uuid, p_fn text, p_tier integer)
 returns jsonb language plpgsql security definer set search_path = '' as $function$
declare v_month date := date_trunc('month', (now() at time zone 'Asia/Almaty'))::date; v public.pay_volume; i public.invoices; v_diff numeric; v_full numeric; v_sum numeric; v_line jsonb;
begin
  if p_fn is null or p_fn not in ('vyp', 'inv', 'akt') then raise exception 'Вид объёма'; end if;
  if not private.user_can_pay(auth.uid(), p_company) then raise exception 'Нет права оплачивать роботов этой фирмы'; end if;
  select * into v from public.pay_volume where company_id = p_company and fn = p_fn and month = v_month;
  if v.paid_tier is null then raise exception '«%» за % не оплачена — выберите ступень на странице «Оплата»', private.pay_fn_name(p_fn), private.pay_month_name(v_month); end if;
  if p_tier is null or p_tier <= v.paid_tier or p_tier >= jsonb_array_length(v.tiers) then raise exception 'Выберите ступень выше оплаченной'; end if;
  select * into i from public.invoices where id = v.invoice_id;
  if i.id is null then raise exception 'Счёт, которым оплачен месяц, не найден — сообщите ESEP'; end if;
  v_diff := (v.tiers -> p_tier ->> 'p')::numeric - (v.tiers -> v.paid_tier::integer ->> 'p')::numeric;
  v_full := round(v_diff * coalesce(v.share, 1)); v_sum := round(v_diff * coalesce(v.share, 1) * (1 - coalesce(v.pct, 0) / 100));
  if v_sum <= 0 then raise exception 'Доплата — 0 ₸: ступень уже оплачена'; end if;
  v_line := jsonb_build_object('company_id', p_company, 'fn', p_fn, 'kind', 'vol_up', 'calc_key', p_fn || p_tier,
    'title', private.pay_fn_name(p_fn) || ': доплата до ступени «' || (v.tiers -> p_tier ->> 'n') || '» (оплачена «' || (v.tiers -> v.paid_tier::integer ->> 'n') || '») — за ' || private.pay_month_name(v_month),
    'period_from', v_month, 'period_to', (v_month + interval '1 month' - interval '1 day')::date,
    'price', v_diff, 'calc_pct', coalesce(v.pct, 0), 'full', v_full, 'sum', v_sum, 'vol_tier', p_tier, 'vol_limit', v.tiers -> p_tier -> 'lim', 'vol_tiers', v.tiers);
  return public.pay_invoice_write(jsonb_build_object('user_id', auth.uid(), 'kind', 'upgrade', 'renew_of', i.id, 'months', 1,
    'payer', jsonb_build_object('bin', i.payer ->> 'bin', 'name', i.payer ->> 'name', 'address', i.payer ->> 'address'),
    'lines', jsonb_build_array(v_line), 'subtotal', v_full, 'discount', v_full - v_sum, 'total', v_sum));
end $function$;
revoke all on function public.pay_volume_upgrade(uuid, text, integer) from public, anon;
grant execute on function public.pay_volume_upgrade(uuid, text, integer) to authenticated;

-- ===== 5. Запись счёта (тело из 20261204_oplata_2e.sql) + строки объёма и счёт на доплату =====
create or replace function public.pay_invoice_write(p jsonb)
 returns jsonb language plpgsql security definer set search_path = '' as $function$
declare
  v_user uuid := nullif(p ->> 'user_id', '')::uuid; v_kind text := coalesce(p ->> 'kind', 'manual'); v_today date := (now() at time zone 'Asia/Almaty')::date;
  s record; sc record; R jsonb; bk jsonb; v_seller jsonb; v_payer uuid; pj jsonb := p -> 'payer'; v_bin text; v_year integer; v_n integer; v_num text;
  v_inv uuid; v_due date; l jsonb; v_total numeric := 0; v_dup text; v_from date; v_to date; c uuid; v_months integer := coalesce((p ->> 'months')::integer, 1);
  v_sig text; v_old record; v_grants uuid[]; v_n2 integer; v_bal numeric; v_credit numeric := 0; v_pc uuid; v_fn text;
begin
  if coalesce(auth.role(), '') <> 'service_role' and current_user not in ('postgres', 'service_role', 'supabase_admin') then raise exception 'Нет доступа'; end if;
  if jsonb_typeof(p -> 'lines') <> 'array' or jsonb_array_length(p -> 'lines') = 0 then raise exception 'Отметьте роботов для оплаты'; end if;
  if v_kind not in ('manual', 'renew', 'upgrade') then raise exception 'Вид счёта'; end if;
  if v_months not in (1, 6, 12) then raise exception 'Период — 1, 6 или 12 месяцев'; end if;
  -- права: каждая фирма счёта — с правом «Оплата» у того, кто выставляет
  if v_user is not null then
    for c in select distinct (x ->> 'company_id')::uuid from jsonb_array_elements(p -> 'lines') x loop
      if not private.user_can_pay(v_user, c) then raise exception 'Нет права оплачивать роботов этой фирмы'; end if;
    end loop;
  elsif v_kind <> 'renew' then raise exception 'Нет пользователя';
  end if;
  -- два одинаковых открытых счёта не выставляем (две вкладки, двойной щелчок): тот же плательщик, тот же набор, тот же период — отдаём существующий
  v_bin := regexp_replace(coalesce(pj ->> 'bin', ''), '\D', '', 'g');
  perform pg_advisory_xact_lock(hashtext('pay_invoice_write'));   -- счета выставляются по одному: проверки дублей ниже без гонок
  v_sig := (select string_agg(k, ',' order by k) from (select (x ->> 'company_id') || ':' || coalesce(x ->> 'robot_id', x ->> 'fn', '') || ':' || coalesce(x ->> 'kind', '') || ':' || coalesce(x ->> 'period_from', '') || ':' || coalesce(x ->> 'vol_tier', '') as k
              from jsonb_array_elements(p -> 'lines') x) q);
  select i.id, i.number, i.total, i.due_on into v_old from public.invoices i
   where i.status in ('issued', 'partly') and i.payer ->> 'bin' = v_bin and i.months = v_months
     and (select string_agg(k, ',' order by k) from (select l2.company_id || ':' || coalesce(l2.robot_id::text, l2.fn, '') || ':' || l2.kind || ':' || coalesce(l2.period_from::text, '') || ':' || coalesce(l2.vol_tier::text, '') as k
            from public.invoice_lines l2 where l2.invoice_id = i.id) q) = v_sig
   order by i.created_at desc limit 1;
  if v_old.id is not null then return jsonb_build_object('id', v_old.id, 'number', v_old.number, 'total', v_old.total, 'due_on', v_old.due_on, 'existing', true); end if;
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
    -- объём по предоплате (ответ Жанны 21): «Разноска выписок», «Счета от поставщиков», «Акты сверки» — подписка фирмы со ступенью
    if l ->> 'kind' in ('vol', 'vol_up') then
      v_fn := l ->> 'fn';
      if v_fn is null or v_fn not in ('vyp', 'inv', 'akt') or jsonb_typeof(l -> 'vol_tiers') <> 'array' or (l ->> 'vol_tier') is null then raise exception 'Строка объёма'; end if;
      if not exists (select 1 from public.companies where id = (l ->> 'company_id')::uuid and archived_at is null) then raise exception 'Фирма не найдена'; end if;
      select i.number into v_dup from public.invoice_lines il join public.invoices i on i.id = il.invoice_id
       where il.company_id = (l ->> 'company_id')::uuid and il.fn = v_fn and il.kind = l ->> 'kind' and i.status in ('issued', 'partly')
         and il.period_to >= (l ->> 'period_from')::date and il.period_from <= (l ->> 'period_to')::date limit 1;
      if v_dup is not null then
        raise exception '«%» фирмы «%» уже в счёте % — оплатите его или отмените', private.pay_fn_name(v_fn), (select name from public.companies where id = (l ->> 'company_id')::uuid), v_dup;
      end if;
    elsif l ->> 'kind' not in ('sub', 'gift', 'setup') then raise exception 'Вид строки';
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
  -- привязка плательщика к фирме — только «плательщик — сама фирма» (pay передаёт company_id только тогда), и только к фирме, где у выставляющего право «Оплата»
  v_pc := nullif(pj ->> 'company_id', '')::uuid;
  if v_pc is not null and (v_user is null or not private.user_can_pay(v_user, v_pc)
                           or not exists (select 1 from public.companies c where c.id = v_pc and c.bin = v_bin and c.archived_at is null)) then v_pc := null; end if;
  insert into public.payers(bin, name, address, kind, company_id, registry, created_by)
  values (v_bin, btrim(pj ->> 'name'), nullif(btrim(pj ->> 'address'), ''), case when substr(v_bin, 5, 1) in ('4', '5', '6') then 'UL' else 'IP' end,
          v_pc, pj -> 'registry', v_user)
  -- существующего плательщика не переписываем данными из запроса: название и адрес — только при первом создании.
  -- Привязать к фирме существующего плательщика можно, только если у него ещё нет ни счетов, ни движений по лицевому счёту:
  -- иначе фирма, заведённая с чужим БИН, получила бы чужой остаток (круг 3, замечание 1)
  on conflict (bin) do update set updated_at = now(),
     company_id = case when public.payers.company_id is null and excluded.company_id is not null
                            and not exists (select 1 from public.invoices x where x.payer_id = public.payers.id)
                            and not exists (select 1 from public.payer_balance_moves m where m.payer_id = public.payers.id)
                       then excluded.company_id else public.payers.company_id end
  returning id into v_payer;
  -- лицевой счёт плательщика: остаток засчитывается в этот счёт автоматически (ответ Жанны 19)
  perform 1 from public.payers where id = v_payer for update;
  v_bal := private.payer_balance(v_payer);
  -- зачёт — только своему плательщику: плательщик привязан к фирме (payers.company_id), где у выставляющего право «Оплата»;
  -- совпадения БИН мало (круг 3, замечание 1). Автосчёт — тому же плательщику, что в оплаченном счёте
  if (v_kind in ('renew', 'upgrade') and exists (select 1 from public.invoices ro where ro.id = nullif(p ->> 'renew_of', '')::uuid and ro.payer_id = v_payer))
     or (v_user is not null and exists (select 1 from public.payers py where py.id = v_payer and py.company_id is not null and private.user_can_pay(v_user, py.company_id))) then
    v_credit := greatest(0, least(coalesce(v_bal, 0), v_total));
  else
    v_credit := 0;
  end if;
  -- номер: ESEP-ГГГГ-NNNNNN, с 1 каждый год
  v_year := extract(year from v_today)::integer;
  insert into private.pay_seq(year, n) values (v_year, 1) on conflict (year) do update set n = private.pay_seq.n + 1 returning n into v_n;
  v_num := 'ESEP-' || v_year || '-' || lpad(v_n::text, 6, '0');
  -- срок: обычный счёт — N рабочих дней; автосчёт — последний рабочий день до конца текущей подписки
  v_due := case when v_kind = 'renew' then greatest(v_today, private.pay_workday_le(v_from - 1)) else private.pay_workday_add(v_today, coalesce(s.due_days, 5)) end;
  insert into public.invoices(number, payer_id, payer, seller, created_by, kind, renew_of, issued_on, due_on, months, period_from, period_to,
                              subtotal, discount, total, credit, knp, calc)
  values (v_num, v_payer, (select jsonb_build_object('name', py.name, 'bin', py.bin, 'address', py.address, 'kind', py.kind) from public.payers py where py.id = v_payer),
          v_seller, v_user, v_kind, nullif(p ->> 'renew_of', '')::uuid, v_today, v_due, v_months, v_from, v_to,
          coalesce((p ->> 'subtotal')::numeric, v_total), coalesce((p ->> 'discount')::numeric, 0), v_total - v_credit, v_credit, s.knp, p -> 'calc')
  returning id into v_inv;
  insert into public.invoice_lines(invoice_id, company_id, robot_id, kind, title, calc_key, period_from, period_to, days, days_in_month, price, calc_pct,
                                   promo_pct, promo_sum, grant_id, gift, full_sum, sum, fn, vol_tier, vol_limit, vol_tiers)
  select v_inv, (x ->> 'company_id')::uuid, nullif(x ->> 'robot_id', '')::uuid, x ->> 'kind', x ->> 'title', x ->> 'calc_key',
         nullif(x ->> 'period_from', '')::date, nullif(x ->> 'period_to', '')::date, nullif(x ->> 'days', '')::integer, nullif(x ->> 'days_in_month', '')::integer,
         coalesce((x ->> 'price')::numeric, 0), coalesce((x ->> 'calc_pct')::numeric, 0), coalesce((x ->> 'promo_pct')::integer, 0), coalesce((x ->> 'promo_sum')::numeric, 0),
         nullif(x ->> 'grant_id', '')::uuid, coalesce((x ->> 'gift')::boolean, false), coalesce((x ->> 'full')::numeric, 0), (x ->> 'sum')::numeric,
         nullif(x ->> 'fn', ''), nullif(x ->> 'vol_tier', '')::smallint, nullif(x ->> 'vol_limit', '')::integer, case when jsonb_typeof(x -> 'vol_tiers') = 'array' then x -> 'vol_tiers' end
    from jsonb_array_elements(p -> 'lines') x;
  -- скидка по акции закрепляется за этим счётом (один грант — один открытый счёт); снимается при отмене и просрочке, при оплате — used
  v_grants := array(select distinct (x ->> 'grant_id')::uuid from jsonb_array_elements(p -> 'lines') x where nullif(x ->> 'grant_id', '') is not null);
  if coalesce(array_length(v_grants, 1), 0) > 0 then
    update public.promotion_grants set reserved_invoice_id = v_inv
     where id = any(v_grants) and used_at is null and cancelled_at is null and reserved_invoice_id is null;
    get diagnostics v_n2 = row_count;
    if v_n2 < array_length(v_grants, 1) then raise exception 'Скидка по акции уже в другом счёте — обновите страницу'; end if;
  end if;
  insert into public.pay_log(user_id, action, company_id, before, after)
  select v_user, case v_kind when 'renew' then 'invoice_renew' when 'upgrade' then 'invoice_upgrade' else 'invoice_create' end, c2, null,
         jsonb_build_object('invoice', v_num, 'total', v_total, 'months', v_months)
    from (select distinct (x ->> 'company_id')::uuid as c2 from jsonb_array_elements(p -> 'lines') x) q;
  if v_credit > 0 then
    insert into public.payer_balance_moves(payer_id, amount, kind, invoice_id, note, created_by)
    values (v_payer, -v_credit, 'applied', v_inv, 'Зачтено в счёт ' || v_num, v_user);
  end if;
  -- к оплате 0 ₸ — счёт закрыт лицевым счётом: подтверждается сразу (ответ Жанны 22) — роботы, «Оплачено до», журнал
  if v_total - v_credit = 0 then
    update public.invoices set auto_paid = true where id = v_inv;   -- пометка «подтверждён автоматически» — в счёте и в журнале (confirm, after.auto)
    perform private.pay_confirm(v_inv, 0, v_today, 'Закрыт лицевым счётом — подтверждён автоматически');
    return jsonb_build_object('id', v_inv, 'number', v_num, 'total', 0, 'credit', v_credit, 'due_on', v_due, 'auto_paid', true);
  end if;
  return jsonb_build_object('id', v_inv, 'number', v_num, 'total', v_total - v_credit, 'credit', v_credit, 'due_on', v_due);
end $function$;
revoke all on function public.pay_invoice_write(jsonb) from public, anon, authenticated;
grant execute on function public.pay_invoice_write(jsonb) to service_role;

-- ===== 6. «Оплата пришла» (тело из 20261204_oplata_2e.sql) + оплаченная ступень по месяцам =====
create or replace function private.pay_confirm(p_invoice uuid, p_amount numeric, p_paid_at date, p_note text default null)
 returns jsonb language plpgsql security definer set search_path = '' as $function$
declare i public.invoices; v_take numeric; v_gr text; v_pay uuid; v_alloc numeric; v_paid numeric; v_left numeric; f record; a record; kid uuid; v_names text; v_until date; v_wait text; v_m date; v_share numeric;
begin
  select * into i from public.invoices where id = p_invoice for update;
  if i.id is null then raise exception 'Счёт не найден'; end if;
  if i.status = 'paid' then raise exception 'Счёт % уже оплачен', i.number; end if;
  if i.status = 'cancelled' then raise exception 'Счёт % отменён', i.number; end if;
  -- скидка по акции из этого счёта закреплена за другим (после просрочки) — вторую скидку не даём
  select n.number into v_gr from public.invoice_lines l join public.promotion_grants g on g.id = l.grant_id
    join public.invoices n on n.id = g.reserved_invoice_id
   where l.invoice_id = i.id and g.reserved_invoice_id <> i.id and n.status in ('issued', 'partly', 'paid') limit 1;
  if v_gr is not null then raise exception 'Скидка по акции из счёта % уже в счёте % — отмените тот счёт, затем подтвердите этот', i.number, v_gr; end if;
  if exists (select 1 from public.invoice_lines l join public.promotion_grants g on g.id = l.grant_id where l.invoice_id = i.id and g.used_at is not null and g.used_invoice_id <> i.id) then
    raise exception 'Скидка по акции из счёта % уже использована в другом счёте', i.number;
  end if;
  update public.promotion_grants g set reserved_invoice_id = i.id
   where g.reserved_invoice_id is null and g.used_at is null and g.id in (select grant_id from public.invoice_lines where invoice_id = i.id and grant_id is not null);
  -- просроченный счёт вернул зачёт на лицевой счёт: берём снова, сколько есть; недостающее — к оплате
  if i.credit_returned and i.credit > 0 then
    perform 1 from public.payers where id = i.payer_id for update;
    v_take := greatest(0, least(private.payer_balance(i.payer_id), i.credit));
    if v_take > 0 then
      insert into public.payer_balance_moves(payer_id, amount, kind, invoice_id, note, created_by) values (i.payer_id, -v_take, 'applied', i.id, 'Зачтено в счёт ' || i.number || ' (подтверждён после срока)', auth.uid());
    end if;
    update public.invoices set total = total + (credit - v_take), credit = v_take, credit_returned = false where id = i.id returning * into i;
  end if;
  -- 0 ₸ — только если счёт целиком закрыт зачётом с лицевого счёта (подтверждение включает роботов)
  if p_amount is null or p_amount < 0 or (p_amount = 0 and i.total - i.paid_sum > 0) then raise exception 'Сумма оплаты'; end if;
  if p_paid_at is null or p_paid_at > (now() at time zone 'Asia/Almaty')::date + 1 then raise exception 'Дата оплаты'; end if;
  v_alloc := least(p_amount, i.total - i.paid_sum);
  if p_amount > 0 then
    insert into public.payments(source, amount, paid_at, payer_bin, payer_name, purpose, ref, status, note, matched_by, matched_at)
    values ('manual', p_amount, p_paid_at, i.payer ->> 'bin', i.payer ->> 'name', 'Оплата по счёту ' || i.number,
            'manual:' || i.id || ':' || gen_random_uuid(), 'matched', nullif(btrim(p_note), ''), auth.uid(), now())
    returning id into v_pay;
    if v_alloc > 0 then insert into public.payment_alloc(payment_id, invoice_id, amount) values (v_pay, i.id, v_alloc); end if;
    -- переплата — на лицевой счёт плательщика, засчитается в следующий счёт
    if p_amount > v_alloc then
      insert into public.payer_balance_moves(payer_id, amount, kind, invoice_id, payment_id, note, created_by)
      values (i.payer_id, p_amount - v_alloc, 'overpay', i.id, v_pay, 'Переплата по счёту ' || i.number, auth.uid());
    end if;
  end if;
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
    perform private.pay_log('confirm', null, null, jsonb_build_object('paid_sum', i.paid_sum), jsonb_build_object('invoice', i.number, 'amount', p_amount, 'paid_sum', v_paid, 'left', v_left, 'note', nullif(btrim(p_note), '')));
    return jsonb_build_object('status', 'partly', 'paid_sum', v_paid, 'left', v_left);
  end if;
  update public.invoices set paid_sum = v_paid, status = 'paid', paid_at = now() where id = i.id;
  -- пробные: платными становятся только роботы из строк счёта (им ниже ставится «Оплачено до» по счёту);
  -- остальные пробные роботы фирмы остаются пробными со своим сроком (круг 3, замечание 2). Пробный период фирмы закрывается, когда пробных не осталось.
  for f in select l.company_id, array_agg(distinct l.robot_id) as robots from public.invoice_lines l
            where l.invoice_id = i.id and l.kind in ('sub', 'gift') and l.robot_id is not null group by l.company_id loop
    perform private.trial_make_paid(f.company_id, f.robots);
  end loop;
  -- «Оплачено до» = конец оплаченного периода строки; настроенные роботы работают, ненастроенные ждут настройки
  -- у робота может быть несколько строк (неполный месяц + следующий) — берём конец последнего оплаченного месяца
  update public.company_robots cr set paid_until = greatest(coalesce(cr.paid_until, l.until), l.until),
         enabled = case when cr.status = 'active' then true else cr.enabled end,
         paid_off_at = null, paid_warned7_at = null, paid_warned1_at = null
    from (select company_id, robot_id, max(period_to) as until from public.invoice_lines
           where invoice_id = i.id and kind in ('sub', 'gift') group by company_id, robot_id) l
   where cr.company_id = l.company_id and cr.robot_id = l.robot_id and not cr.gift;
  -- объём по предоплате (ответ Жанны 21): оплаченная ступень — по каждому месяцу строки; доплата поднимает ступень своего месяца
  for a in select * from public.invoice_lines where invoice_id = i.id and kind in ('vol', 'vol_up') order by id loop
    v_m := date_trunc('month', a.period_from)::date;
    while v_m <= a.period_to loop
      -- доля месяца: неполный первый месяц — дней из дней месяца (по ней считаются доплата и возврат разницы)
      v_share := case when a.days is not null and a.days_in_month > 0 and v_m = date_trunc('month', a.period_from)::date then round(a.days::numeric / a.days_in_month, 4) else 1 end;
      if a.kind = 'vol' then
        insert into public.pay_volume(company_id, fn, month, paid_tier, paid_limit, tiers, share, pct, invoice_id)
        values (a.company_id, a.fn, v_m, a.vol_tier, a.vol_limit, a.vol_tiers, v_share, a.calc_pct, i.id)
        on conflict (company_id, fn, month) do update set paid_tier = excluded.paid_tier, paid_limit = excluded.paid_limit, tiers = excluded.tiers,
               share = excluded.share, pct = excluded.pct, invoice_id = excluded.invoice_id, updated_at = now()
         where public.pay_volume.paid_tier is null or public.pay_volume.paid_tier < excluded.paid_tier;
      else
        update public.pay_volume set paid_tier = a.vol_tier, paid_limit = a.vol_limit, updated_at = now()
         where company_id = a.company_id and fn = a.fn and month = v_m and paid_tier < a.vol_tier;
      end if;
      v_m := (v_m + interval '1 month')::date;
    end loop;
    if a.kind = 'vol' then
      insert into public.pay_volume_subs(company_id, fn, tier, paid_until) values (a.company_id, a.fn, a.vol_tier, a.period_to)
      on conflict (company_id, fn) do update set paid_until = greatest(coalesce(public.pay_volume_subs.paid_until, excluded.paid_until), excluded.paid_until), updated_at = now();
    end if;
  end loop;
  update public.promotion_grants g set used_invoice_id = i.id, used_at = now()
   where g.used_at is null and (g.reserved_invoice_id = i.id or g.reserved_invoice_id is null)
     and g.id in (select grant_id from public.invoice_lines where invoice_id = i.id and grant_id is not null);
  for f in select l.company_id, co.name as firm, max(l.period_to) as until,
                  nullif(concat_ws(', ', (select string_agg(rb2.name, ', ' order by rb2.sort_order) from public.robots rb2 where rb2.id in (select l2.robot_id from public.invoice_lines l2 where l2.invoice_id = i.id and l2.company_id = l.company_id and l2.kind = 'sub')),
                    (select string_agg(distinct private.pay_fn_name(l2.fn), ', ') from public.invoice_lines l2 where l2.invoice_id = i.id and l2.company_id = l.company_id and l2.kind in ('vol', 'vol_up'))), '') as names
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
  perform private.pay_log('confirm', null, null, jsonb_build_object('paid_sum', i.paid_sum), jsonb_build_object('invoice', i.number, 'amount', p_amount, 'paid_sum', v_paid, 'over', greatest(0, p_amount - v_alloc), 'auto', i.auto_paid, 'note', nullif(btrim(p_note), '')));
  return jsonb_build_object('status', 'paid', 'paid_sum', v_paid, 'over', greatest(0, p_amount - v_alloc), 'auto', i.auto_paid);
end $function$;
revoke all on function private.pay_confirm(uuid, numeric, date, text) from public, anon, authenticated;

-- ===== 7. Страница «Оплата»: строки объёма по фирмам пользователя, выбор ступени =====
create or replace function public.my_pay_vol()
 returns jsonb language plpgsql stable security definer set search_path = '' as $function$
declare v_month date := date_trunc('month', (now() at time zone 'Asia/Almaty'))::date; v_on boolean;
begin
  select coalesce(pay_volume_on, false) into v_on from public.pay_settings where id = 1;
  return coalesce((select jsonb_agg(jsonb_build_object(
      'company_id', co.id, 'firm', co.name, 'bin', co.bin, 'fn', f.fn, 'name', private.pay_fn_name(f.fn),
      'tier', coalesce(s.tier, 0), 'paid_until', s.paid_until, 'on', coalesce(v_on, false),
      'used', coalesce(pv.used, 0), 'paid_tier', pv.paid_tier, 'paid_limit', pv.paid_limit, 'paid_name', pv.tiers -> pv.paid_tier::integer ->> 'n',
      'open_invoice', (select i.number from public.invoice_lines il join public.invoices i on i.id = il.invoice_id
                        where il.company_id = co.id and il.fn = f.fn and il.kind in ('vol', 'vol_up') and i.status in ('issued', 'partly')
                        order by i.created_at desc limit 1))
      order by co.name, f.o)
    from public.companies co
    cross join (values ('vyp', 1), ('inv', 2), ('akt', 3)) f(fn, o)
    left join public.pay_volume_subs s on s.company_id = co.id and s.fn = f.fn
    left join public.pay_volume pv on pv.company_id = co.id and pv.fn = f.fn and pv.month = v_month
   where co.archived_at is null and public.firm_can(co.id, 'pay')), '[]'::jsonb);
end $function$;
revoke all on function public.my_pay_vol() from public, anon;
grant execute on function public.my_pay_vol() to authenticated, service_role;

create or replace function public.pay_vol_tier_set(p_company uuid, p_fn text, p_tier integer)
 returns void language plpgsql security definer set search_path = '' as $function$
declare v_old smallint;
begin
  if not public.firm_can(p_company, 'pay') then raise exception 'Нет права оплачивать роботов этой фирмы'; end if;
  if p_fn is null or p_fn not in ('vyp', 'inv', 'akt') then raise exception 'Вид объёма'; end if;
  if p_tier is null or p_tier < 0 or p_tier > 9 then raise exception 'Ступень — 0–9'; end if;
  select tier into v_old from public.pay_volume_subs where company_id = p_company and fn = p_fn;
  if v_old = p_tier then return; end if;
  insert into public.pay_volume_subs(company_id, fn, tier) values (p_company, p_fn, p_tier)
  on conflict (company_id, fn) do update set tier = excluded.tier, updated_at = now();
  perform private.pay_log('tier_set', p_company, null, jsonb_build_object('fn', p_fn, 'calc_tier', coalesce(v_old, 0)), jsonb_build_object('fn', p_fn, 'calc_tier', p_tier));
end $function$;
revoke all on function public.pay_vol_tier_set(uuid, text, integer) from public, anon;
grant execute on function public.pay_vol_tier_set(uuid, text, integer) to authenticated, service_role;

-- ===== 8. 1-го числа: факт меньше оплаченной ступени → разница на лицевой счёт плательщика (не ниже первой ступени) =====
create or replace function private.pay_volume_close(p_today date default null)
 returns integer language plpgsql security definer set search_path = '' as $function$
declare v_m0 date := date_trunc('month', coalesce(p_today, (now() at time zone 'Asia/Almaty')::date))::date; v record; k integer; v_fact integer; v_sum numeric; v_payer uuid; n integer := 0;
begin
  for v in select pv.*, co.name as firm from public.pay_volume pv join public.companies co on co.id = pv.company_id
            where pv.month < v_m0 and pv.paid_tier is not null and pv.refund_at is null
            order by pv.month, pv.company_id, pv.fn for update of pv loop
    v_fact := null;
    for k in 0 .. jsonb_array_length(v.tiers) - 1 loop
      if (v.tiers -> k ->> 'lim') is null or (v.tiers -> k ->> 'lim')::integer >= v.used then v_fact := k; exit; end if;
    end loop;
    v_fact := least(coalesce(v_fact, v.paid_tier), v.paid_tier);
    v_sum := 0;
    if v_fact < v.paid_tier then
      v_sum := round(((v.tiers -> v.paid_tier::integer ->> 'p')::numeric - (v.tiers -> v_fact ->> 'p')::numeric) * coalesce(v.share, 1) * (1 - coalesce(v.pct, 0) / 100));
    end if;
    select payer_id into v_payer from public.invoices where id = v.invoice_id;
    if v_sum > 0 and v_payer is not null then
      insert into public.payer_balance_moves(payer_id, amount, kind, invoice_id, note)
      values (v_payer, v_sum, 'refund_diff', v.invoice_id,
              '«' || private.pay_fn_name(v.fn) || '» фирмы «' || v.firm || '» за ' || private.pay_month_name(v.month) || ': использовано ' || v.used
                || ', оплачена ступень «' || (v.tiers -> v.paid_tier::integer ->> 'n') || '», по факту — «' || (v.tiers -> v_fact ->> 'n') || '»');
      insert into public.events(company_id, title, body, severity, status, details)
      values (v.company_id, 'Возврат разницы на лицевой счёт',
              '«' || private.pay_fn_name(v.fn) || '» за ' || private.pay_month_name(v.month) || ': использовано ' || v.used || ' — это ступень «' || (v.tiers -> v_fact ->> 'n')
                || '», а оплачена «' || (v.tiers -> v.paid_tier::integer ->> 'n') || '». Разница ' || private.pay_money(v_sum) || ' ₸ — на лицевом счёте плательщика, зачтётся в следующий счёт. Лицевой счёт — в разделе «Оплата».',
              'info', 'new', jsonb_build_object('kind', 'pay_sub', 'step', 'refund_diff', 'fn', v.fn, 'month', v.month, 'sum', v_sum));
      perform private.pay_log('refund_diff', v.company_id, null, null, jsonb_build_object('fn', v.fn, 'month', v.month, 'used', v.used, 'paid_tier', v.paid_tier, 'fact_tier', v_fact, 'amount', v_sum));
      n := n + 1;
    end if;
    update public.pay_volume set refund_at = now(), refund_sum = v_sum where company_id = v.company_id and fn = v.fn and month = v.month;
  end loop;
  return n;
end $function$;
revoke all on function private.pay_volume_close(date) from public, anon, authenticated;

do $$ begin
  if exists (select 1 from cron.job where jobname = 'pay-volume-close') then perform cron.unschedule('pay-volume-close'); end if;
  perform cron.schedule('pay-volume-close', '30 4 1 * *', 'select private.pay_volume_close()');   -- 1-го числа, 04:30 UTC = 09:30 Алматы
end $$;

-- Проверка после применения (esep-test):
--   select pay_volume_on from public.pay_settings;                                              -- false
--   select jobname, schedule from cron.job where jobname = 'pay-volume-close';
--   select public.my_pay_vol();                                                                 -- под участником фирмы: по 3 строки на фирму
