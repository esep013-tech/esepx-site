# Пароль «Робота» 1С — только фирме, подтверждённой в этой базе

Статус: в бою 11.12.2026 (слияние 0f8d63f2, Жанна: в бой 11.12.2026)
Размер: срочная

## Задача
Жанна 11.12.2026 12:21: «закрывай риск по адресу базы сразу». Риск из карточки `2026-12-11-podkl-odin-shag.md` (раздел «Риски»):
роботы и функции брали пароль «Робота» 1С по АДРЕСУ БАЗЫ (`private.onec_cred` по `base`), а не по фирме. Фирма X, указавшая в кабинете
адрес чужой базы (которую уже подключил её владелец), через роботов / OData получила бы доступ к чужой базе.

## План
- Одно правило в SQL — `private.onec_firm_state(фирма)`: у базы со своим паролем фирма получает доступ, только если она подтверждена
  в этой базе: (1) её БИН/ИИН среди организаций базы (`onec_cred.org_bins`), или (2) фирма сама подключала эту базу
  (`onec_enroll.step = 'ok'` по фирме и адресу), или (3) её подтвердил администратор ESEP (`private.onec_firm_ok`).
  Состояния: `ok`, `common` (у базы нет своего пароля — общий логин, как раньше), `wrong_base`, `unconfirmed`, `no_url`, `no_firm`.
- Одно место в функциях — `_shared/onec_auth.ts`: `onecFirm(фирма, адрес)` проверяет фирму и отдаёт адрес с меткой фирмы
  (`#firm=<случайная метка>`, метка живёт только в памяти функции). `onecFetch` / `onecAuthErr` по метке снова сверяют фирму (кэш минута).
  У базы со своим паролем запрос без метки — отказ (`no_firm`), кроме `o.base` (проверка связи и организаций базы в `onec-check`,
  «Проверить даты запрета» администратора). Метку, вписанную руками в адрес 1С, функция не узнаёт — отказ.
- Все входы в 1С: inv-1c, akt-1c, bank-1c, bank-write, bill-1c, onec-need, robot-1c (все серверные роботы, отметки оригиналов и привязки,
  служебные probe / debts_dry / missing dry) — через `onecFirm`. `onec_write.ts` и `daty_zapreta.ts` получают уже помеченный адрес / `base`.
- UiPath: пароль берёт из хранилища по адресу базы, адрес — из кабинета в двух местах: `robot-api` `firms` и `robot-sync` (`sync_take` —
  заявка «Диагностики», и запасной список «все фирмы робота»). Для всех трёх — одна SQL-функция `onec_robot_firms(робот, фирмы)`:
  не подтверждена — `onec_url: ''`, `onec_error` (текст), строка `robot_status` `onec_access` у робота фирмы; у остальных фирм списка
  (и без адреса 1С) строка снимается; в ответе — `id` фирмы. `sync_take` (тело только в базах) правится вставкой по опоре; не вышло —
  след `schema_warn:sync_take` в «Управление» → «Ошибки», файл миграции не падает. Пустой адрес: в хранилище записей без адреса нет —
  робот в 1С не входит, по фирме ошибка (как «нет пароля «Робота» для базы»).
- Подтвердили фирму (`onec_firm_confirm`, в том числе из `onec-check` `cred_set`) — `onec_check` с кодом `unconfirmed` сбрасывается.
- Кабинет: страница фирмы → «1С»: «✕ Адрес 1С фирмы не совпадает с подключённой базой — подключите 1С заново»; «Управление» →
  «Доступ к 1С» → у фирмы «⚠ не подтверждена в этой базе» и «Подтвердить» (`onec_firm_confirm`, с вопросом). `onec-check`
  («Проверить связь») для неподтверждённой фирмы пишет тот же текст (`code: 'unconfirmed'`); администратор задал пароль через фирму
  (`cred_set`) — фирма подтверждена.
- При выпуске действующие фирмы баз со своим паролем, которые сейчас не «wrong_base», подтверждаются (`src = 'start'`), иначе вторые
  фирмы общей 1С, подключённой до 11.12 (организации базы ещё не записаны), потеряли бы роботов.
- Версия 2026-12-11.13 (следующая после test), «Что нового», GUIDE.

