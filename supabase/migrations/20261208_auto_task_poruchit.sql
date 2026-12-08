-- «Поручить…» в задаче кабинета (карточка docs/tasks/2026-12-08-avtozadachi-stolbik.md, решение Жанны 08.12.2026 — вариант Б).
-- Кнопка создаёт обычную задачу (task_save + task_set_co, как окно «Новая задача»), а эта таблица связывает её
-- со строками (фирмами) задачи кабинета. Задача кабинета у всех остаётся как есть; у строки фирмы — «поручено: Имя».
-- Галочка в поручении задачу кабинета не отмечает: строка уходит сама, когда кабинет узнает новый срок ЭЦП / «принят» / отчёт сдан,
-- или её отмечают галочкой в самой задаче кабинета.
-- Права: связать может только постановщик поручения и только по фирмам, которые есть в поручении и где он сам состоит
-- (task_save уже проверил, что исполнитель — из этих фирм). Таблицу напрямую не читает никто — только функции.

create table if not exists public.auto_task_orders (
  task_id    uuid not null references public.user_tasks(id) on delete cascade,
  auto_id    text not null,                 -- id задачи кабинета из my_auto_tasks: eds, fno:<форма>:<период>, stat, ls:<дата>
  company_id uuid not null references public.companies(id) on delete cascade,
  item_key   text not null,                 -- ключ строки (auto_marks.key / event_marks.item_key)
  created_by uuid not null,
  created_at timestamptz not null default now(),
  primary key (task_id, company_id, item_key)
);
create index if not exists auto_task_orders_item on public.auto_task_orders (company_id, item_key);
alter table public.auto_task_orders enable row level security;
revoke all on public.auto_task_orders from anon, authenticated;

create or replace function public.auto_task_order(p_task uuid, p_auto text, p_items jsonb)
returns integer
language plpgsql
security definer
set search_path to ''
as $function$
declare me uuid := (select auth.uid()); t record; n int;
begin
  select * into t from public.user_tasks where id = p_task;
  if t.id is null or me is null or t.created_by <> me then raise exception 'Связать поручение может только тот, кто его поставил'; end if;
  if coalesce(p_auto, '') !~ '^(eds|stat|fno:[^:]{1,40}:[^:]{1,40}|ls:\d{4}-\d{2}-\d{2})$' then raise exception 'Неверная задача кабинета'; end if;
  if jsonb_typeof(p_items) is distinct from 'array' or jsonb_array_length(p_items) > 300 then raise exception 'Неверный список фирм'; end if;
  insert into public.auto_task_orders(task_id, auto_id, company_id, item_key, created_by)
  select p_task, p_auto, (i->>'company_id')::uuid, left(i->>'key', 200), me
    from jsonb_array_elements(p_items) i
   where (i->>'company_id') ~ '^[0-9a-f-]{36}$' and coalesce(i->>'key', '') <> ''
     and exists (select 1 from public.user_task_firms f where f.task_id = p_task and f.company_id = (i->>'company_id')::uuid)
     and exists (select 1 from public.memberships m where m.company_id = (i->>'company_id')::uuid and m.user_id = me)
  on conflict do nothing;
  get diagnostics n = row_count;
  return n;
end $function$;
revoke all on function public.auto_task_order(uuid, text, jsonb) from public, anon;
grant execute on function public.auto_task_order(uuid, text, jsonb) to authenticated;

-- my_auto_tasks: у строки фирмы — given: поручения по ней (id задачи, имена исполнителя и соисполнителей, сделано ли).
-- Видят все, у кого эта строка задачи кабинета (люди фирмы); только имена. Открыть поручение кабинет даёт, только если оно есть в «моих задачах».
-- Тело my_auto_tasks есть только в базе — вставка фрагмента между 'who', who и ) order by due nulls last; повтор заменяет фрагмент;
-- нет места, чужое поле между опорами или тело не собралось — notice, без ошибки. Кабинет без given/also работает (|| []).
do $$
declare d text; cur text; a text := '''who'', who'; g text := ') order by due nulls last'; i int; j int;
  frag text := ', ''given'', (select coalesce(jsonb_agg(jsonb_build_object(''id'', ut.id, ''done'', ut.status = ''done'','
    || ' ''n'', (select string_agg(coalesce(nullif(btrim(p.full_name), ''''), ''Без имени''), '', '' order by p.id = ut.assignee_id desc, p.full_name)'
    || '        from public.profiles p where p.id = ut.assignee_id or p.id = any(ut.co_ids))) order by o.created_at desc), ''[]''::jsonb)'
    || '   from public.auto_task_orders o join public.user_tasks ut on ut.id = o.task_id'
    || '  where o.company_id = rows.company_id and o.item_key = rows.k and o.auto_id = rows.id)';
begin
  select pg_get_functiondef(p.oid) into d from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'public' and p.proname = 'my_auto_tasks' limit 1;
  if d is null then raise notice 'my_auto_tasks: функция не найдена — пропущено'; return; end if;
  i := position(a in d); j := position(g in d);
  if i = 0 or j = 0 or j < i then raise notice 'my_auto_tasks: не найдено место для given — пропущено'; return; end if;
  -- между опорами — пусто или наш прежний фрагмент 'given'; иное не вырезаем (замечание контролёра 08.12)
  cur := btrim(substr(d, i + length(a), j - i - length(a)), E' \n\t\r');
  if cur <> '' and cur not like ', ''given''%' then raise notice 'my_auto_tasks: между опорами чужое поле — given не поставлено'; return; end if;
  d := left(d, i + length(a) - 1) || frag || substr(d, j);
  begin execute d;
  exception when others then raise notice 'my_auto_tasks: given не поставлено — %', sqlerrm; end;
end $$;
