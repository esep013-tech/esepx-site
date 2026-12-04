-- 04.12.2026 — калькулятор на сайте esepx.kz («Стоимость»): гости видят те же цены, что «Калькулятор» в кабинете.
-- Открыта только эта функция: она отдаёт числа из billing_settings.calc (цены, скидки, минуты, ставка — то, что
-- считает калькулятор). Таблица billing_settings для гостей по-прежнему закрыта (RLS — только администратор ESEP).
-- Одинаково в esep-test и esep-cabinet; идемпотентно.
create or replace function public.calc_prices()
 returns jsonb language sql stable security definer set search_path = '' as $function$
  select jsonb_build_object(
    'P', coalesce((select jsonb_object_agg(e.key, e.value) from jsonb_each(coalesce(b.calc, '{}'::jsonb)) e
                   where jsonb_typeof(e.value) = 'number' and e.key ~ '^[A-Za-z_][A-Za-z0-9_]{0,30}$'), '{}'::jsonb),
    'at', b.calc_at)
  from public.billing_settings b where b.id = 1;
$function$;
revoke all on function public.calc_prices() from public;
grant execute on function public.calc_prices() to anon, authenticated, service_role;
