-- 04.12.2026 — оплата роботов: исправления по проверке кода, этап 2, круг 3 (карточка docs/tasks/2026-12-04-oplata.md).
-- Применять после 20261204_oplata_2d.sql. Идемпотентно. Одинаково в esep-test и esep-cabinet.
-- 1. Чужой лицевой счёт: БИН фирмы уникален на стороне базы; зачёт и «Лицевой счёт» — только по плательщику, привязанному к фирме пользователя
--    (payers.company_id + право «Оплата»), а не по совпадению БИН; привязать существующего плательщика с историей к фирме нельзя.
-- 2. Подтверждение оплаты (администратором и автоматически при 0 ₸) переводит в платные только роботов из строк счёта.
-- 3. Автоподтверждение помечается в счёте (invoices.auto_paid) и в журнале (confirm: after.auto).

-- ===== 1а. БИН фирмы — один на весь кабинет =====
-- Понятная ошибка при добавлении фирмы и при смене БИН (кабинет показывает текст с «БИН» как есть).
create or replace function private.company_bin_unique() returns trigger language plpgsql security definer set search_path = '' as $function$
begin
  if coalesce(btrim(new.bin), '') <> '' and exists (select 1 from public.companies c where c.bin = new.bin and c.id <> new.id) then
    raise exception 'Фирма с таким БИН уже есть в ESEP — попросите владельца пригласить вас' using errcode = '23505';
  end if;
  return new;
end $function$;
revoke all on function private.company_bin_unique() from public, anon, authenticated;
drop trigger if exists company_bin_unique on public.companies;
create trigger company_bin_unique before insert or update of bin on public.companies for each row execute function private.company_bin_unique();

-- Уникальный индекс — только если повторов нет (в боевой 27 фирм — 27 разных БИН, проверено 04.12.2026). Есть повторы — индекс не создаётся,
-- выводится предупреждение со списком; триггер выше всё равно не даст завести новый повтор. Проверка: select bin, count(*) from public.companies where coalesce(btrim(bin), '') <> '' group by bin having count(*) > 1;
do $$
declare v text;
begin
  if exists (select 1 from pg_indexes where schemaname = 'public' and indexname = 'companies_bin_uq') then return; end if;
  select string_agg(bin || ' ×' || n, ', ') into v from (select bin, count(*) n from public.companies where coalesce(btrim(bin), '') <> '' group by bin having count(*) > 1) q;
  if v is not null then
    raise warning 'companies_bin_uq не создан: повторы БИН — %', v;
  else
    create unique index companies_bin_uq on public.companies(bin) where coalesce(btrim(bin), '') <> '';
  end if;
end $$;

-- ===== 1б. Пометка автоподтверждения =====
alter table public.invoices add column if not exists auto_paid boolean not null default false;   -- закрыт лицевым счётом, подтверждён автоматически

-- ===== 2. «Сделать платным»: по умолчанию — вся фирма (кнопка администратора), из подтверждения оплаты — только роботы из счёта =====
drop function if exists private.trial_make_paid(uuid);
create or replace function private.trial_make_paid(p_company uuid, p_robots uuid[] default null)
 returns void language plpgsql security definer set search_path = '' as $function$
declare v_ended timestamptz;
begin
  if p_robots is not null then
    -- оплачены только эти роботы: снимаем с них пробный; «Оплачено до» им ставит pay_confirm по строкам счёта
    update public.company_robots set is_trial = false, trial_until = null,
           enabled = case when status = 'active' then true else enabled end
     where company_id = p_company and is_trial and robot_id = any(p_robots);
    -- другие пробные роботы фирмы остаются пробными, пробный период фирмы идёт дальше (trials_tick их выключит в срок)
    if exists (select 1 from public.company_robots where company_id = p_company and is_trial) then return; end if;
  end if;
  -- когда закончился пробный (ещё идёт — сейчас): скидка «после пробного» — только если это в срок акции
  select min(coalesce(ended_at, now())) into v_ended from public.robot_trials where company_id = p_company and paid_at is null;
  update public.robot_trials set paid_at = now(), ended_at = coalesce(ended_at, now())
   where company_id = p_company and paid_at is null;
  if found then perform private.promo_after_trial(p_company, v_ended); end if;
  if p_robots is null then
    -- настроенные пробные роботы становятся платными и снова работают; ненастроенные остаются в «Ждут настройки»
    update public.company_robots set is_trial = false, trial_until = null,
           enabled = case when status = 'active' then true else enabled end
     where company_id = p_company and is_trial;
  end if;
