# Компьютер ESEP: хранилище паролей ЭЦП вместо Access

Сервер и учётки — `ops/kz/vault.md` (сначала он). Здесь — что поставить на компьютер ESEP (пользователь Windows **User**,
под которым работают роботы UiPath). Всё делается один раз.

| Файл | Что делает |
|---|---|
| `vault-common.ps1` | общие функции: вход в хранилище, чтение, создание записи (подключают остальные) |
| `vault-sync.ps1` | задание раз в 15 мин: новая фирма в кабинете → запись в «ЭЦП фирм» с пустыми паролем и путём |
| `vault-import.ps1` | разовый перенос из Access «Список партнеров» |
| `vault-read.ps1` | для роботов: таблица ЭЦП фирм (те же столбцы, что в Access) — вызывает `ops/uipath/Хранилище ЭЦП.xaml` |
| `inbox-keygen.ps1` | один раз: ключевая пара «почтового ящика» (PowerShell 7) — кабинет шифрует ей ключи ЭЦП и пароли |
| `vault-inbox.ps1` | задание раз в 5 мин (PowerShell 7): забрать загруженное в кабинете, расшифровать, записать в хранилище |

Пароли нигде не записываются в файлы: служебная учётка — в Диспетчере учётных данных Windows (шифрует Windows,
доступно только пользователю User), записи — в памяти на время работы. Журналы (`C:\ESEP\vault\logs`) — только счёт и БИН.