## Критерии приёмки
- [ ] Фирма с подтверждённой базой (БИН в организациях базы / подключала сама / подтверждена) — роботы и «Выписки», «Счета», «Акты» работают как раньше.
- [ ] Фирма с адресом базы со своим паролем, где она не подтверждена, — отказ «Адрес 1С фирмы не совпадает с подключённой базой — подключите 1С заново», в 1С с паролем не ходили; на странице фирмы → «1С» — тот же текст.
- [ ] Две фирмы в одной 1С (обе БИН в организациях базы) — обе получают доступ.
- [ ] «Управление» → «Доступ к 1С»: у неподтверждённой фирмы — пометка и «Подтвердить»; после нажатия — пометка исчезает.
- [ ] `robot-api` `firms`: неподтверждённой фирме — пустой `onec_url` и `onec_error`.
- [ ] Рядом не сломалось: база на общем логине (без своего пароля) — как раньше; «Проверить связь с 1С», «Проверить даты запрета», подключение 1С.

## Риски
- База на общем логине переходного периода (`common`) — защищена только прежним правилом «БИН фирмы нет в базе». Чужая база на общем
  логине ESEP доступна по любому адресу, как и раньше (общий пароль — один на все такие базы). Закрывается выключателем `onec_common_off`.
- Подтверждение при выпуске (`start`) узаконивает текущие пары «фирма — база». Сейчас все фирмы с адресом 1С заводил ESEP; если нужно — снять
  подтверждение: `onec_firm_confirm(фирма, false)` (кнопки снятия в кабинете нет).
- Подтверждение привязано к адресу базы: фирма сменит адрес и вернёт прежний — прежнее подтверждение снова действует.
- UiPath-роботы сейчас не читают `onec_error`: по фирме будет ошибка «нет пароля «Робота» для базы » (с пустым адресом). Понятный текст — в
  строке робота фирмы (`robot_status` `onec_access`) и на странице фирмы → «1С». Если в каком-то роботе адрес 1С берётся не из кабинета (`robot-api firms`,
  `robot-sync`), а зашит или из Excel/ассета, эта проверка его не закрывает — сверить при правке роботов.
- Метки фирм живут в памяти функции; при каждом запросе фирма проверяется снова (кэш 1 минута) — снятие подтверждения действует в течение минуты.
- `onec_cred_status` / `onec_cred_admin` переопределены целиком — при слиянии с другими ветками, меняющими их (ИС ЭСФ, даты запрета), сверить.

## Сделано
Ветка `dev/parol-robota-po-firme` от `main` f9f9a55b, коммиты:
- `35883876` SQL `supabase/migrations/20261211_zzzz_onec_firm_ok.sql` — `private.onec_firm_ok`, `private.onec_firm_state`, `onec_firm_states` (service_role),
  `onec_firm_confirm` (администратор ESEP или сервер), подтверждение действующих фирм, `onec_cred_status` (+`unconfirmed`), `onec_cred_admin` (+`unconf`).
- `328e5841` `_shared/onec_auth.ts` (`onecFirm`, `WRONG_BASE`, проверка метки в `onecFetch` / `onecAuthErr`, опция `base`), тест метки в `onec_auth_test.ts`,
  `_shared/daty_zapreta.ts` (`base: true`).
- `ebf541bc` inv-1c, akt-1c, bank-1c, bank-write, bill-1c, robot-1c, onec-need, onec-check.
- `97c0d0b5` robot-api `firms`.
- `a785659f` кабинет (`c1rText`, «Подтвердить» в «Доступ к 1С»), GUIDE, версия 2026-12-11.13, «Что нового».

Проверил сам:
- `deno check` onec_auth, onec-check, onec-need, robot-api, onec-enroll, assistant, akt-1c, bill-1c — чисто; inv-1c, bank-1c, bank-write, robot-1c — только
  прежние ошибки типов (столько же на `main`, строки не мои). `deno test _shared/onec_auth_test.ts` — 8 из 8 (в том числе новая метка фирмы).
  `node --check` скрипта кабинета.
- esep-test: SQL применён. Фирма с подтверждённой базой → `ok` (подтверждена при выпуске, `src = start`; БИН в `org_bins`); неизвестная фирма → `no_firm`;
  `onec_firm_states`, `private.onec_firm_state` закрыты от anon/authenticated; `onec_firm_confirm` под обычным пользователем — «Только для администратора ESEP».
- Блок с откатом (фирмы A и B в одной базе, X с чужим адресом, Y без прочитанных организаций → подключала сама → подтверждена администратором →
  сменила адрес → снято) запустить не удалось: запрос с вставкой тестовых фирм не был подтверждён. Блок — ниже, для тестировщика
  (весь в `do $$ … raise exception $$` — откатывается сам).

