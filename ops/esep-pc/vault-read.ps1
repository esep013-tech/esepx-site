# Таблица ЭЦП фирм из хранилища — для роботов UiPath (шаг ops/uipath/Хранилище ЭЦП.xaml, «Invoke Power Shell»).
# Заменяет чтение Access «Список партнеров»: столбцы те же, что давал Access, поэтому дальше робот работает как раньше:
#   «Наименование компании», «БИН/ИИН», «Путь к эцп», «Пароль ЭЦП», «URL», «Chat ID» (всегда пусто — Chat ID роботам не нужен,
#   решение 04.12.2026), «ТооИп» (по названию: ТОО/ИП).
# Разблокирует хранилище один раз, читает коллекцию «ЭЦП фирм», сразу блокирует. Пароли остаются только в памяти процесса робота:
# ничего не пишет на диск и в журнал. Возвращает один объект System.Data.DataTable.
#   -Bin  только эти БИН (запуск из фирмы — только эта фирма)
#   -Pending  для «Проверки ключа ЭЦП» (ops/uipath/README-gost.md): «Путь к эцп» и «Пароль ЭЦП» — из полей «Путь к ГОСТ-ключу (не проверен)» /
#             «Пароль ГОСТ-ключа (не проверен)», если они заполнены; иначе (ГОСТ-ключ уже действующий) — обычные
# С 09.12.2026 (ответ Жанны, уход с Яндекс.Диска): ключ отдаётся, только если файл лежит в папке этой фирмы на компьютере ESEP
# (C:\ESEP\ЭЦП\<БИН>\ — ключ из кабинета, или <БИН>\прежний\ — прежний ключ, перенесённый vault-legacy-move.ps1). Путь вне неё
# (Яндекс.Диск и любая другая папка) — «Путь к эцп» и «Пароль ЭЦП» пустые: робот пишет «нет ключа», кабинет напоминает загрузить ключ.
param([string[]]$Bin = @(), [switch]$Pending)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'vault-common.ps1')

$dt = New-Object System.Data.DataTable 'ЭЦП фирм'
foreach ($c in @('Наименование компании', 'БИН/ИИН', 'Путь к эцп', 'Пароль ЭЦП', 'URL', 'Chat ID', 'ТооИп')) { [void]$dt.Columns.Add($c, [string]) }
$only = @{}
foreach ($b in $Bin) { $d = ([string]$b) -replace '\D', ''; if ($d) { $only[$d] = $true } }

$lock = $null; $vault = $null
try {
  $lock = Enter-EsepVaultLock
  $vault = Open-EsepVault
  $seen = @{}
  foreach ($it in (Get-EsepVaultItems $vault)) {
    $b = Get-EsepItemBin $it
    if (-not $b -or $seen.ContainsKey($b)) { continue }
    if ($only.Count -and -not $only.ContainsKey($b)) { continue }
    $seen[$b] = $true
    $name = Get-EsepItemField $it 'Наименование'
    if (-not $name) { $name = ([string]$it.name) -replace ('\s*—\s*' + $b + '\s*$'), '' }
    $too = Get-EsepTooIp $name   # поля «ТооИп» в записи нет (решение Жанны 07.12.2026) — по названию
    $r = $dt.NewRow()
    $r['Наименование компании'] = $name
    $r['БИН/ИИН'] = $b
    $r['Путь к эцп'] = Get-EsepItemField $it 'Путь к ЭЦП'
    $r['Пароль ЭЦП'] = Get-EsepItemPassword $it
    if ($Pending -and (Get-EsepItemField $it $script:EsepGostPath)) {
      $r['Путь к эцп'] = Get-EsepItemField $it $script:EsepGostPath
      $r['Пароль ЭЦП'] = Get-EsepItemField $it $script:EsepGostPass
    }
    if (-not (Test-EsepEcpPathOk ([string]$r['Путь к эцп']) $b)) { $r['Путь к эцп'] = ''; $r['Пароль ЭЦП'] = '' }
    $r['URL'] = Get-EsepItemField $it 'URL 1С'
    $r['Chat ID'] = ''
    $r['ТооИп'] = $too
    $dt.Rows.Add($r)
  }
} finally {
  if ($vault) { Close-EsepVault $vault }
  Exit-EsepVaultLock $lock
}
Write-Output -NoEnumerate $dt
