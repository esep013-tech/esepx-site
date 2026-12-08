-- 08.12.2026: сверка реквизитов («⟳ Сверить с госпорталами», заявка очереди mode = 'requisites') — не проверка отчётов.
-- firm_robot_overview: «последний запуск» робота фирмы (строка «Последняя проверка» на странице робота, порядок роботов)
-- не берёт задание robot_runs, созданное заявкой «только реквизиты» (uipath_queue.ref_id). Остальное — как было.
create or replace function public.firm_robot_overview(p_company uuid)
 returns jsonb
 language sql
 stable security definer
 set search_path to ''
as $function$
  select case when private.is_member(p_company) or private.is_admin() then coalesce((
    select jsonb_agg(jsonb_build_object(
      'robot_id', cr.robot_id,
      'run', (select jsonb_build_object('status', r.status, 'check_date', r.check_date, 'created_at', r.created_at, 'started_at', r.started_at, 'finished_at', r.finished_at, 'source', r.source)
                from public.robot_runs r where r.robot_id = cr.robot_id and p_company = any(r.company_ids)
                  and not exists (select 1 from public.uipath_queue q where q.ref_id = r.id and q.mode = 'requisites')
                order by r.created_at desc limit 1),
      'event', (select jsonb_build_object('id', e.id, 'title', e.title, 'body', left(e.body, 700), 'created_at', e.created_at, 'has_table', e.details is not null)
                from public.events e where e.robot_id = cr.robot_id and e.company_id = p_company and (e.run_id is not null or e.details is not null)
                order by e.created_at desc limit 1)))
    from public.company_robots cr where cr.company_id = p_company and cr.enabled and private.sees_robot(p_company, cr.robot_id)), '[]'::jsonb) else '[]'::jsonb end
$function$;

create index if not exists uipath_queue_ref_id_idx on public.uipath_queue (ref_id) where ref_id is not null;

notify pgrst, 'reload schema';
