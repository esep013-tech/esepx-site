-- 04.12.2026 — оплата, решения Жанны 23 и 24 (карточка docs/tasks/2026-12-04-oplata.md).
-- Применять после 20261204_oplata_2x.sql. Идемпотентно. Одинаково в esep-test и esep-cabinet.
-- 23. Объём честно в обе стороны: ключ «уже посчитано» хранится по фирме бессрочно (не по месяцу) — повторная загрузка
--     той же строки выписки, того же счёта поставщика или акта сверки (тот же контрагент и период) объём не тратит в любой месяц.
--     «Разноска выписок» считается при сверке выписки с 1С (bank-1c, action count) — пачкой ключей строк, которых ещё нет в 1С;
--     запись в 1С (bank-write) ту же строку второй раз не считает. Сообщение о превышении — «В выписке N строк, из них новых M…».

-- ===== 23. Ключи бессрочно =====
-- было: primary key (company_id, fn, month, key); стало: (company_id, fn, key), month — месяц, в котором посчитано (для возврата резерва)
do $$
declare v_cols text; v_name text;
begin
  select string_agg(a.attname::text, ',' order by array_position(c.conkey, a.attnum)), max(c.conname) into v_cols, v_name
    from pg_constraint c join pg_attribute a on a.attrelid = c.conrelid and a.attnum = any(c.conkey)
   where c.conrelid = 'public.pay_volume_keys'::regclass and c.contype = 'p';
  if v_cols is distinct from 'company_id,fn,key' then
    -- один ключ в разные месяцы — оставляем самый ранний (он и был посчитан)
    delete from public.pay_volume_keys k using public.pay_volume_keys k2
     where k.company_id = k2.company_id and k.fn = k2.fn and k.key = k2.key and k.month > k2.month;
    if v_name is not null then execute format('alter table public.pay_volume_keys drop constraint %I', v_name); end if;
    alter table public.pay_volume_keys add constraint pay_volume_keys_pkey primary key (company_id, fn, key);
  end if;
end $$;
create index if not exists pay_volume_holds_key_idx on public.pay_volume_holds(company_id, fn, key) where key is not null;

-- тело из 20261204_oplata_2x.sql: ключ — без месяца; p_total — сколько строк в выписке всего (для текста «из них новых»)
drop function if exists private.pay_vol_state(uuid, text, integer, boolean, text, boolean, boolean);
create or replace function private.pay_vol_state(p_company uuid, p_fn text, p_qty integer, p_write boolean, p_key text default null, p_force boolean default false, p_hold boolean default false, p_total integer default null)
 returns jsonb language plpgsql security definer set search_path = '' as $function$
