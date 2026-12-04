-- 04.12.2026 — оплата роботов, этап 2: исправления по проверке кода (карточка docs/tasks/2026-12-04-oplata.md, «Проверка кода — этап 2»).
-- Применять после 20261204_oplata_2.sql. Идемпотентно (create or replace, if not exists; разовая отметка — по ключу в private.settings).
-- 1) отмена автосчёта = «Не продлевать», повторного автосчёта на тот же период нет;
-- 2) скидка по акции закрепляется за счётом при выставлении (reserved_invoice_id), снимается при отмене и просрочке, при оплате — used;
-- 3) подключение Kaspi → 1С не берём с фирм, где робот уже работал до этапа 2 (company_robots.setup_paid);
-- 4) проверка плательщика в реестре: лимит атомарно (10 в минуту, 50 в сутки), в payers — только при выставлении счёта;
-- мелкие: видимость счёта на несколько фирм, два одинаковых открытых счёта, платёжки (5 на счёт, размер и тип — из хранилища, уведомление не чаще раза в 10 минут).

-- ===== 1. Колонки =====
alter table public.promotion_grants add column if not exists reserved_invoice_id uuid references public.invoices(id) on delete set null;
alter table public.company_robots add column if not exists setup_paid boolean not null default false;   -- разовое подключение (Kaspi → 1С) оплачено или было до этапа 2

-- разово: Kaspi → 1С, подключённые до выпуска этапа 2, считаются с оплаченным подключением
do $$ begin
  if not exists (select 1 from private.settings where k = 'pay_setup_paid_marked') then
    update public.company_robots cr set setup_paid = true
      from public.robots r where r.id = cr.robot_id and r.code = 'kaspi_1c' and not cr.setup_paid;
    insert into private.settings(k, v) values ('pay_setup_paid_marked', to_char(now(), 'YYYY-MM-DD'));
  end if;
end $$;

-- ===== 2. Запись счёта: одинаковый открытый счёт — вернуть его; скидка по акции закрепляется за счётом =====
create or replace function public.pay_invoice_write(p jsonb)
 returns jsonb language plpgsql security definer set search_path = '' as $function$