## Шаг 1. Папки и файлы
1. Создать `C:\ESEP\vault` и `C:\ESEP\bw`.
2. Скопировать в `C:\ESEP\vault` все файлы `*.ps1` из этой папки репозитория (Claude может прислать архивом).
3. Ключи ЭЦП: папка `C:\ESEP\ЭЦП\<БИН>\` (**не** внутри Яндекс.Диска, OneDrive и других синхронизируемых папок).
   Полный путь к файлу ключа — в поле «Путь к ЭЦП» записи фирмы; сам файл ключа — ещё и вложением в ту же запись (копия).
4. Закрыть папки от других пользователей Windows (иначе чужой может подменить `vault-read.ps1` и получить все пароли).
   Командная строка (`cmd`) **под пользователем User, «Запуск от имени администратора»**:
   ```
   icacls C:\ESEP /inheritance:r /grant:r "User:(OI)(CI)F" "*S-1-5-18:(OI)(CI)F" "*S-1-5-32-544:(OI)(CI)F"
   icacls C:\ESEP\ЭЦП /inheritance:r /grant:r "User:(OI)(CI)F" "*S-1-5-18:(OI)(CI)F" "*S-1-5-32-544:(OI)(CI)F"
   icacls C:\ESEP
   ```
   (`*S-1-5-18` — SYSTEM, `*S-1-5-32-544` — «Администраторы», так команда работает в русской и английской Windows.)
   Последняя команда — проверка: в списке только User, SYSTEM и Администраторы, без «Пользователи» и «Прошедшие проверку».
   Если UiPath Robot работает от другой учётки Windows — добавить и её тем же `/grant:r "<имя>:(OI)(CI)F"`.

## Шаг 2. bw CLI (программа для работы с хранилищем)
Версия **2026.11.0** (под Vaultwarden 1.37.5 на сервере; обновлять вместе).
1. Скачать с https://github.com/bitwarden/clients/releases/tag/cli-v2026.11.0 два файла:
   `bw-windows-2026.11.0.zip` и `bw-windows-sha256-2026.11.0.txt`.
2. Проверить, что файл не подменён (PowerShell):
   `(Get-FileHash $HOME\Downloads\bw-windows-2026.11.0.zip -Algorithm SHA256).Hash` — должно совпасть с текстом из `.txt`.
3. Распаковать `bw.exe` в `C:\ESEP\bw\`.

## Шаг 3. Учётные данные (Диспетчер учётных данных Windows)
Командная строка (`cmd`) **под пользователем User**. После `/pass` Windows сама спросит пароль — вставить и Enter
(на экране его не видно, в историю команд он не попадает):
```
cmdkey /generic:ESEP-Vault-API /user:<client_id служебной учётки> /pass
cmdkey /generic:ESEP-Vault-Master /user:<почта служебной учётки> /pass
cmdkey /generic:ESEP-RobotKey /user:robot /pass
```
- `ESEP-Vault-API`: пароль = `client_secret` (vault.md, шаг 3.5);
- `ESEP-Vault-Master`: пароль = мастер-пароль служебной учётки;
- `ESEP-RobotKey`: пароль = ключ робота кабинета (тот же, что в Orchestrator `ESEP_RobotKey`, начинается с `esep_`).

Проверка: `cmdkey /list:ESEP-*` — три записи (пароли не показываются). Сменить — та же команда ещё раз.

## Шаг 4. Проверка задания вручную
PowerShell:
```
powershell -NoProfile -ExecutionPolicy Bypass -File C:\ESEP\vault\vault-sync.ps1 -DryRun
```
Ответ «фирм в кабинете N, … создал бы K: <БИН…>» — всё подключено. Ошибка — текст прислать Claude (паролей в нём нет).

## Шаг 5. Перенос из Access (один раз)
```
powershell -NoProfile -ExecutionPolicy Bypass -File C:\ESEP\vault\vault-import.ps1 -DryRun
powershell -NoProfile -ExecutionPolicy Bypass -File C:\ESEP\vault\vault-import.ps1
```
- Первый — только считает строки и показывает БИН без пароля / без пути; хранилище не трогает.
- Второй — переносит: новые записи создаёт, в существующих только дописывает пустое (заполненное не меняет).
- «поставщик … не зарегистрирован» — запустить то же через `C:\Windows\SysWOW64\WindowsPowerShell\v1.0\powershell.exe`.
- Другой файл: `-Database "C:\Users\User\YandexDisk\Налоговые ключи\Жанна\Database1.accdb"`.
- Сверить: «записей в коллекции теперь» = числу фирм в Access; открыть 2–3 записи в приложении Bitwarden.
- Access и ключи на Яндекс.Диске **не удалять неделю** (запасной путь). Потом — удалить, очистить корзину и историю версий.

## Шаг 6. Задание «каждые 15 минут»
PowerShell **под пользователем User**:
```
$a = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument '-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File C:\ESEP\vault\vault-sync.ps1'
$t = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(2) -RepetitionInterval (New-TimeSpan -Minutes 15)
$s = New-ScheduledTaskSettingsSet -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Minutes 10) -StartWhenAvailable
Register-ScheduledTask -TaskName 'ESEP Хранилище - новые фирмы' -Action $a -Trigger $t -Settings $s -User $env:USERNAME -RunLevel Limited
```
Работает, пока пользователь User вошёл в Windows (как и роботы). В «Планировщике заданий» у задания: «Повторять каждые 15 мин»,
«в течение: бесконечно» — если стоит другой срок, поставить «бесконечно».
Журнал: `C:\ESEP\vault\logs\vault-sync-ГГГГ-ММ.log` (пишет только когда что-то создал или ошибся).
Ошибка (нет связи, неверный пароль) → кабинет, «Управление» → «Ошибки», строка «Хранилище ЭЦП: …» (одинаковая — не чаще раза в 6 часов).

## Шаг 7. Почтовый ящик: ключи ЭЦП и пароли из кабинета (PowerShell 7)
Клиент в кабинете («Настройки фирмы» → «ЭЦП», «Реквизиты» → «Доступы к порталам») загружает ключ ЭЦП и пароли; браузер шифрует их
открытым ключом этого компьютера. Сервер кабинета их прочитать не может — только этот компьютер под пользователем User.
1. **PowerShell 7.4 LTS** (в обычном Windows PowerShell 5.1 нет нужного шифрования). Скачать с
   https://github.com/PowerShell/PowerShell/releases (последняя 7.4.x) файл `PowerShell-7.4.x-win-x64.msi` и проверить хэш:
   `(Get-FileHash $HOME\Downloads\PowerShell-7.4.x-win-x64.msi -Algorithm SHA256).Hash` — должно совпасть с `hashes.sha256` на той же странице.
   Установить; проверка: `pwsh -v` → `PowerShell 7.4.x`. Обновлять — только 7.4.x (LTS).
2. **Ключевая пара** (один раз, под пользователем User):
   ```
   pwsh -NoProfile -File C:\ESEP\vault\inbox-keygen.ps1
   ```
   Скрипт создаёт неэкспортируемый ключ `ESEP-Inbox-<дата>` в хранилище ключей Windows этого пользователя, печатает **отпечаток**
   и сохраняет рядом файл `inbox-key-<дата>.json` — в нём только открытый ключ. Файл прислать Claude: он положит его в
   `cabinet/inbox-key.json` и разрешит ключ в базе. После выкладки сверить отпечаток: кабинет → «Управление» → «Ошибки»,
   строка «Почтовый ящик ЭЦП» — те же цифры, что напечатал скрипт. Не совпало — ничего не загружать, написать Claude.
   Смена ключа (раз в год или при подозрении): тот же скрипт с `-Kid <новая дата>`; старый ключ удалять, только когда
   в «Почтовом ящике» не осталось конвертов (`ждут приёма — 0`).
3. **Проверка вручную**:
   ```
   pwsh -NoProfile -File C:\ESEP\vault\vault-inbox.ps1 -DryRun
   ```
   Пусто — тишина; есть конверты — «проверка: <БИН> ecp — расшифрован, ключ RSA, до …». В хранилище ничего не пишется,
   конверты вернутся в очередь через 15 минут.
4. **Задание «каждые 5 минут»** (PowerShell, под пользователем User):
   ```
   $a = New-ScheduledTaskAction -Execute 'pwsh.exe' -Argument '-NoProfile -WindowStyle Hidden -File C:\ESEP\vault\vault-inbox.ps1'
   $t = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(2) -RepetitionInterval (New-TimeSpan -Minutes 5)
   $s = New-ScheduledTaskSettingsSet -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Minutes 10) -StartWhenAvailable
   Register-ScheduledTask -TaskName 'ESEP Хранилище - почтовый ящик' -Action $a -Trigger $t -Settings $s -User $env:USERNAME -RunLevel Limited
   ```
Что делает задание: ключ ЭЦП — проверяет пароль, владельца (БИН фирмы в ключе или ИИН = ИИН ИП) и срок; файл — в
`C:\ESEP\ЭЦП\<БИН>\` (прежний — в `<БИН>\архив\<дата>\`), в записи фирмы — пароль, «Путь к ЭЦП», файл вложением, в заметке —
«ЭЦП заменена …»; пароли порталов — поля «Пароль ЭСФ», «Пароль енбек КЗ», «Пароль гос закупа», «Пароль eGov», «Пароль Статистика»,
«Пароль ОФД», «Пароль ЭДО», «Пароль банк», «Пароль почта» (скрытые) и почта / телефон / логин рядом. Старые значения остаются в
«Истории пароля» записи — ничего не удаляется. Клиент в кабинете видит «✓ Принят в хранилище ESEP» или «⚠ Не принят: <причина>».
Ключи ГОСТ (GOSTKNCA_…) Windows не открывает: файл и пароль сохраняются, срок и пароль проверит робот при первом входе
(чтение через KalkanCrypt НУЦ — следующий этап). Компьютер выключен — конверты ждут; дольше 6 часов — строка в «Управление» → «Ошибки»;
7 дней не забраны — у фирмы «Не принят — загрузите заново».
Журнал: `C:\ESEP\vault\logs\vault-inbox-ГГГГ-ММ.log` — только БИН, вид и результат, без паролей.

### Почтовый ящик на тесте (тестировщик)
Отдельная тестовая пара и тестовые настройки — боевой ключ в тест не кладётся и наоборот.
1. `pwsh -NoProfile -File C:\ESEP\vault\inbox-keygen.ps1 -Test` → файл `inbox-key-test-<дата>.json` прислать Claude
   (он заменит `cabinet/inbox-key-test.json` и разрешит kid в esep-test). До этого в тесте стоит пара, созданная программистом
   у себя (kid `test-2026-12-08`) — с ней загрузка в кабинете работает, но компьютер ESEP такие конверты не откроет
   (`no_key` → строка в «Ошибках», конверт ждёт): так проверяется ветка «компьютер не забрал».
2. PowerShell 7, переменные — как в «Проверке на тесте» ниже, плюс папка ключей:
   ```
   $env:ESEP_VAULT_API = 'https://ovupvwfxkueisrdputys.supabase.co/functions/v1/robot-api'
   $env:ESEP_VAULT_COLLECTION = 'ЭЦП фирм (тест)'
   $env:ESEP_VAULT_ROBOTKEY = 'ESEP-RobotKey-TEST'
   $env:ESEP_VAULT_LOGS = 'C:\ESEP\vault\logs-test'
   $env:ESEP_VAULT_ECPDIR = 'C:\ESEP\ЭЦП-тест'
   pwsh -NoProfile -File C:\ESEP\vault\vault-inbox.ps1 -DryRun
   pwsh -NoProfile -File C:\ESEP\vault\vault-inbox.ps1
   ```
3. Ключи — только тестовые ключи НУЦ с pki.gov.kz (раздел для разработчиков), у демо-фирмы — БИН из тестового ключа.

## Проверка на тесте (тестировщик)
Скрипты по умолчанию работают с боевым кабинетом. Для теста — те же файлы, другие настройки через переменные окружения
(только в этом окне PowerShell):
1. В хранилище своей учёткой: организация ESEP → новая коллекция **«ЭЦП фирм (тест)»**, служебной учётке — доступ «Может редактировать».
2. Ключ робота тестового кабинета (test.esepx.kz, «Управление») — в Диспетчер учётных данных отдельной записью:
   `cmdkey /generic:ESEP-RobotKey-TEST /user:robot /pass`
3. PowerShell:
   ```
   $env:ESEP_VAULT_API = 'https://ovupvwfxkueisrdputys.supabase.co/functions/v1/robot-api'
   $env:ESEP_VAULT_COLLECTION = 'ЭЦП фирм (тест)'
   $env:ESEP_VAULT_ROBOTKEY = 'ESEP-RobotKey-TEST'
   $env:ESEP_VAULT_LOGS = 'C:\ESEP\vault\logs-test'
   powershell -NoProfile -ExecutionPolicy Bypass -File C:\ESEP\vault\vault-sync.ps1 -DryRun
   powershell -NoProfile -ExecutionPolicy Bypass -File C:\ESEP\vault\vault-sync.ps1
   ```
   Дочерний `powershell` переменные окна наследует. Ошибки теста уходят в «Ошибки» тестового кабинета.
   Выставлять **все четыре переменные вместе**: без `ESEP_VAULT_ROBOTKEY` скрипт отправит в тестовый кабинет боевой ключ робота
   (там просто 401, но так делать не надо).
4. Проверить в приложении Bitwarden: записи появились в «ЭЦП фирм (тест)», у записи поля — по одному на строку (БИН, Путь к ЭЦП…),
   а не одно поле с `{"value":…}`. Повторный запуск дублей не создаёт.
Также есть `ESEP_VAULT_SERVER`, `ESEP_VAULT_ORG`, `ESEP_VAULT_BWDATA` (другой сервер хранилища — с отдельной папкой bw-data).

## Роботы UiPath (следующий этап — правка в Studio)
Общий шаг `ops/uipath/Хранилище ЭЦП.xaml` скопировать в проект робота. Он вызывает `vault-read.ps1` и отдаёт DataTable
**с теми же столбцами, что Access**: «Наименование компании», «БИН/ИИН», «Путь к эцп», «Пароль ЭЦП», «URL», «Chat ID» (пусто), «ТооИп».
- Аргументы: `in_БИН` (String) — пусто = все фирмы, или БИН через запятую (запуск из фирмы — только её БИН);
  `ТаблицаЭЦП` (Out DataTable) — привязать к той же переменной, куда раньше шла таблица Access.
- В роботе заменить «Connect to Database» + «Execute Query `SELECT * FROM [Список партнеров]`» на «Invoke Workflow File» этого шага.
  Остальное (поиск строки по БИН, «нет пути» → ошибка в кабинет, фильтр по «Путь к эцп») — как было; в текстах ошибок
  «в файле паролей» → «в хранилище ЭЦП». Фирма без пароля → ошибка «нет пароля ЭЦП в хранилище» действием `error` своего робота.
- Пароль ЭЦП не выводить в Log Message, не класть в аргументы Invoke Process и в файлы. У всех действий робота, где есть
  пароль или таблица ЭЦП (Invoke Workflow File этого шага, Assign, Type Into пароля и т. п.), поставить галочку **Private** —
  иначе при уровне журнала Verbose UiPath отправит значения в Orchestrator (облако за рубежом). В самом шаге она стоит
  у Invoke Power Shell; у Assign — поставить в Studio, если там есть такая галочка.
- Если xaml не открывается в Studio (другая версия пакетов) — собрать вручную из трёх действий:
  1) **Invoke Power Shell**, TypeArgument = `DataTable`, IsScript = ✔, CommandText:
     `"Set-ExecutionPolicy -Scope Process -ExecutionPolicy Bypass -Force; & 'C:\ESEP\vault\vault-read.ps1' -Bin ('" + If(in_БИН, "").Replace("'", "") + "' -split ',')"`,
     Output → переменная `результат` (Collection<DataTable>);
  2) **Throw**, если `результат Is Nothing OrElse результат.Count = 0`;
  3) **Assign** `ТаблицаЭЦП = результат(0)`.
- Кто куда: «Мониторинг КН», «Статистика» — этот шаг вместо Access. «Диагностика поступлений и реализаций»,
  «Журнал отсутствующих оригиналов» — паролей не нужно: название и адрес 1С берут из robot-api `firms`, Access убрать.
- Ошибки шага (нет связи с хранилищем, неверный пароль служебной учётки) — исключение: робот ловит его в Try Catch и
  шлёт `error` в кабинет, по фирмам не идёт.

## Безопасность
- Под пользователем User можно достать пароль служебной учётки, а значит и все пароли ЭЦП: пароль на вход в Windows,
  BitLocker на диске, удалённый доступ — только своим.
- Не включать `bw serve` (он держит хранилище открытым без пароля).
- Обновление bw CLI — только вместе с Vaultwarden на сервере (`IMAGE` в `ops/kz/vault.sh`).