declare v_month date := date_trunc('month', (now() at time zone 'Asia/Almaty'))::date; v public.pay_volume; v_on boolean; v_need integer; v_sum numeric; v_open text;
        k integer; n integer; v_name text := private.pay_fn_name(p_fn); v_text text; v_left integer; v_hold bigint;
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
  -- возврат резерва (функции без квитанции): ключ снимается, только если он посчитан в этом месяце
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
  -- уже посчитано — в любой месяц (решение Жанны 23): та же строка выписки, тот же счёт поставщика, тот же акт сверки
  if p_key is not null and exists (select 1 from public.pay_volume_keys where company_id = p_company and fn = p_fn and key = p_key) then
    -- тот же ключ ещё «в работе» (первый вызов не ответил — квитанция не закрыта): второй ждёт, а не проходит бесплатно
    if exists (select 1 from public.pay_volume_holds h where h.company_id = p_company and h.fn = p_fn and h.key = p_key) then
      return jsonb_build_object('ok', false, 'busy', true, 'code', 'busy', 'text', 'Этот документ сейчас уже обрабатывается (другая вкладка или повторное нажатие) — дождитесь ответа и повторите.');
    end if;
    return jsonb_build_object('ok', true, 'dup', true, 'on', v_on, 'used', coalesce(v.used, 0));
  end if;
  v_left := case when v.paid_tier is null then 0 when v.paid_limit is null then null else greatest(0, v.paid_limit - coalesce(v.used, 0)) end;
  -- p_force — роботы ESEP со служебным ключом: считаются, но не останавливаются
  if v_on and not coalesce(p_force, false) and (v.paid_tier is null or (v.paid_limit is not null and coalesce(v.used, 0) + p_qty > v.paid_limit)) then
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
    v_text := case p_fn
      when 'vyp' then 'В выписке ' || coalesce(p_total, p_qty) || ' строк' || case when p_total is not null and p_total <> p_qty then ', из них новых ' || p_qty else '' end
      when 'inv' then 'Счетов поставщиков к записи: ' || p_qty else 'Актов сверки: ' || p_qty end;
    if v.paid_tier is null then
      v_text := '«' || v_name || '» за ' || private.pay_month_name(v_month) || ' не оплачена — выберите ступень на странице «Оплата» и оплатите счёт. ' || v_text || '.';
    else
      v_text := v_text || ', оплачено и осталось ' || coalesce(v_left, 0) || '.'
        || case when v_need is not null then ' Нужно доплатить до ступени «' || (v.tiers -> v_need ->> 'n') || '» — ' || private.pay_money(v_sum) || ' ₸.' else '' end
        || case when v_open is not null then ' Счёт ' || v_open || ' уже выставлен — оплатите его на странице «Оплата».' else '' end;
    end if;
    v_text := v_text || ' Если ожидаете большой объём в этом месяце — выберите ступень выше. Неиспользованное вернётся на лицевой счёт.';
    return jsonb_build_object('ok', false, 'code', 'volume', 'on', true, 'fn', p_fn, 'name', v_name, 'month', v_month, 'qty', p_qty, 'total', coalesce(p_total, p_qty),
      'used', coalesce(v.used, 0), 'limit', v.paid_limit, 'left', coalesce(v_left, 0), 'paid', v.paid_tier is not null,
      'tier', v.paid_tier, 'tier_name', v.tiers -> v.paid_tier::integer ->> 'n', 'need_tier', v_need, 'need_name', v.tiers -> v_need ->> 'n', 'need_sum', v_sum,
      'open_invoice', v_open, 'text', v_text);
  end if;
  if p_write then
    update public.pay_volume set used = used + p_qty, updated_at = now() where company_id = p_company and fn = p_fn and month = v_month returning * into v;
    if p_key is not null then insert into public.pay_volume_keys(company_id, fn, month, key) values (p_company, p_fn, v_month, p_key) on conflict do nothing; end if;
    -- резерв до ответа функции: подтверждается или возвращается pay_volume_done; не дождались (функцию оборвал лимит времени) — вернёт проверка через 15 минут
    if p_hold then insert into public.pay_volume_holds(company_id, fn, month, qty, key) values (p_company, p_fn, v_month, p_qty, p_key) returning id into v_hold; end if;
  end if;
  return jsonb_build_object('ok', true, 'hold', v_hold, 'on', v_on, 'used', coalesce(v.used, 0), 'limit', v.paid_limit, 'paid', v.paid_tier is not null,
    'left', case when v.paid_tier is null then null when v.paid_limit is null then null else greatest(0, v.paid_limit - coalesce(v.used, 0)) end,
    'tier_name', v.tiers -> v.paid_tier::integer ->> 'n');
end $function$;
revoke all on function private.pay_vol_state(uuid, text, integer, boolean, text, boolean, boolean, integer) from public, anon, authenticated;

-- тело из 20261204_oplata_2w.sql (вызов той же функции состояния; пересоздаётся, чтобы не держать план старой)
create or replace function public.pay_volume_take(p_company uuid, p_fn text, p_qty integer, p_key text default null, p_force boolean default false, p_hold boolean default false)
 returns jsonb language plpgsql security definer set search_path = '' as $function$
begin
  if coalesce(auth.role(), '') <> 'service_role' and current_user not in ('postgres', 'service_role', 'supabase_admin') then raise exception 'Нет доступа'; end if;
  return private.pay_vol_state(p_company, p_fn, p_qty, true, left(p_key, 300), coalesce(p_force, false), coalesce(p_hold, false), null);
end $function$;
revoke all on function public.pay_volume_take(uuid, text, integer, text, boolean, boolean) from public, anon, authenticated;
grant execute on function public.pay_volume_take(uuid, text, integer, text, boolean, boolean) to service_role;

