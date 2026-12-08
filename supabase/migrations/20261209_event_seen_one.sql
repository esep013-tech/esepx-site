-- 09.12.2026 (карточка docs/tasks/2026-12-09-hvosty-stat-perehody.md): переход к сообщению #f-<id>/ev/<id> отмечает это одно
-- сообщение прочитанным — как mark_events_seen (страница робота), но только его: seen_at / seen_by (если пусто), status = 'done'.
-- Только участник фирмы, видящий робота сообщения; администратор ESEP в чужой фирме — только просмотр (ничего не отмечается).
-- Повторяемо: create or replace, те же права.
create or replace function public.mark_event_seen(p_event uuid)
 returns integer
 language plpgsql
 security definer
 set search_path to ''
as $function$
declare c uuid; r uuid; n int;
begin
  select e.company_id, e.robot_id into c, r from public.events e where e.id = p_event;
  if c is null or not private.is_member(c) or (r is not null and not private.sees_robot(c, r)) then return 0; end if;
  update public.events set seen_at = coalesce(seen_at, now()), seen_by = coalesce(seen_by, auth.uid()), status = 'done'
   where id = p_event and status = 'new';
  get diagnostics n = row_count;
  return n;
end $function$;
revoke all on function public.mark_event_seen(uuid) from public, anon;
grant execute on function public.mark_event_seen(uuid) to authenticated;

notify pgrst, 'reload schema';
