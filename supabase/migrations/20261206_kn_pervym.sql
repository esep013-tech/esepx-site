-- «⟳ Сверить с госпорталами»: «Мониторинг КН» (только реквизиты) — раньше «Статистики» той же фирмы (замечание Жанны 06.12.2026:
-- КГД главнее, первой отработала «Статистика»). Порядок очереди: плановые (schedule) — как раньше, первыми; дальше по времени заявки,
-- но ручная «Статистика» фирмы, у которой ждёт ручная заявка «Мониторинг КН» в режиме requisites (готовая к запуску), встаёт
-- сразу за ней. Остальные заявки и плановые запуски — без изменений. Место в очереди (uipath_queue_pos) — по тому же правилу.

-- время, по которому заявка стоит в очереди
create or replace function private.uipath_queue_ord(p_company uuid, p_robot text, p_kind text, p_created timestamptz)
 returns timestamptz language sql stable security definer set search_path to '' as $$
  select case when p_robot = 'statistics' and p_kind = 'manual'
    then greatest(p_created, coalesce((select min(k.created_at) from public.uipath_queue k
                                     where k.company_id = p_company and k.robot_code = 'kn_monitoring' and k.mode = 'requisites'
                                       and k.kind::text = 'manual' and k.status = 'queued'
                                       and (k.not_before is null or k.not_before <= now())), p_created))
    else p_created end
$$;
revoke all on function private.uipath_queue_ord(uuid, text, text, timestamptz) from public, anon, authenticated;

create or replace function private.uipath_queue_pos(p_id uuid)
 returns int language sql stable security definer set search_path to '' as $$
  select n::int from (
    select q.id, row_number() over (order by (q.kind = 'schedule') desc,
                                     private.uipath_queue_ord(q.company_id, q.robot_code, q.kind::text, q.created_at),
                                     (q.robot_code = 'kn_monitoring') desc, q.created_at) n
      from public.uipath_queue q where q.status = 'queued') s where s.id = p_id
$$;
revoke all on function private.uipath_queue_pos(uuid) from public, anon, authenticated;

create or replace function public.uipath_queue_take(p_fake boolean default false)
 returns jsonb language plpgsql security definer set search_path to '' as $function$
declare r public.uipath_queue;
begin
  -- та же блокировка, что в uipath_ask: два queue_kick одновременно не возьмут две заявки
  perform pg_advisory_xact_lock(hashtext('public.uipath_queue'));
  if exists (select 1 from public.uipath_queue where status = 'started') then return null; end if;
  select * into r from public.uipath_queue q
   where q.status = 'queued' and (q.not_before is null or q.not_before <= now())
   order by (q.kind = 'schedule') desc,
            private.uipath_queue_ord(q.company_id, q.robot_code, q.kind::text, q.created_at),
            (q.robot_code = 'kn_monitoring') desc, q.created_at
   limit 1 for update skip locked;
  if not found then return null; end if;
  update public.uipath_queue set status = 'started', started_at = now(), tries = tries + 1, fake = p_fake, job_id = null, note = null
   where id = r.id;
  return jsonb_build_object('id', r.id, 'company_id', r.company_id, 'robot', r.robot_code, 'requested_by', r.requested_by, 'kind', r.kind);
end $function$;