-- новые ключи из списка (ещё не посчитанные ни в каком месяце): строку pay_volume держим for update до проверки ключей,
-- чтобы одновременная запись той же строки (bank-write) не посчитала её второй раз
create or replace function private.pay_vol_new_keys(p_company uuid, p_fn text, p_keys text[])
 returns text[] language sql stable security definer set search_path = '' as $function$
  select coalesce(array_agg(distinct left(k, 300)), '{}'::text[]) from unnest(p_keys) k
   where coalesce(k, '') <> '' and not exists (select 1 from public.pay_volume_keys x where x.company_id = p_company and x.fn = p_fn and x.key = left(k, 300));
$function$;
revoke all on function private.pay_vol_new_keys(uuid, text, text[]) from public, anon, authenticated;

-- служебный (bank-1c, сверка выписки): посчитать пачку строк. p_keys — ключи строк, которых на момент сверки нет в 1С;
-- p_total — сколько строк в выписке всего (для текста). Без квитанции: сверка показана — услуга оказана.
create or replace function public.pay_volume_take_keys(p_company uuid, p_fn text, p_keys text[], p_total integer default null, p_force boolean default false)
 returns jsonb language plpgsql security definer set search_path = '' as $function$
declare v_month date := date_trunc('month', (now() at time zone 'Asia/Almaty'))::date; v_new text[]; r jsonb;
begin
  if coalesce(auth.role(), '') <> 'service_role' and current_user not in ('postgres', 'service_role', 'supabase_admin') then raise exception 'Нет доступа'; end if;
  if p_fn is null or p_fn not in ('vyp', 'inv', 'akt') then raise exception 'Вид объёма'; end if;
  if coalesce(cardinality(p_keys), 0) > 20000 then raise exception 'Слишком много строк'; end if;
  insert into public.pay_volume(company_id, fn, month) values (p_company, p_fn, v_month) on conflict do nothing;
  perform 1 from public.pay_volume where company_id = p_company and fn = p_fn and month = v_month for update;
  if exists (select 1 from public.pay_volume_holds h where h.company_id = p_company and h.fn = p_fn and h.key = any(p_keys)) then
    return jsonb_build_object('ok', false, 'busy', true, 'code', 'busy', 'text', 'Эта выписка сейчас уже записывается в 1С (другая вкладка) — дождитесь окончания и повторите.');
  end if;
  v_new := private.pay_vol_new_keys(p_company, p_fn, coalesce(p_keys, '{}'));
  if cardinality(v_new) = 0 then return jsonb_build_object('ok', true, 'dup', true, 'new', 0, 'total', coalesce(p_total, cardinality(p_keys), 0)); end if;
  r := private.pay_vol_state(p_company, p_fn, cardinality(v_new), true, null, coalesce(p_force, false), false, coalesce(p_total, cardinality(p_keys)));
  if coalesce((r ->> 'ok')::boolean, false) then
    insert into public.pay_volume_keys(company_id, fn, month, key) select p_company, p_fn, v_month, k from unnest(v_new) k on conflict do nothing;
  end if;
  return r || jsonb_build_object('new', cardinality(v_new), 'total', coalesce(p_total, cardinality(p_keys)));
end $function$;
revoke all on function public.pay_volume_take_keys(uuid, text, text[], integer, boolean) from public, anon, authenticated;
grant execute on function public.pay_volume_take_keys(uuid, text, text[], integer, boolean) to service_role;

-- кабинет: проверка до записи, без записи. p_keys — ключи строк к записи: уже посчитанные (при сверке или раньше) бесплатны
drop function if exists public.pay_volume_check(uuid, text, integer);
create or replace function public.pay_volume_check(p_company uuid, p_fn text, p_qty integer, p_keys text[] default null)
 returns jsonb language plpgsql stable security definer set search_path = '' as $function$
declare n integer;
begin
  if not (private.is_admin() or public.firm_can(p_company, case p_fn when 'vyp' then 'bank_view' when 'inv' then 'inv_view' else 'akt_view' end)) then
    raise exception 'Нет доступа к фирме';
  end if;
  if p_keys is null then return private.pay_vol_state(p_company, p_fn, greatest(1, p_qty), false, null, false, false, null); end if;
  if cardinality(p_keys) > 20000 then raise exception 'Слишком много строк — загрузите выписку по частям'; end if;
  n := cardinality(private.pay_vol_new_keys(p_company, p_fn, p_keys));
  if n = 0 then return jsonb_build_object('ok', true, 'dup', true, 'new', 0); end if;
  return private.pay_vol_state(p_company, p_fn, n, false, null, false, false, greatest(coalesce(p_qty, 0), cardinality(p_keys))) || jsonb_build_object('new', n);
