-- 04.12.2026 — оплата: мелкое по проверке кода, этап 2, круг 5 (карточка docs/tasks/2026-12-04-oplata.md).
-- Применять после 20261204_oplata_2w.sql. Идемпотентно. Одинаково в esep-test и esep-cabinet.
-- Ключ «уже посчитано» (акт сверки, счёт поставщика): пока первый вызов с этим ключом не ответил (открыта квитанция pay_volume_holds),
-- второй получает busy — функция ждёт и спрашивает снова (_shared/pay_volume.ts), а не проходит без счёта.
-- Проверка строки месяца и ключа идёт под for update строки pay_volume (p_write), так что два вызова не проскочат одновременно.

-- тело из 20261204_oplata_2w.sql + busy
create or replace function private.pay_vol_state(p_company uuid, p_fn text, p_qty integer, p_write boolean, p_key text default null, p_force boolean default false, p_hold boolean default false)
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
    -- тот же ключ ещё «в работе» (первый вызов не ответил — квитанция не закрыта): второй ждёт, а не проходит бесплатно (проверка кода, круг 5)
    if exists (select 1 from public.pay_volume_holds h where h.company_id = p_company and h.fn = p_fn and h.month = v_month and h.key = p_key) then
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
    -- резерв до ответа функции: подтверждается или возвращается pay_volume_done; не дождались (функцию оборвал лимит времени) — вернёт проверка через 15 минут
    if p_hold then insert into public.pay_volume_holds(company_id, fn, month, qty, key) values (p_company, p_fn, v_month, p_qty, p_key) returning id into v_hold; end if;
  end if;
  return jsonb_build_object('ok', true, 'hold', v_hold, 'on', v_on, 'used', coalesce(v.used, 0), 'limit', v.paid_limit, 'paid', v.paid_tier is not null,
    'left', case when v.paid_tier is null then null when v.paid_limit is null then null else greatest(0, v.paid_limit - coalesce(v.used, 0)) end,
    'tier_name', v.tiers -> v.paid_tier::integer ->> 'n');
end $function$;
revoke all on function private.pay_vol_state(uuid, text, integer, boolean, text, boolean, boolean) from public, anon, authenticated;