declare
  v_user uuid := nullif(p ->> 'user_id', '')::uuid; v_kind text := coalesce(p ->> 'kind', 'manual'); v_today date := (now() at time zone 'Asia/Almaty')::date;
  s record; sc record; R jsonb; bk jsonb; v_seller jsonb; v_payer uuid; pj jsonb := p -> 'payer'; v_bin text; v_year integer; v_n integer; v_num text;
  v_inv uuid; v_due date; l jsonb; v_total numeric := 0; v_dup text; v_from date; v_to date; c uuid; v_months integer := coalesce((p ->> 'months')::integer, 1);
  v_sig text; v_old record; v_grants uuid[]; v_n2 integer;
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
  -- два одинаковых открытых счёта не выставляем (две вкладки, двойной щелчок): тот же плательщик, тот же набор, тот же период — отдаём существующий
  v_bin := regexp_replace(coalesce(pj ->> 'bin', ''), '\D', '', 'g');
  perform pg_advisory_xact_lock(hashtext('pay_invoice_write'));   -- счета выставляются по одному: проверки дублей ниже без гонок
  v_sig := (select string_agg(k, ',' order by k) from (select (x ->> 'company_id') || ':' || coalesce(x ->> 'robot_id', '') || ':' || coalesce(x ->> 'kind', '') || ':' || coalesce(x ->> 'period_from', '') as k
              from jsonb_array_elements(p -> 'lines') x) q);
  select i.id, i.number, i.total, i.due_on into v_old from public.invoices i
   where i.status in ('issued', 'partly') and i.payer ->> 'bin' = v_bin and i.months = v_months
     and (select string_agg(k, ',' order by k) from (select l2.company_id || ':' || coalesce(l2.robot_id::text, '') || ':' || l2.kind || ':' || coalesce(l2.period_from::text, '') as k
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
  -- скидка по акции закрепляется за этим счётом (один грант — один открытый счёт); снимается при отмене и просрочке, при оплате — used
  v_grants := array(select distinct (x ->> 'grant_id')::uuid from jsonb_array_elements(p -> 'lines') x where nullif(x ->> 'grant_id', '') is not null);
  if coalesce(array_length(v_grants, 1), 0) > 0 then
    update public.promotion_grants set reserved_invoice_id = v_inv
     where id = any(v_grants) and used_at is null and cancelled_at is null and reserved_invoice_id is null;
    get diagnostics v_n2 = row_count;
    if v_n2 < array_length(v_grants, 1) then raise exception 'Скидка по акции уже в другом счёте — обновите страницу'; end if;
  end if;
  insert into public.pay_log(user_id, action, company_id, before, after)
  select v_user, case when v_kind = 'renew' then 'invoice_renew' else 'invoice_create' end, c2, null,
         jsonb_build_object('invoice', v_num, 'total', v_total, 'months', v_months)
    from (select distinct (x ->> 'company_id')::uuid as c2 from jsonb_array_elements(p -> 'lines') x) q;
  return jsonb_build_object('id', v_inv, 'number', v_num, 'total', v_total, 'due_on', v_due);
end $function$;
revoke all on function public.pay_invoice_write(jsonb) from public, anon, authenticated;
grant execute on function public.pay_invoice_write(jsonb) to service_role;

-- ===== 3. Статус счёта меняется → скидка по акции и подключение =====
-- отменён или просрочен — скидка свободна для нового счёта; оплачен — скидка использована, разовое подключение оплачено
create or replace function private.pay_inv_status() returns trigger language plpgsql security definer set search_path = '' as $function$
begin
  if new.status in ('cancelled', 'expired') then
    update public.promotion_grants set reserved_invoice_id = null where reserved_invoice_id = new.id and used_at is null;
  elsif new.status = 'paid' then
    update public.promotion_grants set used_invoice_id = coalesce(used_invoice_id, new.id), used_at = coalesce(used_at, now())
     where reserved_invoice_id = new.id;
    update public.company_robots cr set setup_paid = true
      from public.invoice_lines l join public.robots r on r.code = 'kaspi_1c'
     where l.invoice_id = new.id and l.kind = 'setup' and cr.company_id = l.company_id and cr.robot_id = r.id;
  end if;
  return new;
end $function$;
revoke all on function private.pay_inv_status() from public, anon, authenticated;
drop trigger if exists pay_inv_status on public.invoices;
create trigger pay_inv_status after update of status on public.invoices for each row when (old.status is distinct from new.status) execute function private.pay_inv_status();

-- ===== 4. Отмена: автосчёт → «Не продлевать» по его роботам (иначе cron выставит снова) =====
create or replace function public.pay_invoice_cancel(p_id uuid)
 returns void language plpgsql security definer set search_path = '' as $function$
declare i public.invoices; f record;
begin
  select * into i from public.invoices where id = p_id for update;
  if i.id is null or not public.pay_inv_visible(p_id) then
    raise exception 'Счёт не найден или нет доступа';
  end if;
  if i.status not in ('issued', 'expired') or i.paid_sum > 0 then raise exception 'Отменить можно только неоплаченный счёт'; end if;
  update public.invoices set status = 'cancelled', cancelled_at = now(), cancelled_by = auth.uid() where id = p_id;
  insert into public.pay_log(user_id, action, company_id, after)
  select auth.uid(), 'invoice_cancel', c, jsonb_build_object('invoice', i.number) from (select distinct company_id as c from public.invoice_lines where invoice_id = p_id) q;
  if i.kind = 'renew' then
    for f in select l.company_id, string_agg(distinct rb.name, ', ') as names
               from public.invoice_lines l join public.robots rb on rb.id = l.robot_id
              where l.invoice_id = p_id and l.kind = 'sub' group by l.company_id loop
      update public.company_robots cr set autorenew = false
        from public.invoice_lines l where l.invoice_id = p_id and l.kind = 'sub' and cr.company_id = f.company_id and cr.company_id = l.company_id and cr.robot_id = l.robot_id;
      insert into public.pay_log(user_id, action, company_id, after) values (auth.uid(), 'autorenew', f.company_id, jsonb_build_object('autorenew', false, 'invoice', i.number));
      insert into public.events(company_id, title, body, severity, status, details)
      values (f.company_id, 'Автопродление выключено',
              'Счёт на продление ' || i.number || ' отменён. Автопродление выключено: ' || f.names || '. Включить можно на странице «Оплата» — «Продлевать автоматически».',
              'info', 'new', jsonb_build_object('kind', 'pay_sub', 'step', 'autorenew_off', 'invoice', i.number));
    end loop;
  end if;
end $function$;
revoke all on function public.pay_invoice_cancel(uuid) from public, anon;
grant execute on function public.pay_invoice_cancel(uuid) to authenticated, service_role;

-- ===== 5. Автопродление: отменённый автосчёт на этот период тоже исключает новый =====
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
                                and (ni.status <> 'cancelled' or ni.kind = 'renew') and nl.period_to > cr.paid_until)
           group by i.id, i.payer, i.payer_id, i.months) q), '[]'::jsonb);