end $function$;
revoke all on function public.pay_volume_check(uuid, text, integer, text[]) from public, anon;
grant execute on function public.pay_volume_check(uuid, text, integer, text[]) to authenticated, service_role;

-- ===== 24. Подарок «Контроль порога НДС» / «Контроль порога СНР» — к любой подписке, которая работает с 1С =====
-- Роботы 1С (needs_cloud_1c), «Продажи Kaspi Магазина в 1С» и услуги 1С «Калькулятора» (calc_key из C1K в calc-core.js: pack, diag, debts, poa,
-- unpaid, orig, vyp, inv, akt, kas), а также оплаченные подписки на объём «Разноска выписок», «Счета от поставщиков», «Акты сверки»
-- (pay_volume_subs.paid_until ≥ сегодня по Алматы). Тот же список — в функции pay (has1c) и calc-core.js (invoice → c1k), как в «Калькуляторе».
-- тело из 20261203_snr_threshold.sql + новые условия has1c
create or replace function private.gift_sync(p_company uuid) returns void language plpgsql security definer set search_path to '' as $function$
declare c record; g record; cur record; has1c boolean; want boolean;
begin
  select id, tax_regime, vat_payer, archived_at into c from public.companies where id = p_company;
  if c.id is null then return; end if;
  -- «робот 1С работает» — то же правило, что private.robot_on: включён, «Готов к работе», пробный — не истёк
  has1c := c.archived_at is null and (exists (
    select 1 from public.company_robots cr join public.robots r on r.id = cr.robot_id
     where cr.company_id = p_company and cr.enabled and cr.status = 'active' and (not cr.is_trial or cr.trial_until is null or cr.trial_until > now())
       and (r.needs_cloud_1c or r.code = 'kaspi_1c' or regexp_replace(coalesce(r.calc_key, ''), '\d+$', '') in ('pack', 'diag', 'debts', 'poa', 'unpaid', 'orig', 'vyp', 'inv', 'akt', 'kas'))
       and not r.gift_1c)
    -- оплаченная подписка на объём (решение Жанны 24)
    or exists (select 1 from public.pay_volume_subs s where s.company_id = p_company and s.paid_until >= (now() at time zone 'Asia/Almaty')::date));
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

-- подписка на объём оплачена или изменена — подарок пересчитывается
create or replace function private.gift_sync_vol() returns trigger language plpgsql security definer set search_path to '' as $function$
begin
  perform private.gift_sync(case when tg_op = 'DELETE' then old.company_id else new.company_id end);
  return null;
end $function$;
revoke all on function private.gift_sync_vol() from public, anon, authenticated;
drop trigger if exists gift_sync on public.pay_volume_subs;
create trigger gift_sync after insert or delete or update of paid_until on public.pay_volume_subs for each row execute function private.gift_sync_vol();

-- подписка на объём кончилась (вчера или раньше за последнюю неделю) — подарок снимается, если других услуг 1С нет; каждый день 04:20 UTC
create or replace function private.gift_vol_tick() returns integer language plpgsql security definer set search_path to '' as $function$
declare v_today date := (now() at time zone 'Asia/Almaty')::date; r record; n integer := 0;
begin
  for r in select distinct company_id from public.pay_volume_subs where paid_until < v_today and paid_until >= v_today - 7 loop
    perform private.gift_sync(r.company_id); n := n + 1;
  end loop;
  return n;
end $function$;
revoke all on function private.gift_vol_tick() from public, anon, authenticated;
do $$ begin
  if exists (select 1 from cron.job where jobname = 'gift-vol-daily') then perform cron.unschedule('gift-vol-daily'); end if;
  perform cron.schedule('gift-vol-daily', '20 4 * * *', 'select private.gift_vol_tick()');
end $$;

-- фирмы, у которых уже оплачена подписка на объём, — подарок сейчас (разово при применении; повтор ничего не меняет)
do $$ declare r record; begin
  for r in select distinct company_id from public.pay_volume_subs where paid_until >= (now() at time zone 'Asia/Almaty')::date loop
    perform private.gift_sync(r.company_id);
  end loop;
end $$;
