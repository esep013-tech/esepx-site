-- 03.12.2026 — калькулятор роботов: цены, время, ставка и цель % хранятся на сервере (кнопка «Сохранить цены и время»).
-- Пишет и читает только кабинет администратора ESEP через RLS billing_settings (private.is_admin()).
-- Одинаково в esep-test и esep-cabinet. Данные клиентов не затрагиваются.
alter table public.billing_settings add column if not exists calc jsonb;
alter table public.billing_settings add column if not exists calc_at timestamptz;
insert into public.billing_settings (id) values (1) on conflict (id) do nothing;
