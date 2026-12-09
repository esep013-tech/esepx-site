# Свои копии библиотек кабинета

Кабинет не берёт код с чужих сайтов (CDN): каждая библиотека лежит здесь и подключается с `integrity` (SRI) — изменённый файл браузер не выполнит.
Карточка: `docs/tasks/2026-12-09-bezopasnost-faylov.md`. Список с хешами — константа `LIBS` в `cabinet/index.html` (supabase-js — тегом `<script>` в конце `<body>`, forge — `FORGE_SRC`/`FORGE_SRI`).

| Файл | Пакет npm | Откуда в пакете |
|---|---|---|
| `supabase-js-2.45.4/supabase.js` (+ `591.supabase.js` — заглушка ws, браузеру не нужна) | `@supabase/supabase-js@2.45.4` | `dist/umd/` |
| `pdfjs-4.10.38/pdf.min.mjs`, `pdf.worker.min.mjs` | `pdfjs-dist@4.10.38` | `legacy/build/` (сборка для не самых новых браузеров: Chrome 109 на Windows 7, старый Safari) |
| `xlsx-0.20.3.full.min.js` | `xlsx@0.20.3` с cdn.sheetjs.com (в npm её нет, см. ниже) | `dist/xlsx.full.min.js` |
| `mammoth-1.13.1.browser.min.js` | `mammoth@1.13.1` | корень пакета |
| `html2pdf-0.14.0.bundle.min.js` | `html2pdf.js@0.14.0` | `dist/` |
| `exceljs-4.4.0.min.js` | `exceljs@4.4.0` | `dist/` |
| `pdfmake-0.2.10/pdfmake.min.js`, `vfs_fonts.js` | `pdfmake@0.2.10` | `build/` |
| `flatpickr-4.6.13/flatpickr.min.js`, `.css`, `ru.js` | `flatpickr@4.6.13` | `dist/`, `dist/l10n/` |
| `tesseract-5.1.1/tesseract.min.js`, `worker.min.js` | `tesseract.js@5.1.1` | `dist/` |
| `tesseract-5.1.1/core/tesseract-core-(simd-)lstm.wasm.js` | `tesseract.js-core@5.1.1` | корень пакета |
| `tesseract-5.1.1/lang/rus|eng.traineddata.gz` (словари, данные — не код; лицензия Apache-2.0, tessdata Google) | `@tesseract.js-data/rus@1.0.0`, `@tesseract.js-data/eng@1.0.0` | `4.0.0_best_int/` |
| `forge-1.4.4.min.js` | `node-forge@1.4.4` (08.12.2026) | `dist/forge.min.js` |

Рядом с каждой библиотекой — её лицензия (`LICENSE`, `*-LICENSE.txt`).

## Как обновить библиотеку
1. Скачать пакет из реестра npm (он сам сверяет sha512 пакета): `npm pack <пакет>@<версия>`, распаковать в отдельную пустую папку.
2. Положить файл сюда под новым именем с версией (старый удалить, когда кабинет перейдёт на новый).
3. Посчитать хеш: `echo sha384-$(openssl dgst -sha384 -binary <файл> | base64 -w0)` и записать в `LIBS` (или в тег supabase-js).
4. Новая версия кабинета (`APP_VER`, `version.json`) — иначе у открытых кабинетов останутся старые ссылки.
5. Проверить на test.esepx.kz: выписка (txt, Excel, PDF), счёт (PDF, Excel, Word), акт сверки (PDF, скан, фото), Excel и PDF отчётов, календарь.

## xlsx (SheetJS) — 0.20.3 (09.12.2026)
Исправленные версии SheetJS (≥ 0.20.2: CVE-2023-30533, CVE-2024-22363) есть только на cdn.sheetjs.com, в реестре npm пакета `xlsx` последняя — 0.18.5.
Файл `xlsx-0.20.3.full.min.js` скачала Жанна с `https://cdn.sheetjs.com/xlsx-0.20.3/` (у программиста cdn.sheetjs.com закрыт).
sha256 `cc015130aa8521e7f088f88898eba949ccdcbfb38df0bd129b44b7273c3a6f41` — побайтово совпадает с `dist/xlsx.full.min.js` из зеркала `@e965/xlsx@0.20.3` в npm (перепубликация официального архива, sha512 пакета сверен реестром, provenance — GitHub Actions `e965/sheetjs-npm-publisher`). Опубликованного хеша самого файла у SheetJS нет.
`xlsx-0.18.5.full.min.js` оставлен только для кабинетов, открытых до выкладки (у них в `LIBS` старая ссылка); удалить в следующей выкладке с новой версией кабинета.
Обновить: `https://cdn.sheetjs.com/xlsx-<версия>/xlsx-<версия>.tgz` → `package/dist/xlsx.full.min.js`, сверить с `@e965/xlsx@<версия>`.

Аудитору — раз в месяц сверять версии этих файлов с известными уязвимостями.