end $function$;
revoke all on function public.pay_renew_due(date) from public, anon, authenticated;
grant execute on function public.pay_renew_due(date) to service_role;

-- ===== 6. Видимость счёта =====
-- целиком: администратор ESEP, кто выставил, участники фирмы-плательщика (с правом «Оплата»);
-- участники других фирм счёта — только строки своих фирм и итог по ним, без названий и БИН чужих фирм
create or replace function private.pay_inv_full(p_invoice uuid)
 returns boolean language sql stable security definer set search_path = '' as $function$
  select private.is_admin() or exists (select 1 from public.invoices i left join public.payers py on py.id = i.payer_id
                                        where i.id = p_invoice and (i.created_by = auth.uid() or (py.company_id is not null and public.firm_can(py.company_id, 'pay'))));
$function$;
revoke all on function private.pay_inv_full(uuid) from public, anon, authenticated;

create or replace function public.pay_inv_visible(p_invoice uuid)
 returns boolean language sql stable security definer set search_path = '' as $function$
  select private.pay_inv_full(p_invoice) or exists (select 1 from public.invoice_lines l where l.invoice_id = p_invoice and public.firm_can(l.company_id, 'pay'));
$function$;
revoke all on function public.pay_inv_visible(uuid) from public, anon;
grant execute on function public.pay_inv_visible(uuid) to authenticated, service_role;

-- счета фирм пользователя и счета, где его фирма — плательщик или он их выставил (администратор ESEP видит все счета в «Управлении» — admin_invoices)
create or replace function public.my_invoices()
 returns jsonb language plpgsql stable security definer set search_path = '' as $function$
begin
  return coalesce((select jsonb_agg(x order by x ->> 'created_at' desc) from (
    select jsonb_build_object('id', i.id, 'number', i.number, 'kind', i.kind, 'status', i.status, 'issued_on', i.issued_on, 'due_on', i.due_on,
      'period_from', i.period_from, 'period_to', i.period_to, 'months', i.months, 'total', i.total, 'paid_sum', i.paid_sum, 'created_at', i.created_at,
      'payer_name', i.payer ->> 'name', 'payer_bin', i.payer ->> 'bin', 'partial', not v.full,
      'part_total', case when v.full then null else (select sum(l.sum) from public.invoice_lines l where l.invoice_id = i.id and public.firm_can(l.company_id, 'pay')) end,
      'firms', (select jsonb_agg(distinct co.name) from public.invoice_lines l join public.companies co on co.id = l.company_id
                 where l.invoice_id = i.id and (v.full or public.firm_can(l.company_id, 'pay'))),
      'proofs', (select count(*) from public.payment_proofs pp where pp.invoice_id = i.id),
      'proof_new', (select count(*) from public.payment_proofs pp where pp.invoice_id = i.id and pp.status = 'new')) as x
    from public.invoices i
    cross join lateral (select (i.created_by = auth.uid() or exists (select 1 from public.payers py where py.id = i.payer_id and py.company_id is not null and public.firm_can(py.company_id, 'pay'))) as full) v
   where v.full or exists (select 1 from public.invoice_lines l where l.invoice_id = i.id and public.firm_can(l.company_id, 'pay'))) q), '[]'::jsonb);
