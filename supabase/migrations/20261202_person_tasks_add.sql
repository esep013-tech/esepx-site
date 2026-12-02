-- 02.12.2026 (решение Жанны): новый человек фирмы — в задачи по этой фирме (галочка в приглашении, кнопка у человека).
-- Какие задачи: открытые, где есть эта фирма, — повторяющиеся или на несколько фирм; задачи роботов («Роботы ДД.ММ»)
-- и личные задачи администратора по одной фирме (например, «Подключить Kaspi-скрипт») — не трогаем.
-- Человек добавляется соисполнителем (co_ids): в общей задаче он видит только свои фирмы; повторы переносят co_ids сами.
alter table public.company_invites add column if not exists add_tasks boolean not null default true;

create or replace function private.person_tasks_add(p_user uuid, p_company uuid)
 returns jsonb language plpgsql security definer set search_path to '' as $f$
declare n int; titles jsonb;
begin
  with t as (
    select ut.id, ut.title from public.user_tasks ut
     where ut.status <> 'done'
       and exists (select 1 from public.user_task_firms f where f.task_id = ut.id and f.company_id = p_company)
       and ut.auto_key is null   -- задачи роботов (в т.ч. «Расчёты с контрагентами за месяц») — нет (решение Жанны 02.12.2026)
       and (ut.repeat_kind is not null or (select count(*) from public.user_task_firms f where f.task_id = ut.id) > 1)
       and ut.assignee_id <> p_user and not (p_user = any(coalesce(ut.co_ids, '{}')))),
  u as (update public.user_tasks ut set co_ids = array_append(coalesce(ut.co_ids, '{}'), p_user), updated_at = now() from t where ut.id = t.id returning t.title)
  select count(*), coalesce(jsonb_agg(title order by title), '[]') into n, titles from u;
  return jsonb_build_object('added', n, 'tasks', titles);
end $f$;

-- кнопка у человека: добавить в задачи по фирме (администратор ESEP или владелец / главбух / сопровождение фирмы)
create or replace function public.person_tasks_add(p_user uuid, p_company uuid)
 returns jsonb language plpgsql security definer set search_path to '' as $f$
begin
  if not (coalesce((select public.am_i_admin()), false) or exists (select 1 from public.memberships m where m.company_id = p_company and m.user_id = (select auth.uid()) and m.role::text in ('owner', 'chief_accountant', 'service'))) then
    raise exception 'Нет прав добавлять людей в задачи этой фирмы' using errcode = '42501';
  end if;
  if not exists (select 1 from public.memberships m where m.company_id = p_company and m.user_id = p_user) then
    raise exception 'Человек не состоит в этой фирме' using errcode = 'P0001';
  end if;
  return private.person_tasks_add(p_user, p_company);
end $f$;
grant execute on function public.person_tasks_add(uuid, uuid) to authenticated;

-- приглашение принято и галочка стояла — сразу в задачи
create or replace function private.invite_tasks_hook()
 returns trigger language plpgsql security definer set search_path to '' as $f$
begin
  if old.accepted_at is null and new.accepted_at is not null and new.accepted_by is not null and new.add_tasks then
    perform private.person_tasks_add(new.accepted_by, new.company_id);
  end if;
  return new;
exception when others then return new;
end $f$;
create or replace trigger invite_tasks_hook after update of accepted_at on public.company_invites for each row execute function private.invite_tasks_hook();
-- приглашение уже зарегистрированного человека принимается сразу при вставке
create or replace function private.invite_tasks_hook()
 returns trigger language plpgsql security definer set search_path to '' as $f$
begin
  if (tg_op = 'INSERT' or old.accepted_at is null) and new.accepted_at is not null and new.accepted_by is not null and new.add_tasks then
    perform private.person_tasks_add(new.accepted_by, new.company_id);
  end if;
  return new;
exception when others then return new;
end $f$;
create or replace trigger invite_tasks_hook_ins after insert on public.company_invites for each row execute function private.invite_tasks_hook();
