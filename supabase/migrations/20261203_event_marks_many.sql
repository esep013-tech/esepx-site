-- 03.12.2026: «отметить все» в отчётах роботов (пока — «Журнал отсутствующих оригиналов»).
-- Много отметок одним запросом. Права и проверки — те же, что у одиночной галочки: функция вызывает
-- public.set_event_mark по каждому ключу в одной транзакции (ошибка на любом ключе — ничего не сохраняется).
-- security invoker: выполняется с правами вызывающего, auth.uid() тот же, что у set_event_mark.
-- Пока функции нет в базе, кабинет сам сохраняет пачками через set_event_mark.
create or replace function public.set_event_marks(p_event uuid, p_keys text[], p_done boolean)
 returns integer language plpgsql security invoker set search_path to '' as $f$
declare k text; n int := 0;
begin
  if coalesce(array_length(p_keys, 1), 0) > 5000 then
    raise exception 'Слишком много строк за один раз' using errcode = '22023';
  end if;
  for k in select distinct x from unnest(coalesce(p_keys, '{}')) x where x is not null and x <> '' loop
    perform public.set_event_mark(p_event, k, p_done);
    n := n + 1;
  end loop;
  return n;
end $f$;

revoke all on function public.set_event_marks(uuid, text[], boolean) from public, anon, authenticated, service_role;
grant execute on function public.set_event_marks(uuid, text[], boolean) to authenticated, service_role;