end $function$;
revoke all on function private.trial_make_paid(uuid, uuid[]) from public, anon, authenticated;

create or replace function public.admin_trial_make_paid(p_company uuid)
 returns void language plpgsql security definer set search_path = '' as $function$
begin
  if not private.is_admin() then raise exception 'Только для администратора ESEP'; end if;
  perform private.trial_make_paid(p_company, null);
end $function$;
revoke all on function public.admin_trial_make_paid(uuid) from public, anon;
grant execute on function public.admin_trial_make_paid(uuid) to authenticated, service_role;

-- «Оплата пришла» (тело из 20261204_oplata_2d.sql): пробные — только роботы из строк счёта; в журнале — auto и примечание
create or replace function private.pay_confirm(p_invoice uuid, p_amount numeric, p_paid_at date, p_note text default null)
 returns jsonb language plpgsql security definer set search_path = '' as $function$
declare i public.invoices; v_take numeric; v_gr text; v_pay uuid; v_alloc numeric; v_paid numeric; v_left numeric; f record; a record; kid uuid; v_names text; v_until date; v_wait text;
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
  perform private.pay_log('confirm', null, null, jsonb_build_object('paid_sum', i.paid_sum), jsonb_build_object('invoice', i.number, 'amount', p_amount, 'paid_sum', v_paid, 'over', greatest(0, p_amount - v_alloc), 'auto', i.auto_paid, 'note', nullif(btrim(p_note), '')));
  return jsonb_build_object('status', 'paid', 'paid_sum', v_paid, 'over', greatest(0, p_amount - v_alloc), 'auto', i.auto_paid);
end $function$;
revoke all on function private.pay_confirm(uuid, numeric, date, text) from public, anon, authenticated;

-- запись счёта (тело из 20261204_oplata_2d.sql): привязка плательщика и зачёт — по payers.company_id; пометка автоподтверждения
create or replace function public.pay_invoice_write(p jsonb)
 returns jsonb language plpgsql security definer set search_path = '' as $function$
declare
  v_user uuid := nullif(p ->> 'user_id', '')::uuid; v_kind text := coalesce(p ->> 'kind', 'manual'); v_today date := (now() at time zone 'Asia/Almaty')::date;
  s record; sc record; R jsonb; bk jsonb; v_seller jsonb; v_payer uuid; pj jsonb := p -> 'payer'; v_bin text; v_year integer; v_n integer; v_num text;
  v_inv uuid; v_due date; l jsonb; v_total numeric := 0; v_dup text; v_from date; v_to date; c uuid; v_months integer := coalesce((p ->> 'months')::integer, 1);
  v_sig text; v_old record; v_grants uuid[]; v_n2 integer; v_bal numeric; v_credit numeric := 0; v_pc uuid;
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

-- ===== 1в. «Лицевой счёт» клиенту — только плательщики, привязанные к его фирмам (тело из 20261204_oplata_2c.sql) =====
create or replace function public.my_balances()
 returns jsonb language plpgsql stable security definer set search_path = '' as $function$
begin
  return coalesce((select jsonb_agg(jsonb_build_object('payer_id', py.id, 'name', py.name, 'bin', py.bin, 'balance', private.payer_balance(py.id),
      'moves', (select jsonb_agg(m order by m.at desc) from (select bm.at, bm.amount, bm.kind, bm.note, i.number as invoice
                  from public.payer_balance_moves bm left join public.invoices i on i.id = bm.invoice_id
                 where bm.payer_id = py.id order by bm.at desc limit 30) m)) order by py.name)
    from public.payers py
   where exists (select 1 from public.payer_balance_moves bm where bm.payer_id = py.id)
     and py.company_id is not null and public.firm_can(py.company_id, 'pay')), '[]'::jsonb);
end $function$;
revoke all on function public.my_balances() from public, anon;
grant execute on function public.my_balances() to authenticated, service_role;

-- Проверка после применения (esep-test):
--   select indexname from pg_indexes where indexname = 'companies_bin_uq';                       -- есть (или warning с повторами)
--   insert into public.companies(name, bin, owner_id) values ('x', '<БИН существующей фирмы>', auth.uid());   -- «Фирма с таким БИН уже есть в ESEP…»
--   select pg_get_function_identity_arguments('private.trial_make_paid'::regproc);              -- p_company uuid, p_robots uuid[]
