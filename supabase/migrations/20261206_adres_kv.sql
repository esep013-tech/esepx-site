-- Квартира / офис к юридическому адресу (задача Жанны 06.12.2026 15:35, карточка docs/tasks/2026-12-06-adres-kv.md).
-- В госданных адрес бывает без квартиры/офиса. Тот, кто меняет реквизиты (req_edit), дописывает их сам: requisites.f.addr_suffix
-- (сохраняет firm_requisites_save вместе с остальными реквизитами; registry_apply / kgd_apply / kgd_card_save / stat_* меняют только свои ключи
-- в requisites.f — addr_suffix не трогают). Госадрес addr_legal остаётся как есть, сверка сравнивает только его.
-- Здесь: private.addr_full(адрес, суффикс) — «адрес, квартира 48»; в адресе уже есть квартира/офис/помещение или та же часть — адрес как есть
-- (то же в кабинете addrLegalFull и в _shared/addr.ts addrWithSuffix). Счёт ESEP: адрес продавца — с суффиксом.
-- pay_invoice_write — как в 20261204_oplata_2w.sql, изменена одна строка (адрес продавца). Идемпотентно.

create or replace function private.addr_full(p_addr text, p_sfx text)
 returns text language plpgsql immutable set search_path = '' as $function$
declare a text := btrim(coalesce(p_addr, '')); s text := btrim(regexp_replace(coalesce(p_sfx, ''), '\s+', ' ', 'g'));
begin
  s := btrim(regexp_replace(s, '^,\s*', ''));
  if a = '' then return null; end if;
  if s = '' then return a; end if;
  if exists (select 1 from unnest(string_to_array(a, ',')) x(p)
             where lower(btrim(x.p)) ~ '^(квартира|кв\.|кв\s*\d|офис|оф\.|оф\s*\d|нежилое помещение|помещение|пом\.|н\.\s?п\.|комната|ком\.)'
                or btrim(regexp_replace(regexp_replace(replace(lower(x.p), 'ё', 'е'), '[«»"''“”.,]', ' ', 'g'), '\s+', ' ', 'g'))
                 = btrim(regexp_replace(regexp_replace(replace(lower(s), 'ё', 'е'), '[«»"''“”.,]', ' ', 'g'), '\s+', ' ', 'g'))) then
    return a;
  end if;
  return a || ', ' || s;
end $function$;
revoke all on function private.addr_full(text, text) from public;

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
    'address', coalesce(private.addr_full(R -> 'f' ->> 'addr_legal', R -> 'f' ->> 'addr_suffix'), R -> 'f' ->> 'addr_fact'), 'bank', bk ->> 0, 'bik', bk ->> 1, 'iik', bk ->> 2,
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
  if (v_kind = 'renew' and exists (select 1 from public.invoices ro where ro.id = nullif(p ->> 'renew_of', '')::uuid and ro.payer_id = v_payer))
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
  -- счёт на доплату объёма — оплатить в своём месяце: срок не позже последнего дня месяца (после закрытия месяца он просрочен, см. pay_volume_close)
  if v_kind = 'upgrade' then v_due := greatest(v_today, least(v_due, v_to)); end if;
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

