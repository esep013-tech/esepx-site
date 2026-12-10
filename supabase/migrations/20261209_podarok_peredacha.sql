-- Подарок ESEP не переходит при передаче фирмы (решение Жанны 09.12.2026 15:13, карточка 2026-12-09-podarok-peredacha.md):
-- «Если Ирина передаст свои компании другому, то подарок аннулируется». «Роботов без даты оплаты быть не должно, после окончания срока роботы встают на паузу».
-- Сменился владелец фирмы (transfer_ownership, transfer_ownership_many или любой другой путь), у прежнего владельца действует подарок (user_gifts):
--   даты «Оплачено до», поставленные подарком, снимаются — становятся датой передачи (дальше по обычным правилам: напоминание, пауза при auto_off);
--   если до подарка была оплаченная дата позже сегодняшней — возвращается она; даты, оплаченные деньгами, не трогаются;
--   если у нового владельца свой действующий подарок — ставится его дата.
-- В журнал оплат — «paid_until_edit» с отметкой gift_off; фирме — сообщение «оплатите роботов в «Оплате»».
-- Тела transfer_ownership* не меняются: отдельный триггер AFTER UPDATE OF owner_id. Без DROP.

-- Откуда дата «Оплачено до» у подключения: подарок или нет.
-- Идём по журналу оплат от свежих записей: подряд идущие записи подарка (paid_until_edit с user_gift) — подарок;
-- первая же запись оплаты (robot_on по счёту с этим роботом, ручная дата администратора) — дата оплачена не подарком.
-- is_gift — текущая дата p_date поставлена подарком; before — до какой даты робот оплачен не подарком: дата до подарка
-- или срок счёта, оплаченного уже под подарком на меньший срок (что позже; null — не оплачен).
create or replace function private.user_gift_origin(p_company uuid, p_robot uuid, p_date date, out is_gift boolean, out before date)
language plpgsql stable security definer set search_path = '' as $$
declare l record; v_money date; v_paid date;
begin
  is_gift := false; before := null;
  if p_date is null then return; end if;
  for l in select pl.robot_id, pl.action, pl.at, pl.before as b, pl.after as a
             from public.pay_log pl
            where pl.company_id = p_company and pl.action in ('paid_until_edit', 'robot_on') and pl.after ? 'paid_until'
              and (pl.robot_id = p_robot or pl.robot_id is null)
            order by pl.id desc loop
    if l.robot_id is null then
      -- оплата счёта пишется по фирме целиком: считаем её, только если в счёте есть этот робот; срок — конец строк счёта по роботу
      select max(il.period_to) into v_paid from public.invoices i join public.invoice_lines il on il.invoice_id = i.id
       where i.number = l.a->>'invoice' and il.company_id = p_company and il.robot_id = p_robot and il.kind in ('sub', 'gift');
      if v_paid is null then continue; end if;
      -- оплата, пришедшая после подарка, но на меньший срок, подарочную дату не ставила (pay_confirm берёт greatest):
      -- цепочку не обрывает, её срок запоминаем как «оплачено деньгами до»
      if not is_gift and v_paid < p_date then v_money := greatest(v_money, v_paid); continue; end if;
      exit;
    end if;
    -- подарок: отметка user_gift; «Готов к работе» по подарку владельца (basis = gift); или дата, поставленная кнопкой
    -- «Оплачено до — всем фирмам пользователя» в первой редакции (через admin_set_paid_until, без отметки) — рядом в той же транзакции запись user_gift с той же датой
    if coalesce((l.a->>'user_gift')::boolean, false) is not true and coalesce(l.a->>'basis', '') <> 'gift'
       and not (l.action = 'paid_until_edit' and exists (select 1 from public.pay_log g where g.action = 'user_gift' and g.at = l.at
                                                          and g.after->>'paid_until' = l.a->>'paid_until')) then exit; end if;
    if not is_gift then
      if (l.a->>'paid_until')::date is distinct from p_date then exit; end if;   -- последняя запись подарка не про текущую дату
      is_gift := true;
    end if;
    before := (l.b->>'paid_until')::date;
  end loop;
  if not is_gift then before := null; return; end if;
  before := greatest(before, v_money);   -- вернуть: оплаченное деньгами, дата до подарка или (ниже) сегодня — что позже
end $$;
revoke all on function private.user_gift_origin(uuid, uuid, date) from public, anon, authenticated;

create or replace function private.user_gift_owner_change()
returns trigger language plpgsql security definer set search_path = '' as $$
declare v_today date := (now() at time zone 'Asia/Almaty')::date; v_old date; v_new date; r record; o record; v_to date;
        names text[] := '{}'; s record;
