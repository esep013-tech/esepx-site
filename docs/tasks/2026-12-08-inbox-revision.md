# Почтовый ящик ЭЦП: «The client copy of this cipher is out of date»

Статус: в бою (срочная поломка, сразу в main — скрипты компьютера ESEP, сайт не меняется)
Размер: срочная

## Задача
Почтовый ящик ЭЦП только что включён в бою, первый конверт с ключом ЭЦП не принимается: в кабинете temp_error,
на компьютере ESEP (vault-inbox.ps1) — `bw edit item: Failed to update cipher: EditCipherError: ... 400 Bad Request:
{"message":"The client copy of this cipher is out of date. Resync the client and try again."}`.

## Причина
В одном проходе по записи фирмы vault-inbox.ps1 меняет её несколько раз: Set-EsepVaultSecret (`bw edit item`),
Add-EsepVaultAttachment (`bw create attachment` — меняет revisionDate записи на сервере), затем Save-EsepVaultItem
(заметка «ЭЦП заменена …») с тем же объектом `$vi`, у которого старый revisionDate. Ни edit, ни вложение не освежали
объект — сервер отказывал второму сохранению.

## Правка (ops/esep-pc)
- vault-common.ps1:
  - `Update-EsepItemRevision` — переносит в объект записи только revisionDate и вложения (поля, пароль, заметку не трогает);
  - `Get-EsepVaultItem` — свежая запись `bw get item` (с `-Sync` — после `bw sync`);
  - `Save-EsepVaultItem` — перед edit сверяет revisionDate с bw, после edit берёт новую из ответа;
    ответ «out of date» → `bw sync`, освежить, повторить один раз;
  - `Add-EsepVaultAttachment($Vault, $Item, $Path)` — принимает объект записи и после вложения освежает его revisionDate и вложения.
- vault-inbox.ps1: вложение — с объектом `$vi`; повтор после сбоя, когда ключ уже на месте, а старый сегодня ушёл в архив,
  дописывает недостающую строку «ЭЦП заменена …» и убирает остаток папки «новый».
- vault-import.ps1 (одно сохранение на запись) и vault-sync.ps1 (сохранений нет) — без изменений, пользуются общей функцией.

## Повтор после сбоя (первый конверт)
Пароль уже записан — второй раз не пишется (значение то же); вложение уже есть (имя и размер) — не дублируется;
файл из «новый» переносится на место, старый — в архив; строка «ЭЦП заменена» записывается (в т. ч. если сбой был на ней).

## Сделано
- Ветка dev/inbox-revision, коммит в main (только ops/esep-pc/*.ps1 и эта карточка).
- pwsh в среде программиста нет (скачать не разрешено) — синтаксис проверен вручную; кодировка (UTF-8 с BOM) и CRLF сохранены.

## Как проверить на компьютере ESEP
1. `git pull` в папке скриптов (или скопировать vault-common.ps1 и vault-inbox.ps1).
2. Синтаксис: `pwsh -NoProfile -Command "foreach($f in 'vault-common.ps1','vault-inbox.ps1'){$e=$null;[void][System.Management.Automation.Language.Parser]::ParseFile((Resolve-Path $f),[ref]$null,[ref]$e);$f;$e}"` — ошибок нет.
3. Запустить `pwsh -File vault-inbox.ps1` (или дождаться задания): в журнале `vault-inbox-ГГГГ-ММ.log` — «принято: <БИН> ecp»;
   в кабинете конверт принят; в записи фирмы — пароль, «Путь к ЭЦП», одно вложение, строка «ЭЦП заменена …» (если был старый ключ);
   в C:\ESEP\ЭЦП\<БИН>\ — новый ключ, папки «новый» нет, старый — в «архив\<дата>».