end $function$;
revoke all on function public.my_invoices() from public, anon;
grant execute on function public.my_invoices() to authenticated, service_role;

create or replace function public.pay_invoice_get(p_id uuid)
 returns jsonb language plpgsql stable security definer set search_path = '' as $function$
declare i public.invoices; s record; v_full boolean;
begin
  if not public.pay_inv_visible(p_id) then raise exception 'Счёт не найден или нет доступа'; end if;
  v_full := private.pay_inv_full(p_id);
  select * into i from public.invoices where id = p_id;
  select kaspi_qr, kaspi_link into s from public.pay_settings where id = 1;
  return to_jsonb(i) - 'onec_sale_key' - 'onec_sale_at' - 'created_by' - 'cancelled_by'
    || jsonb_build_object('kaspi_qr', s.kaspi_qr, 'kaspi_link', s.kaspi_link, 'partial', not v_full,
       'part_total', case when v_full then null else (select sum(l.sum) from public.invoice_lines l where l.invoice_id = p_id and public.firm_can(l.company_id, 'pay')) end,
       'lines', (select jsonb_agg(jsonb_build_object('company_id', l.company_id, 'firm', co.name, 'firm_bin', co.bin, 'robot_id', l.robot_id, 'kind', l.kind,
                  'title', l.title, 'period_from', l.period_from, 'period_to', l.period_to, 'days', l.days, 'days_in_month', l.days_in_month,
                  'price', l.price, 'calc_pct', l.calc_pct, 'promo_pct', l.promo_pct, 'promo_sum', l.promo_sum, 'gift', l.gift, 'full', l.full_sum, 'sum', l.sum) order by co.name, l.id)
                 from public.invoice_lines l join public.companies co on co.id = l.company_id
                where l.invoice_id = p_id and (v_full or public.firm_can(l.company_id, 'pay'))),
       'proofs', coalesce((select jsonb_agg(jsonb_build_object('id', pp.id, 'path', pp.path, 'file_name', pp.file_name, 'size', pp.size, 'at', pp.uploaded_at,
                  'status', pp.status, 'note', pp.note) order by pp.uploaded_at) from public.payment_proofs pp where pp.invoice_id = p_id), '[]'::jsonb),
       'can_pay', v_full or exists (select 1 from public.invoice_lines l where l.invoice_id = p_id and public.firm_can(l.company_id, 'pay')));
end $function$;
revoke all on function public.pay_invoice_get(uuid) from public, anon;
grant execute on function public.pay_invoice_get(uuid) to authenticated, service_role;

-- платёжку и отмену может тот, кто видит счёт (в т. ч. участник фирмы-плательщика)
create or replace function public.pay_proof_path_ok(p_name text, p_write boolean)
 returns boolean language plpgsql stable security definer set search_path = '' as $function$
declare v_id uuid; v_st text;
begin
  begin v_id := split_part(p_name, '/', 1)::uuid; exception when others then return false; end;
  select status into v_st from public.invoices where id = v_id;
  if v_st is null then return false; end if;
  if p_write then return v_st in ('issued', 'partly', 'expired') and public.pay_inv_visible(v_id); end if;
  return public.pay_inv_visible(v_id);
end $function$;
revoke all on function public.pay_proof_path_ok(text, boolean) from public, anon;
grant execute on function public.pay_proof_path_ok(text, boolean) to authenticated, service_role;

-- ===== 7. Платёжка: не больше 5 на счёт; размер и тип — из хранилища; администратору — не чаще раза в 10 минут на счёт =====
create or replace function public.pay_proof_add(p_invoice uuid, p_path text, p_name text, p_size integer, p_mime text)
 returns uuid language plpgsql security definer set search_path = '' as $function$
