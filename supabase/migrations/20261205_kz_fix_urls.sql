-- 05.12.2026 Перенос в РК: 12 серверных функций были написаны с жёстким адресом облака
-- (https://tmmzufjavpczqgyxbgeh.supabase.co/functions/v1/...) — на сервере db.esepx.kz они звали функции облака.
-- Меняем адрес на сервер в РК. Только там, где в базе стоит functions_url = https://db.esepx.kz/functions/v1 (боевой сервер);
-- в тестовом проекте ничего не меняется. Повторяемо: функций с облачным адресом после замены нет.
do $$
declare r record; d text; n int := 0;
begin
  if coalesce((select v from private.settings where k = 'functions_url'), '') <> 'https://db.esepx.kz/functions/v1' then
    raise notice 'не боевой сервер — пропуск'; return;
  end if;
  for r in select p.oid from pg_proc p join pg_namespace ns on ns.oid = p.pronamespace
            where ns.nspname in ('public', 'private') and p.prokind = 'f'
              and pg_get_functiondef(p.oid) like '%tmmzufjavpczqgyxbgeh.supabase.co/functions/v1%' loop
    d := replace(pg_get_functiondef(r.oid), 'https://tmmzufjavpczqgyxbgeh.supabase.co/functions/v1', 'https://db.esepx.kz/functions/v1');
    execute d; n := n + 1;
  end loop;
  raise notice 'функций с адресом облака исправлено: %', n;
end $$;