begin
  if new.owner_id is not distinct from old.owner_id then return null; end if;
  select g.paid_until into v_old from public.user_gifts g where g.user_id = old.owner_id and g.paid_until >= v_today;
  if v_old is null then return null; end if;                                -- у прежнего владельца подарка нет — ничего не трогаем
  select g.paid_until into v_new from public.user_gifts g where g.user_id = new.owner_id and g.paid_until >= v_today;

  for r in select cr.robot_id, cr.paid_until, rb.name, cr.enabled and cr.status = 'active' as works
             from public.company_robots cr join public.robots rb on rb.id = cr.robot_id
            where cr.company_id = new.id and not cr.gift and not cr.is_trial and cr.paid_until >= v_today
            order by rb.sort_order loop
    select * into o from private.user_gift_origin(new.id, r.robot_id, r.paid_until);
    if not o.is_gift then continue; end if;                                 -- оплачено деньгами — не трогаем
    v_to := case when o.before > v_today then o.before else v_today end;   -- оплаченная до подарка дата или дата передачи
    if v_new is not null and v_new > v_to then v_to := v_new; end if;       -- у нового владельца свой подарок
    if v_to = r.paid_until then continue; end if;
    update public.company_robots
       set paid_until = v_to,
           -- конец сегодня: о нём сообщает сообщение ниже, повторное «последний день для оплаты» не нужно
           paid_warned7_at = case when v_to = v_today then now() end,
           paid_warned1_at = case when v_to = v_today then now() end
     where company_id = new.id and robot_id = r.robot_id;
    perform private.pay_log('paid_until_edit', new.id, r.robot_id, jsonb_build_object('paid_until', r.paid_until),
                            jsonb_build_object('paid_until', v_to, 'gift_off', true)
                              || case when v_to = v_new then jsonb_build_object('user_gift', true) else '{}'::jsonb end);
    if v_to = v_today and r.works then names := names || r.name; end if;   -- в сообщении — только работающие роботы
  end loop;

  -- отключённые роботы, чья дата сохранена до повторного подключения (pay_keep), — та же замена
  for r in select k.robot_id, k.paid_until from private.pay_keep k where k.company_id = new.id and k.paid_until >= v_today loop
    select * into o from private.user_gift_origin(new.id, r.robot_id, r.paid_until);
    if not o.is_gift then continue; end if;
    v_to := case when o.before > v_today then o.before else v_today end;
    if v_new is not null and v_new > v_to then v_to := v_new; end if;
    if v_to = r.paid_until then continue; end if;
    update private.pay_keep set paid_until = v_to where company_id = new.id and robot_id = r.robot_id;
    perform private.pay_log('paid_until_edit', new.id, r.robot_id, jsonb_build_object('paid_until', r.paid_until),
                            jsonb_build_object('paid_until', v_to, 'gift_off', true, 'kept', true)
                              || case when v_to = v_new then jsonb_build_object('user_gift', true) else '{}'::jsonb end);
  end loop;

  if array_length(names, 1) > 0 then
    select * into s from public.pay_settings where id = 1;
    insert into public.events(company_id, title, body, severity, status, details)
    values (new.id, 'Подарок ESEP не переходит при передаче фирмы',
            'Фирма «' || new.name || '» передана новому владельцу. Подарок ESEP был у прежнего владельца и при передаче фирмы не переходит: '
              || 'роботы оплачены только по сегодняшний день, ' || to_char(v_today, 'DD.MM.YYYY') || ': ' || array_to_string(names, ', ') || '. '
              || 'Чтобы роботы работали дальше, оплатите роботов в разделе «Оплата».'
              || case when coalesce(s.auto_off, false) then ' Без оплаты с ' || to_char(v_today + 1, 'DD.MM.YYYY') || ' роботы встанут на паузу; отчёты сохранятся.' else '' end,
            'warning', 'new', jsonb_build_object('kind', 'pay_sub', 'step', 'gift_off', 'paid_until', v_today));
  end if;
  return null;
end $$;
revoke all on function private.user_gift_owner_change() from public, anon, authenticated;

create or replace trigger zz_user_gift_owner after update of owner_id on public.companies
  for each row when (old.owner_id is distinct from new.owner_id) execute function private.user_gift_owner_change();

-- Повторное подключение робота (дата из pay_keep, её возвращает pay_guard при INSERT): подарочная дата возвращается только
-- если подарок ещё действует у нынешнего владельца (её ставит zz_user_gift следом). Иначе — дата, оплаченная деньгами
-- (до подарка или счёт под подарком на меньший срок, правило user_gift_origin), или пусто — как у нового подключения.
-- Закрывает: подарок → удалить робота → подарок снят (правилом или передачей фирмы) → подключить снова → бесплатная дата.
-- Порядок BEFORE INSERT по имени: pay_guard → zz_pay_keep_gift → zz_user_gift (подарок нынешнего владельца). Без DROP.
-- Пробные строки (start_firm_trial) тоже проверяются: иначе подарочная дата вернулась бы под пробным и осталась после «Сделать платным».
-- Вернулась прошедшая дата (не пробный, подарка нет) — робот не включается: «ждёт оплаты» (enabled = false, paid_off_at).
create or replace function private.pay_keep_gift_check()
returns trigger language plpgsql security definer set search_path = '' as $$
declare o record; v_cur date; v_today date := (now() at time zone 'Asia/Almaty')::date;
begin
  if new.paid_until is null then return new; end if;
  select g.paid_until into v_cur from public.companies c join public.user_gifts g on g.user_id = c.owner_id
   where c.id = new.company_id and g.paid_until >= v_today;
  if v_cur is not null and v_cur >= new.paid_until then return new; end if;  -- подарок нынешнего владельца действует и не короче
  select * into o from private.user_gift_origin(new.company_id, new.robot_id, new.paid_until);
  if o.is_gift then
    perform private.pay_log('paid_until_edit', new.company_id, new.robot_id, jsonb_build_object('paid_until', new.paid_until),
                            jsonb_build_object('paid_until', o.before, 'gift_keep_off', true));
    new.paid_until := o.before;                                              -- null — оплаты не было: как новое подключение
    if o.before is null then new.paid_off_at := null; end if;
    new.paid_warned7_at := null; new.paid_warned1_at := null;
  end if;
  -- прошедшая дата (оплаченная деньгами или до подарка): робот не включается с ней — ждёт оплаты; пробный работает по своему сроку
  if new.paid_until < v_today and not coalesce(new.is_trial, false) and not coalesce(new.gift, false)
     and (v_cur is null or v_cur < v_today) then
    new.enabled := false; new.paid_off_at := coalesce(new.paid_off_at, now());
  end if;
  return new;
end $$;
revoke all on function private.pay_keep_gift_check() from public, anon, authenticated;
create or replace trigger zz_pay_keep_gift before insert on public.company_robots
  for each row execute function private.pay_keep_gift_check();
