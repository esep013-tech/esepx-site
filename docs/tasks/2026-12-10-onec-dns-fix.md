# Подключение 1С VCI: ложный отказ «Адрес 1С ведёт во внутреннюю сеть»

Статус: проверка кода
Размер: срочная

## Задача
Бой (db.esepx.kz, 10.12 вечер): подключение 1С к vc04.vci.kz / vc07.vci.kz падает с «Адрес 1С ведёт во внутреннюю сеть — такой адрес не подходит». С хоста A-записи публичные (vc04 → 109.233.110.34, vc07 → 185.146.0.131). На тесте (облако) работало.

## План
`_shared/onec_auth.ts`: `ipPrivate` разбирает IPv6 полностью (сжатая/полная запись, хвост a.b.c.d, зона, скобки); для 64:ff9b::/96 (NAT64/DNS64) и ::ffff:0:0/96 (IPv4-mapped) решает по встроенному IPv4. В тексте ошибки — хост и признанные внутренними IP; в журнал функции — хост и все IP. Тесты в `onec_auth_test.ts`. Версия кабинета не нужна (серверная правка), GUIDE не меняется.

## Риски
- Частная AAAA рядом с публичными A — отказ оставлен: fetch в Deno (hyper, getaddrinfo + happy eyeballs) может пойти по любому адресу из ответа, в том числе по IPv6. Теперь в тексте видно, какой адрес виноват.
- Если причина в бою иная (не NAT64/mapped) — новый текст ошибки сразу покажет адрес.

## Сделано
- Коммит e2e2fffa (ветка dev/onec-dns-fix), test — ebcfde88.
- Файлы: supabase/functions/_shared/onec_auth.ts (ip4Parse/ip6Parse/ip6Embedded4, ipPrivate, onecHostPublic — адрес в ошибке, console.warn), onec_auth_test.ts.
- Функции в esep-test загрузчиком на ebcfde88: onec-enroll, onec-check (verify_jwt true), onec-need, robot-1c, bank-write, bank-1c, inv-1c, akt-1c, bill-1c.
- Проверил: deno test onec_auth_test.ts — 6 из 6; deno check onec_auth.ts, onec-enroll, onec-check, onec-need, akt-1c, bill-1c — чисто (в bank-1c, bank-write, inv-1c, robot-1c, onec_write.ts — старые ошибки типов, не от этой правки). Вызвать функции теста отсюда не смог — сеть закрыта.
- SQL нет, версия кабинета не нужна.
