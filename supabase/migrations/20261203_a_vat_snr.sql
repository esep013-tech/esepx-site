-- 03.12.2026 — «Контроль порога НДС и упрощёнки» (решение Жанны): предел упрощённой декларации — часть робота порога НДС, один робот.
-- Код робота vat_threshold не меняется, меняется только название (как в кабинете).
-- Расчёт оборота: функция robot-1c (vatCheck) теперь берёт и фирмы на упрощёнке (tax_regime = 'simplified');
-- сравнение с порогом (10 000 МРП, ОУР без НДС) и пределом (600 000 МРП, упрощёнка) — в кабинете.
-- Идемпотентно: повторный запуск ничего не меняет.

update public.robots
   set name = 'Контроль порога НДС и упрощёнки'
 where code = 'vat_threshold'
   and name is distinct from 'Контроль порога НДС и упрощёнки';

-- Отбор фирм «(ОУР и не плательщик НДС) или упрощёнка» — в пересчёте по своим фирмам (↻ «Обновить» на «Главной») и в учёте работы робота.
-- private.vat_check_kick и public.vat_check_now не меняются (в kick — адрес своего проекта; vat_check_now берёт любую свою фирму, отбор делает robot-1c).
-- Ежедневный запуск (cron vat-threshold-daily → private.vat_check_kick(null)) — robot-1c сам выбирает фирмы, упрощёнка уже в его отборе.

create or replace function public.vat_check_mine() returns jsonb language plpgsql security definer set search_path to '' as $function$
declare me uuid := (select auth.uid()); f record; n int := 0;
begin
  if me is null then raise exception 'Войдите в кабинет'; end if;
  for f in select c.id from public.companies c join public.memberships m on m.company_id = c.id and m.user_id = me
           where c.archived_at is null and ((c.tax_regime = 'general' and c.vat_payer = false) or c.tax_regime = 'simplified') and c.onec_url is not null limit 100 loop
    perform private.vat_check_kick(f.id); n := n + 1;
  end loop;
  return jsonb_build_object('firms', n);
end $function$;

create or replace function private.vat_work() returns trigger language plpgsql security definer set search_path to '' as $function$
declare v_robot uuid;
begin
  if new.vat_turnover_at is distinct from old.vat_turnover_at and new.vat_turnover_err is null and new.vat_turnover is not null
     and ((new.tax_regime = 'general' and new.vat_payer = false) or new.tax_regime = 'simplified') and new.archived_at is null then
    select id into v_robot from public.robots where code = 'vat_threshold';
    if v_robot is not null then
      insert into public.robot_work(company_id, robot_id, task, day, minutes)
      values (new.id, v_robot, 'vat', (new.vat_turnover_at at time zone 'Asia/Qyzylorda')::date, (select human_minutes from public.robots where id = v_robot))
      on conflict do nothing;
    end if;
  end if;
  return new;
end $function$;
