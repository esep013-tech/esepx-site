-- Подключение бухгалтера: доработка после контролёра (09.12.2026, карточка 2026-12-09-podklyuchenie-buhgaltera.md)
-- 1) Подарок не уменьшает дату «Оплачено до»: ставится только там, где даты нет или она раньше подарочной; пробных и подарочных контролёров не трогает.
-- 2) Владелец фирмы меняется только через transfer_ownership: прежний companies_owner_guard (security definer) видел current_user = владелец функции
--    и пропускал прямой update owner_id от клиента. Добавлен второй сторож с правами вызывающего (существующий не меняется).
-- 3) pay_guard: робот, снова подключённый к фирме владельца с действующим подарком, не останавливается «оплатите» из-за старой даты —
--    дату подарка сразу после этого ставит триггер zz_user_gift.

-- сколько подключений получат дату (для подтверждения на экране)
create or replace function public.admin_user_gift_preview(p_user uuid, p_date date)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
begin
  if not private.is_admin() then raise exception 'Только для администратора ESEP'; end if;
  return (select jsonb_build_object(
      'firms', (select count(*) from public.companies c where c.owner_id = p_user and c.archived_at is null),
      'set', count(*) filter (where not cr.is_trial and (cr.paid_until is null or cr.paid_until < p_date)),
      'later', count(*) filter (where not cr.is_trial and cr.paid_until >= p_date),
      'trial', count(*) filter (where cr.is_trial))
    from public.company_robots cr join public.companies c on c.id = cr.company_id
   where c.owner_id = p_user and c.archived_at is null and not cr.gift);
end $$;

create or replace function public.admin_user_gift_set(p_user uuid, p_date date, p_note text default 'подарок')
returns jsonb language plpgsql security definer set search_path = '' as $$
declare v_today date := (now() at time zone 'Asia/Almaty')::date; g record; c record; r record; n_f integer := 0; n_r integer := 0;
        v_who text; v_back boolean; names text[]; v_days integer; v_note text := nullif(btrim(coalesce(p_note, '')), '');
begin
  if not private.is_admin() then raise exception 'Только для администратора ESEP'; end if;
  select coalesce(nullif(full_name, ''), email) into v_who from public.profiles where id = p_user;
  if v_who is null then raise exception 'Пользователь не найден'; end if;
  if p_date is not null and (p_date < v_today or p_date > v_today + 1100) then raise exception 'Проверьте дату «Оплачено до»: не раньше сегодня и не дальше трёх лет'; end if;
  select * into g from public.user_gifts where user_id = p_user;
  if p_date is null then
    delete from public.user_gifts where user_id = p_user;
    if g.user_id is not null then
      perform private.pay_log('user_gift', null, null, jsonb_build_object('paid_until', g.paid_until, 'note', g.note),
                              jsonb_build_object('user_id', p_user, 'user', v_who, 'paid_until', null));
    end if;
    return jsonb_build_object('firms', 0, 'robots', 0, 'removed', g.user_id is not null);
  end if;
  insert into public.user_gifts(user_id, paid_until, note, set_by, set_at)
  values (p_user, p_date, v_note, auth.uid(), now())
  on conflict (user_id) do update set paid_until = excluded.paid_until, note = excluded.note, set_by = excluded.set_by, set_at = excluded.set_at;
  select coalesce(max(remind_days), 7) into v_days from public.pay_settings where id = 1;
  for c in select id, name from public.companies where owner_id = p_user and archived_at is null order by name loop
    n_f := n_f + 1; names := '{}';
    -- только где даты нет или она раньше подарочной; пробные и подарочные контролёры — как есть
    for r in select cr.robot_id, cr.paid_until, cr.paid_off_at, cr.enabled, rb.name
               from public.company_robots cr join public.robots rb on rb.id = cr.robot_id
              where cr.company_id = c.id and not cr.gift and not cr.is_trial and (cr.paid_until is null or cr.paid_until < p_date)
              order by rb.sort_order loop
      v_back := r.paid_off_at is not null;
      update public.company_robots
         set paid_until = p_date, paid_warned7_at = null, paid_warned1_at = null,
             enabled = case when v_back then true else enabled end,
             paid_off_at = case when v_back then null else paid_off_at end
       where company_id = c.id and robot_id = r.robot_id;
      perform private.pay_log('paid_until_edit', c.id, r.robot_id, jsonb_build_object('paid_until', r.paid_until),
                              jsonb_build_object('paid_until', p_date, 'user_gift', true) || case when v_back then jsonb_build_object('resumed', true) else '{}'::jsonb end);
      if r.enabled or v_back then names := names || r.name; end if;
      n_r := n_r + 1;
    end loop;
    if array_length(names, 1) > 0 then
      insert into public.events(company_id, title, body, severity, status, details)
      values (c.id, 'Роботы оплачены до ' || to_char(p_date, 'DD.MM.YYYY'),
              'Подписка на роботов по фирме «' || c.name || '» оплачена до ' || to_char(p_date, 'DD.MM.YYYY') || ': ' || array_to_string(names, ', ') || '. '
                || 'За ' || v_days || ' дн. до конца придёт напоминание. Дата — во вкладке «Роботы и отчёты».',
              'info', 'new', jsonb_build_object('kind', 'pay_sub', 'step', 'paid', 'paid_until', p_date));
    end if;
  end loop;
  perform private.pay_log('user_gift', null, null,
                          case when g.user_id is not null then jsonb_build_object('paid_until', g.paid_until, 'note', g.note) end,
                          jsonb_build_object('user_id', p_user, 'user', v_who, 'paid_until', p_date, 'note', v_note, 'firms', n_f, 'robots', n_r));
  return jsonb_build_object('firms', n_f, 'robots', n_r);
