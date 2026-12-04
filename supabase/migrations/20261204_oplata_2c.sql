-- 04.12.2026 — оплата роботов, этап 2: исправления по проверке кода, круг 2 (карточка, «Проверка кода — этап 2, круг 2»).
-- Применять после 20261204_oplata_2b.sql. Идемпотентно.
-- • лицевой счёт засчитывается только своему плательщику (БИН = БИН фирмы с правом «Оплата» у выставляющего; автосчёт — тому же плательщику);
--   «Лицевой счёт» на «Оплате» — только плательщики своих фирм; существующего плательщика запрос не переписывает;
-- • подтверждение просроченного счёта не даёт вторую скидку по акции; зачёт просроченного счёта возвращается сам и берётся снова при подтверждении;
-- • отменить счёт целиком — только выставивший, люди фирмы-плательщика, администратор;
-- • смена ступени — в журнале «tier_set»; журнал движений лицевого счёта неизменяем; setup_paid — только Kaspi → 1С, которые реально работали.

-- ===== 1. Колонки и защита журнала движений =====
alter table public.invoices add column if not exists credit_returned boolean not null default false;   -- зачёт вернулся на лицевой счёт (просрочка или отмена)
alter table public.payer_balance_moves drop constraint if exists payer_balance_moves_payer_id_fkey;
alter table public.payer_balance_moves add constraint payer_balance_moves_payer_id_fkey foreign key (payer_id) references public.payers(id) on delete restrict;
alter table public.payer_balance_moves drop constraint if exists payer_balance_moves_invoice_id_fkey;
alter table public.payer_balance_moves add constraint payer_balance_moves_invoice_id_fkey foreign key (invoice_id) references public.invoices(id) on delete restrict;
alter table public.payer_balance_moves drop constraint if exists payer_balance_moves_payment_id_fkey;
alter table public.payer_balance_moves add constraint payer_balance_moves_payment_id_fkey foreign key (payment_id) references public.payments(id) on delete restrict;
create or replace function private.pay_moves_lock() returns trigger language plpgsql set search_path = '' as $function$
begin
  raise exception 'Движения лицевого счёта не меняются и не удаляются — проведите исправление новой записью';
end $function$;
revoke all on function private.pay_moves_lock() from public, anon, authenticated;
drop trigger if exists pay_moves_lock on public.payer_balance_moves;
create trigger pay_moves_lock before update or delete on public.payer_balance_moves for each row execute function private.pay_moves_lock();

-- ===== 2. setup_paid: только Kaspi → 1С, которые реально работали (разово; оплаченные подключения не трогаем) =====
do $$ begin
  if not exists (select 1 from private.settings where k = 'pay_setup_paid_fixed') then
    update public.company_robots cr set setup_paid = false
      from public.robots r
     where r.id = cr.robot_id and r.code = 'kaspi_1c' and cr.setup_paid
       and not (cr.status = 'active' and not cr.is_trial
                and (cr.activated_at is not null or cr.paid_until is not null
                     or exists (select 1 from public.robot_runs rr where rr.robot_id = cr.robot_id and cr.company_id = any(rr.company_ids) and rr.status = 'done')))
       and not exists (select 1 from public.invoice_lines l join public.invoices i on i.id = l.invoice_id and i.status = 'paid'
                        where l.company_id = cr.company_id and l.kind = 'setup');
    insert into private.settings(k, v) values ('pay_setup_paid_fixed', to_char(now(), 'YYYY-MM-DD'));
  end if;
end $$;

