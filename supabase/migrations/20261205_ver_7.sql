-- Сигнал версии открытым кабинетам (выпуск 2026-12-05.7). Сервер db.esepx.kz применяет новые миграции из main сам (esep-sync).
update public.app_version set v = '2026-12-05.7', at = now() where id = 1;
