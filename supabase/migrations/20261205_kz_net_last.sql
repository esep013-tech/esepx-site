-- Служебно (только админ): последние ответы фоновых запросов сервера (pg_net) — диагностика очереди роботов.
create or replace function public.kz_net_last(p_n int default 10)
returns table(id bigint, created timestamptz, status_code int, content text, error_msg text)
language plpgsql security definer set search_path = public, net, pg_temp as $$
begin
  if not private.is_admin() then raise exception 'only admin'; end if;
  return query select r.id, r.created, r.status_code, left(r.content::text, 400), r.error_msg
    from net._http_response r order by r.id desc limit least(greatest(p_n,1),50);
end $$;
revoke all on function public.kz_net_last(int) from public, anon;
grant execute on function public.kz_net_last(int) to authenticated;