-- ===== 3. Статус счёта: отмена и просрочка возвращают скидку и зачёт (тело из 20261204_oplata_2fix.sql) =====
create or replace function private.pay_inv_status() returns trigger language plpgsql security definer set search_path = '' as $function$
begin
  if new.status in ('cancelled', 'expired') then
    update public.promotion_grants set reserved_invoice_id = null where reserved_invoice_id = new.id and used_at is null;
    -- зачёт с лицевого счёта возвращается один раз (просрочка, потом отмена — второй раз не возвращается)
    if coalesce(new.credit, 0) > 0 and not new.credit_returned then
      insert into public.payer_balance_moves(payer_id, amount, kind, invoice_id, note, created_by)
      values (new.payer_id, new.credit, 'unapplied', new.id, 'Счёт ' || new.number || case when new.status = 'expired' then ' просрочен' else ' отменён' end || ' — зачёт возвращён', auth.uid());
      update public.invoices set credit_returned = true where id = new.id;
    end if;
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

-- ===== 4. Запись счёта (тело из 20261204_oplata_2b.sql): зачёт только своему плательщику, плательщик не переписывается =====
create or replace function public.pay_invoice_write(p jsonb)
 returns jsonb language plpgsql security definer set search_path = '' as $function$
declare
  v_user uuid := nullif(p ->> 'user_id', '')::uuid; v_kind text := coalesce(p ->> 'kind', 'manual'); v_today date := (now() at time zone 'Asia/Almaty')::date;
  s record; sc record; R jsonb; bk jsonb; v_seller jsonb; v_payer uuid; pj jsonb := p -> 'payer'; v_bin text; v_year integer; v_n integer; v_num text;
  v_inv uuid; v_due date; l jsonb; v_total numeric := 0; v_dup text; v_from date; v_to date; c uuid; v_months integer := coalesce((p ->> 'months')::integer, 1);
  v_sig text; v_old record; v_grants uuid[]; v_n2 integer; v_bal numeric; v_credit numeric := 0;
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
  -- существующего плательщика не переписываем данными из запроса: название и адрес — только при первом создании
  on conflict (bin) do update set company_id = coalesce(public.payers.company_id, excluded.company_id), updated_at = now()
  returning id into v_payer;
  -- лицевой счёт плательщика: остаток засчитывается в этот счёт автоматически (ответ Жанны 19)
  perform 1 from public.payers where id = v_payer for update;
  v_bal := private.payer_balance(v_payer);
  -- зачёт — только своему плательщику: БИН плательщика = БИН фирмы, где у выставляющего право «Оплата»; автосчёт — тому же плательщику, что в оплаченном счёте
  if (v_kind = 'renew' and exists (select 1 from public.invoices ro where ro.id = nullif(p ->> 'renew_of', '')::uuid and ro.payer_id = v_payer))
     or (v_user is not null and exists (select 1 from public.companies c where c.bin = v_bin and c.archived_at is null and private.user_can_pay(v_user, c.id))) then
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
  if v_credit > 0 then
    insert into public.payer_balance_moves(payer_id, amount, kind, invoice_id, note, created_by)
    values (v_payer, -v_credit, 'applied', v_inv, 'Зачтено в счёт ' || v_num, v_user);
  end if;
  return jsonb_build_object('id', v_inv, 'number', v_num, 'total', v_total - v_credit, 'credit', v_credit, 'due_on', v_due);
end $function$;
revoke all on function public.pay_invoice_write(jsonb) from public, anon, authenticated;
grant execute on function public.pay_invoice_write(jsonb) to service_role;

-- ===== 5. Отмена (тело из 20261204_oplata_2b.sql): только тот, кто видит счёт целиком =====
create or replace function public.pay_invoice_cancel(p_id uuid)
 returns void language plpgsql security definer set search_path = '' as $function$
declare i public.invoices; f record;
begin
  select * into i from public.invoices where id = p_id for update;
  -- отменить счёт целиком может только тот, кто видит его целиком: выставивший, люди фирмы-плательщика, администратор ESEP
  if i.id is null or not private.pay_inv_full(p_id) then
    raise exception 'Счёт не найден или нет доступа';
  end if;
  if i.status not in ('issued', 'expired') or i.paid_sum > 0 then raise exception 'Отменить можно только неоплаченный счёт'; end if;
  update public.invoices set status = 'cancelled', cancelled_at = now(), cancelled_by = auth.uid() where id = p_id;
  -- зачёт с лицевого счёта возвращает триггер pay_inv_status (один раз — и при отмене, и при просрочке)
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