```sql
do $$
declare v_base text; v_bin text; v_owner uuid; a uuid; b uuid; x uuid; y uuid; r text := '';
begin
  select base, org_bins[1] into v_base, v_bin from private.onec_cred where status = 'ok' limit 1;
  select owner_id into v_owner from public.companies limit 1;
  insert into public.companies(name, owner_id, bin, onec_url) values ('Тест A', v_owner, v_bin, v_base || '/') returning id into a;
  insert into public.companies(name, owner_id, bin, onec_url) values ('Тест B', v_owner, '990000000002', v_base) returning id into b;
  update private.onec_cred set org_bins = org_bins || '990000000002'::text where base = v_base;
  insert into public.companies(name, owner_id, bin, onec_url) values ('Тест X', v_owner, '990000000003', v_base) returning id into x;
  r := 'A=' || private.onec_firm_state(a) || ' B=' || private.onec_firm_state(b) || ' X=' || private.onec_firm_state(x);   -- ожидается ok ok wrong_base
  update private.onec_cred set org_bins = null where base = v_base;
  insert into public.companies(name, owner_id, bin, onec_url) values ('Тест Y', v_owner, '990000000004', v_base) returning id into y;
  r := r || ' | Y=' || private.onec_firm_state(y);                                                                       -- unconfirmed
  insert into private.onec_enroll(code_hash, company_id, base, expires_at, step) values (md5(random()::text), y, v_base, now(), 'ok');
  r := r || ' Y(подключала)=' || private.onec_firm_state(y);                                                             -- ok
  delete from private.onec_enroll where company_id = y;
  perform set_config('request.jwt.claims', '{"role":"service_role"}', true);
  perform public.onec_firm_confirm(y, true, null);
  r := r || ' Y(админ)=' || private.onec_firm_state(y);                                                                  -- ok
  update public.companies set onec_url = v_base || 'zz' where id = y;
  r := r || ' Y(другой адрес)=' || private.onec_firm_state(y);                                                           -- common или unconfirmed (у другого адреса нет своего пароля → common)
  update public.companies set onec_url = v_base where id = y;
  perform public.onec_firm_confirm(y, false, null);
  r := r || ' Y(снято)=' || private.onec_firm_state(y);                                                                  -- unconfirmed
  raise exception 'ROLLBACK: %', r;
end $$;
```

Ветка `test`: слияние `7d20f9aa` (поверх `8a2dc9ff`; в слиянии только файлы этой задачи, версия 2026-12-11.13 — строки «Что нового» обеих версий).
SQL `20261211_zzzz_onec_firm_ok.sql` применён в esep-test.

**Отклонение от плана: функции в esep-test НЕ выложены.** Велено выкладывать через `deploy_edge_function` с файлами (не загрузчиком — репозиторий
станет закрытым). Затронуты 11 функций (onec-check, inv-1c, akt-1c, bank-1c, bank-write, bill-1c, robot-1c, onec-need, robot-api, assistant,
onec-enroll — последняя из-за `_shared/daty_zapreta.ts` и `onec_auth.ts`), с общими модулями это ≈1,5 МБ исходников
(robot-api ≈234 КБ, assistant ≈290 КБ, robot-1c ≈215 КБ, bank-write ≈175 КБ, inv-1c ≈144 КБ, остальные 43–90 КБ) — передать их содержимым через
вызов инструмента программист не может. Нужен способ выкладки файлами без ручной передачи (Supabase CLI `functions deploy` с токеном доступа к
esep-test или сборка в один файл) — решает ведущая сессия / Жанна. Пока на esep-test работают прежние функции (через загрузчик);
новые SQL-функции им не мешают. Хеш для выкладки: `test` = `7d20f9aa`.

Доработка после контролёра (11.12.2026): SQL `20261211_zzzzz_onec_robot_firms.sql` — `onec_robot_firms` (robot-api firms, robot-sync,
`sync_take`), `onec_firm_confirm` сбрасывает `onec_check` `unconfirmed`; robot-api и robot-sync переведены на неё; «Что нового» — одна строка.
**В esep-test этот SQL не применён:** вызов `apply_migration` отменён подтверждением (через 0,4 с, ничего не выполнено). Поэтому robot-api и
robot-sync с этой правкой на тест не выкладывались (без SQL `firms` и запасной список `robot-sync` упали бы); блок с откатом не запускался.

## Проверка кода

## Тест

## Жанна

## Выпуск
