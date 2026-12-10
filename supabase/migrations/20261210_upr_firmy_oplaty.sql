-- «Управление → Оплаты → Подписки»: все фирмы — подарок, оплачено, до какого числа, владелец, отборы
-- (карточка docs/tasks/2026-12-09-upravlenie-firmy-oplaty.md, ответы Жанны 09.12.2026) и кнопка «🎁 Дать в подарок»
-- роботу или фирме (решение Жанны 09.12.2026: отдельным фирмам, не через подарок пользователю).
-- Выходит вместе с dev/podarok-peredacha и после неё: нужна private.user_gift_origin. Без DROP.

-- Откуда текущая «Оплачено до» подключения. Подарок пользователю — тем же правилом, что при передаче фирмы
-- (private.user_gift_origin), остальное — по последней записи журнала оплат про этот робот:
--   user_gift — подарок пользователю; gift — подарок ESEP фирме/роботу (кнопка «🎁 Дать в подарок»);
--   invoice — оплачено счётом (ref — номер счёта); trial_end — по пробному периоду («Готов к работе», «Сделать платным»);
--   gift_off — подарок снят при передаче фирмы; manual — поставил администратор; old — дата без записи в журнале (до 04.12.2026); null — даты нет.
create or replace function private.paid_src(p_company uuid, p_robot uuid, p_date date, out src text, out ref text)
language plpgsql stable security definer set search_path = '' as $$
declare o record; l record;
begin
  src := null; ref := null;
  if p_date is null then return; end if;
  select * into o from private.user_gift_origin(p_company, p_robot, p_date);
  if o.is_gift then src := 'user_gift'; return; end if;
  for l in select pl.robot_id, pl.action, pl.after as a
             from public.pay_log pl
            where pl.company_id = p_company and pl.action in ('paid_until_edit', 'robot_on') and pl.after ? 'paid_until'
              and (pl.robot_id = p_robot or pl.robot_id is null)
            order by pl.id desc loop
    if l.robot_id is null then
      -- оплата счёта пишется по фирме целиком: считаем её, только если в счёте есть этот робот
      if not exists (select 1 from public.invoices i join public.invoice_lines il on il.invoice_id = i.id
                      where i.number = l.a->>'invoice' and il.company_id = p_company and il.robot_id = p_robot) then continue; end if;
      src := 'invoice'; ref := l.a->>'invoice'; return;
    end if;
    if coalesce((l.a->>'gift')::boolean, false) then src := 'gift'; ref := l.a->>'note'; return; end if;
    -- подарок снят при передаче фирмы (user_gift_owner_change)
    if coalesce((l.a->>'gift_off')::boolean, false) then src := 'gift_off'; return; end if;
    if coalesce((l.a->>'ready')::boolean, false) and l.a->>'basis' = 'trial' or coalesce((l.a->>'trial_paid')::boolean, false) then
      src := 'trial_end'; return;
    end if;
    src := 'manual'; return;
  end loop;
  src := 'old';
end $$;
revoke all on function private.paid_src(uuid, uuid, date) from public, anon, authenticated;

