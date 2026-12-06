# Компьютер ESEP: хранилище паролей ЭЦП вместо Access

Сервер и учётки — `ops/kz/vault.md` (сначала он). Здесь — что поставить на компьютер ESEP (пользователь Windows **User**,
под которым работают роботы UiPath). Всё делается один раз.

| Файл | Что делает |
|---|---|
| `vault-common.ps1` | общие функции: вход в хранилище, чтение, создание записи (подключают остальные) |
| `vault-sync.ps1` | задание раз в 15 мин: новая фирма в кабинете → запись в «ЭЦП фирм» с пустыми паролем и путём |
| `vault-import.ps1` | разовый перенос из Access «Список партнеров» |
| `vault-read.ps1` | для роботов: таблица ЭЦП фирм (те же столбцы, что в Access) — вызывает `ops/uipath/Хранилище ЭЦП.xaml` |

Пароли нигде не записываются в файлы: служебная учётка — в Диспетчере учётных данных Windows (шифрует Windows,
доступно только пользователю User), записи — в памяти на время работы. Журналы (`C:\ESEP\vault\logs`) — только счёт и БИН.

## Шаг 1. Папки и файлы
1. Создать `C:\ESEP\vault` и `C:\ESEP\bw`.
2. Скопировать в `C:\ESEP\vault` четыре файла `*.ps1` из этой папки репозитория (Claude может прислать архивом).
3. Ключи ЭЦП: папка `C:\ESEP\ЭЦП\<БИН>\` (**не** внутри Яндекс.Диска, OneDrive и других синхронизируемых папок).
   Полный путь к файлу ключа — в поле «Путь к ЭЦП» записи фирмы; сам файл ключа — ещё и вложением в ту же запись (копия).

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

## Роботы UiPath (следующий этап — правка в Studio)
Общий шаг `ops/uipath/Хранилище ЭЦП.xaml` скопировать в проект робота. Он вызывает `vault-read.ps1` и отдаёт DataTable
**с теми же столбцами, что Access**: «Наименование компании», «БИН/ИИН», «Путь к эцп», «Пароль ЭЦП», «URL», «Chat ID» (пусто), «ТооИп».
- Аргументы: `in_БИН` (String) — пусто = все фирмы, или БИН через запятую (запуск из фирмы — только её БИН);
  `ТаблицаЭЦП` (Out DataTable) — привязать к той же переменной, куда раньше шла таблица Access.
- В роботе заменить «Connect to Database» + «Execute Query `SELECT * FROM [Список партнеров]`» на «Invoke Workflow File» этого шага.
  Остальное (поиск строки по БИН, «нет пути» → ошибка в кабинет, фильтр по «Путь к эцп») — как было; в текстах ошибок
  «в файле паролей» → «в хранилище ЭЦП». Фирма без пароля → ошибка «нет пароля ЭЦП в хранилище» действием `error` своего робота.
- Пароль ЭЦП не выводить в Log Message, не класть в аргументы Invoke Process и в файлы.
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