end $$;

revoke all on function public.admin_user_gift_preview(uuid, date) from public, anon;
grant execute on function public.admin_user_gift_preview(uuid, date) to authenticated;

-- сторож владельца с правами вызывающего: клиент (роль authenticated/anon) не меняет owner_id напрямую
create or replace function private.companies_owner_lock()
returns trigger language plpgsql security invoker set search_path = '' as $$
begin
  if new.owner_id is distinct from old.owner_id and current_user in ('authenticated', 'anon')
     and coalesce(current_setting('esep.owner_transfer', true), '') <> '1' then
    raise exception 'Владелец меняется только через «Передать права владельца».';
  end if;
  return new;
end $$;
create or replace trigger companies_owner_lock before update of owner_id on public.companies
  for each row execute function private.companies_owner_lock();

-- pay_guard (как в 20261204_oplata_1.sql) + исключение для фирмы владельца с действующим подарком
create or replace function private.pay_guard() returns trigger language plpgsql security definer set search_path = '' as $function$
declare k record; v_today date := (now() at time zone 'Asia/Almaty')::date; v_name text;
begin
  if tg_op = 'INSERT' and new.paid_until is null then
    delete from private.pay_keep where company_id = new.company_id and robot_id = new.robot_id returning * into k;
    if k.paid_until is not null then new.paid_until := k.paid_until; new.paid_off_at := k.paid_off_at; end if;
  end if;
  if new.enabled and not new.gift and new.paid_until is not null and new.paid_until < v_today
     and (tg_op = 'INSERT' or not old.enabled)
     and auth.uid() is not null and not private.is_admin()
     and coalesce((select auto_off from public.pay_settings where id = 1), false)
     -- подарок пользователю (09.12.2026): дату подарка сразу ставит триггер zz_user_gift
     and not (not coalesce(new.is_trial, false) and exists (select 1 from public.companies c join public.user_gifts g on g.user_id = c.owner_id
                                                            where c.id = new.company_id and g.paid_until >= v_today)) then
    select name into v_name from public.robots where id = new.robot_id;
    raise exception 'Робот «%»: подписка закончилась % — оплатите, чтобы включить робота', coalesce(v_name, ''), to_char(new.paid_until, 'DD.MM.YYYY')
      using errcode = 'P0001';
  end if;
  return new;
end $function$;
revoke all on function private.pay_guard() from public, anon, authenticated;