-- Подписки для «Управления»: прежние поля (на них опираются «Настройки» и «Подарок пользователю») + владелец, «моя»,
-- откуда дата, последняя оплата счётом, действующая скидка по акции. Только читает.
create or replace function public.admin_pay_subs()
returns jsonb language plpgsql stable security definer set search_path = '' as $$
begin
  if not private.is_admin() then raise exception 'Только для администратора ESEP'; end if;
  return coalesce((select jsonb_agg(jsonb_build_object(
      'company_id', cr.company_id, 'firm', co.name, 'bin', co.bin, 'robot_id', cr.robot_id, 'robot', rb.name,
      'status', cr.status, 'enabled', cr.enabled, 'is_trial', cr.is_trial, 'trial_until', cr.trial_until, 'gift', cr.gift,
      'paid_until', cr.paid_until, 'pay_by', private.pay_workday_le(cr.paid_until), 'paid_off_at', cr.paid_off_at,
      'calc_key', rb.calc_key, 'calc_tier', cr.calc_tier, 'autorenew', cr.autorenew,
      'owner_id', co.owner_id, 'owner', coalesce(nullif(pr.full_name, ''), pr.email), 'mine', co.owner_id = auth.uid(),
      'src', ps.src, 'src_ref', ps.ref,
      'gift_note', case when ps.src = 'user_gift' then ug.note end,
      'last_pay', lp.v, 'promo', pg.v)
      order by co.name, rb.sort_order)
    from public.company_robots cr
    join public.companies co on co.id = cr.company_id and co.archived_at is null
    join public.robots rb on rb.id = cr.robot_id
    left join public.profiles pr on pr.id = co.owner_id
    left join public.user_gifts ug on ug.user_id = co.owner_id
    left join lateral private.paid_src(cr.company_id, cr.robot_id, case when cr.gift then null else cr.paid_until end) ps on true
    left join lateral (
      select jsonb_build_object('paid_at', i.paid_at, 'number', i.number, 'id', i.id,
               'sum', (select sum(l2.sum) from public.invoice_lines l2 where l2.invoice_id = i.id and l2.company_id = cr.company_id and l2.robot_id = cr.robot_id),
               'firm_sum', (select sum(l3.sum) from public.invoice_lines l3 where l3.invoice_id = i.id and l3.company_id = cr.company_id)) as v
        from public.invoices i
       where i.paid_at is not null and i.cancelled_at is null
         and exists (select 1 from public.invoice_lines il where il.invoice_id = i.id and il.company_id = cr.company_id and il.robot_id = cr.robot_id)
       order by i.paid_at desc limit 1) lp on true
    left join lateral (
      select jsonb_build_object('pct', g.pct, 'title', p.title, 'use_until', g.use_until) as v
        from public.promotion_grants g join public.promotions p on p.id = g.promotion_id
       where g.company_id = cr.company_id and g.cancelled_at is null and g.used_at is null
         and (g.use_until is null or g.use_until >= (now() at time zone 'Asia/Almaty')::date)
         -- пустой список роботов — все платные, кроме «Продаж Kaspi Магазина в 1С» (как в акциях); подарочные контролёры — без скидки
         and (cr.robot_id = any(g.robot_ids)
              or (coalesce(cardinality(g.robot_ids), 0) = 0 and rb.code <> 'kaspi_1c' and rb.calc_key is not null and not cr.gift))
       order by g.pct desc limit 1) pg on true), '[]'::jsonb);
end $$;
revoke all on function public.admin_pay_subs() from public, anon;
grant execute on function public.admin_pay_subs() to authenticated, service_role;

-- «🎁 Дать в подарок»: «Оплачено до» роботу (p_robot) или всем роботам фирмы (p_robot = null) с отметкой подарка в журнале.
-- Дату ставит тот же admin_set_paid_until (включение после паузы, сообщение фирме); его записи журнала получают gift + note.
-- Если дата уже такая — в журнал пишется отметка подарка без смены даты. При передаче фирмы подарок ESEP снимается —
-- см. 20261210_upr_podarok_esep.sql. Пометка на уже стоящую дату пишется с «было» = та же дата: дата, поставленная
-- вручную или оплаченная счётом, при передаче остаётся (если её ставил подарок пользователю — правило идёт дальше по цепочке).
create or replace function public.admin_paid_gift_set(p_company uuid, p_robot uuid, p_date date, p_note text default 'подарок')
returns integer language plpgsql security definer set search_path = '' as $$
declare v_today date := (now() at time zone 'Asia/Almaty')::date; v_note text := nullif(btrim(coalesce(p_note, '')), ''); n integer; m integer := 0; r record; v_id bigint;
begin
  if not private.is_admin() then raise exception 'Только для администратора ESEP'; end if;
  if p_date is null or p_date < v_today then raise exception 'Подарок — дата «Оплачено до» не раньше сегодня'; end if;
  -- уже с этой датой: только отметка подарка (до вызова admin_set_paid_until, он такие строки пропускает)
  for r in select cr.robot_id from public.company_robots cr
            where cr.company_id = p_company and (p_robot is null or cr.robot_id = p_robot) and not cr.gift and cr.paid_until = p_date loop
    perform private.pay_log('paid_until_edit', p_company, r.robot_id, jsonb_build_object('paid_until', p_date),
                            jsonb_build_object('paid_until', p_date, 'gift', true, 'note', v_note, 'mark', true));
    m := m + 1;
  end loop;
  select coalesce(max(id), 0) into v_id from public.pay_log;        -- метим только записи этого вызова
  n := public.admin_set_paid_until(p_company, p_robot, p_date);   -- проверки фирмы, робота, контролёров 1С и даты — там
  update public.pay_log
     set after = after || jsonb_build_object('gift', true, 'note', v_note)
   where action = 'paid_until_edit' and at = now() and company_id = p_company and (p_robot is null or robot_id = p_robot)
     and id > v_id and user_id is not distinct from auth.uid() and after->>'paid_until' = p_date::text and not (after ? 'gift');
  return n + m;
end $$;
revoke all on function public.admin_paid_gift_set(uuid, uuid, date, text) from public, anon;
grant execute on function public.admin_paid_gift_set(uuid, uuid, date, text) to authenticated;