-- ===== 6. Подтверждение (тело из 20261204_oplata_2b.sql): скидка по акции — одна, зачёт просроченного счёта берётся снова =====
create or replace function public.admin_pay_confirm(p_invoice uuid, p_amount numeric, p_paid_at date, p_note text default null)
 returns jsonb language plpgsql security definer set search_path = '' as $function$
declare i public.invoices; v_take numeric; v_gr text; v_pay uuid; v_alloc numeric; v_paid numeric; v_left numeric; f record; a record; kid uuid; v_names text; v_until date; v_wait text;
begin
  if not private.is_admin() then raise exception 'Только для администратора ESEP'; end if;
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
   where g.used_at is null and (g.reserved_invoice_id = i.id or g.reserved_invoice_id is null)
     and g.id in (select grant_id from public.invoice_lines where invoice_id = i.id and grant_id is not null);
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

-- ===== 7. Лицевой счёт клиенту — только плательщики его фирм (тело из 20261204_oplata_2b.sql) =====
create or replace function public.my_balances()
 returns jsonb language plpgsql stable security definer set search_path = '' as $function$
begin
  return coalesce((select jsonb_agg(jsonb_build_object('payer_id', py.id, 'name', py.name, 'bin', py.bin, 'balance', private.payer_balance(py.id),
      'moves', (select jsonb_agg(m order by m.at desc) from (select bm.at, bm.amount, bm.kind, bm.note, i.number as invoice
                  from public.payer_balance_moves bm left join public.invoices i on i.id = bm.invoice_id
                 where bm.payer_id = py.id order by bm.at desc limit 30) m)) order by py.name)
    from public.payers py
   where exists (select 1 from public.payer_balance_moves bm where bm.payer_id = py.id)
     and exists (select 1 from public.companies c where c.bin = py.bin and c.archived_at is null and public.firm_can(c.id, 'pay'))), '[]'::jsonb);
end $function$;
revoke all on function public.my_balances() from public, anon;
grant execute on function public.my_balances() to authenticated, service_role;

-- ===== 8. Ступень объёма — в журнале отдельным действием tier_set =====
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
  perform private.pay_log('tier_set', p_company, p_robot, jsonb_build_object('calc_tier', v_old), jsonb_build_object('calc_tier', p_tier));
end $function$;
revoke all on function public.admin_set_calc_tier(uuid, uuid, integer) from public, anon;
grant execute on function public.admin_set_calc_tier(uuid, uuid, integer) to authenticated, service_role;

create or replace function public.pay_tier_set(p_company uuid, p_robot uuid, p_tier integer)
 returns void language plpgsql security definer set search_path = '' as $function$
declare v_old smallint;
begin
  if not public.firm_can(p_company, 'pay') then raise exception 'Нет права оплачивать роботов этой фирмы'; end if;
  if p_tier is null or p_tier < 0 or p_tier > 9 then raise exception 'Ступень объёма'; end if;
  select calc_tier into v_old from public.company_robots where company_id = p_company and robot_id = p_robot;
  if not found then raise exception 'Робот к фирме не подключён'; end if;
  if v_old = p_tier then return; end if;
  update public.company_robots set calc_tier = p_tier where company_id = p_company and robot_id = p_robot;
  perform private.pay_log('tier_set', p_company, p_robot, jsonb_build_object('calc_tier', v_old), jsonb_build_object('calc_tier', p_tier));
end $function$;
revoke all on function public.pay_tier_set(uuid, uuid, integer) from public, anon;
grant execute on function public.pay_tier_set(uuid, uuid, integer) to authenticated, service_role;

-- Проверка после применения (esep-test):
--   select tgname from pg_trigger where tgname in ('pay_moves_lock', 'pay_inv_status');
--   select count(*) filter (where setup_paid) from public.company_robots cr join public.robots r on r.id = cr.robot_id and r.code = 'kaspi_1c';