declare i public.invoices; v_id uuid; a record; kid uuid; n_firms integer; o record; v_size bigint; v_mime text; v_recent boolean;
begin
  select * into i from public.invoices where id = p_invoice for update;
  if i.id is null or not public.pay_inv_visible(p_invoice) then
    raise exception 'Счёт не найден или нет доступа';
  end if;
  if i.status not in ('issued', 'partly', 'expired') then raise exception 'Счёт уже оплачен или отменён'; end if;
  if split_part(coalesce(p_path, ''), '/', 1) <> p_invoice::text then raise exception 'Файл не от этого счёта'; end if;
  select id into v_id from public.payment_proofs where path = p_path;
  if v_id is not null then return v_id; end if;
  if (select count(*) from public.payment_proofs where invoice_id = p_invoice) >= 5 then raise exception 'К счёту уже прикреплено 5 платёжек — больше нельзя. Если нужна замена, напишите ESEP'; end if;
  -- размер и тип — то, что записало хранилище, а не то, что прислал браузер
  select so.metadata into o from storage.objects so where so.bucket_id = 'pay-proofs' and so.name = p_path;
  if not found then raise exception 'Файл не загрузился — попробуйте ещё раз'; end if;
  v_size := nullif(o.metadata ->> 'size', '')::bigint; v_mime := lower(coalesce(o.metadata ->> 'mimetype', ''));
  if v_size is null or v_size <= 0 or v_size > 5242880 then raise exception 'Файл — до 5 МБ'; end if;
  if v_mime not in ('application/pdf', 'image/jpeg', 'image/png') then raise exception 'Платёжка — PDF, JPG или PNG'; end if;
  v_recent := exists (select 1 from public.payment_proofs where invoice_id = p_invoice and uploaded_at > now() - interval '10 minutes');
  insert into public.payment_proofs(invoice_id, path, file_name, size, mime, uploaded_by)
  values (p_invoice, p_path, left(coalesce(nullif(btrim(p_name), ''), 'платёжка'), 200), v_size, v_mime, auth.uid())
  returning id into v_id;
  select count(distinct company_id) into n_firms from public.invoice_lines where invoice_id = p_invoice;
  insert into public.pay_log(user_id, action, company_id, after)
  select auth.uid(), 'proof_upload', c, jsonb_build_object('invoice', i.number) from (select distinct company_id as c from public.invoice_lines where invoice_id = p_invoice) q;
  if v_recent then return v_id; end if;   -- по этому счёту администратору уже писали в последние 10 минут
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

-- ===== 8. Проверка плательщика в реестре: лимит атомарно — 10 в минуту и 50 в сутки на пользователя (функция registry) =====
create or replace function public.pay_payer_hit(p_user uuid)
 returns text language plpgsql security definer set search_path = '' as $function$
declare n_min integer; n_day integer;
begin
  if coalesce(auth.role(), '') <> 'service_role' and current_user not in ('postgres', 'service_role', 'supabase_admin') then raise exception 'Нет доступа'; end if;
  perform pg_advisory_xact_lock(hashtext('pay_payer_hit:' || p_user));
  select count(*) filter (where at > now() - interval '1 minute'), count(*) into n_min, n_day
    from public.pay_payer_hits where user_id = p_user and at > now() - interval '1 day';
  if n_day >= 50 then return 'day'; end if;
  if n_min >= 10 then return 'minute'; end if;
  insert into public.pay_payer_hits(user_id) values (p_user);
  delete from public.pay_payer_hits where at < now() - interval '2 days';
  return 'ok';
end $function$;
revoke all on function public.pay_payer_hit(uuid) from public, anon, authenticated;
grant execute on function public.pay_payer_hit(uuid) to service_role;

-- Проверка после применения (esep-test):
--   select count(*) filter (where setup_paid) from public.company_robots cr join public.robots r on r.id = cr.robot_id and r.code = 'kaspi_1c';
--   select tgname from pg_trigger where tgname = 'pay_inv_status';
