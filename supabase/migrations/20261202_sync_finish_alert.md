# 02.12.2026 — сообщение о фирмах, не прошедших синхронизацию с ИС ЭСФ
Применено в Supabase (esep-cabinet):
- sync_requests.retry_of uuid — ссылка на первый запрос (второй круг).
- private.sync_finish_alert() + триггер sync_finish_alert (after update of finished_at):
  фирмы из company_ids, которых нет в done_ids → Telegram администратору (tg-send admin_text) со списком и причиной;
  если робот упал целиком (Faulted), первый круг и робот запрос брал — новый sync_request по этим фирмам (retry_of) и orchestrator diag_start («второй круг»);
  второй круг не прошёл — сообщение «проверьте ЭЦП, следующая попытка завтра в 7:00».
- UiPath «Диагностикапоступленийиреализаций» Main.xaml: в Catch по фирме — InvokeCode «Кабинет: ошибка по фирме — администратору» (robot-api action error, robot esf_diagnostics, без БИН — пользователям не видно). Копия до правки: «Main до 02.12 1400.xaml.bak».
