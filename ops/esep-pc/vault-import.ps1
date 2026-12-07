# Разовый перенос паролей из Access («Список партнеров» в Database1.accdb) в хранилище, коллекция «ЭЦП фирм».
# Решение Жанны 07.12.2026 (заменяет 06.12 вопрос 4а): переносим только ЭЦП (путь, пароль) и пароли ЭСФ, Енбек, госзакупа.
# Читает Access напрямую (OleDb), без CSV на диске. Для каждой строки с БИН/ИИН из 12 цифр:
#   записи нет — создаёт «<Наименование компании> — <БИН>»; запись есть — только ДОПИСЫВАЕТ пустые поля, заполненное не меняет.
# Столбцы (решение Жанны 07.12.2026): «Пароль ЭЦП» → пароль записи; «Путь к эцп» → «Путь к ЭЦП»; «Пароль ЭСФ», «Пароль енбек КЗ», «Пароль гос закупа» — скрытые поля; остальное из Access не переносится;
# ТооИп — по названию фирмы. На экран — только счёт записей и БИН (без паролей и путей).
# Запуск (PowerShell под пользователем User на компьютере ESEP):
#   powershell -ExecutionPolicy Bypass -File C:\ESEP\vault\vault-import.ps1 -DryRun     # сначала: только посчитать, хранилище не трогать
#   powershell -ExecutionPolicy Bypass -File C:\ESEP\vault\vault-import.ps1             # перенос
# Ошибка «поставщик Microsoft.ACE.OLEDB… не зарегистрирован» — Access 32-битный, запускать 32-битный PowerShell:
#   C:\Windows\SysWOW64\WindowsPowerShell\v1.0\powershell.exe -ExecutionPolicy Bypass -File C:\ESEP\vault\vault-import.ps1
param(
  [string]$Database = 'C:\Users\User\YandexDisk\Жанна\Database1.accdb',
  [string]$Table = 'Список партнеров',
  [switch]$DryRun
)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'vault-common.ps1')
$log = 'vault-import'

if (-not (Test-Path -LiteralPath $Database)) { throw "Нет файла $Database (укажите -Database <путь>)" }

# 1) Access → DataTable в памяти
$dt = New-Object System.Data.DataTable
$opened = $false; $lastErr = ''
foreach ($prov in @('Microsoft.ACE.OLEDB.16.0', 'Microsoft.ACE.OLEDB.12.0')) {
  $cn = New-Object System.Data.OleDb.OleDbConnection ("Provider=$prov;Data Source=$Database;Mode=Read;")
  try {
    $cn.Open()
    $cmd = $cn.CreateCommand(); $cmd.CommandText = "SELECT * FROM [$Table]"
    $da = New-Object System.Data.OleDb.OleDbDataAdapter $cmd
    [void]$da.Fill($dt)
    $opened = $true; break
  } catch { $lastErr = $_.Exception.Message } finally { $cn.Dispose() }
}
if (-not $opened) {
  $bits = if ([Environment]::Is64BitProcess) { '64' } else { '32' }
  throw "Access не открылся ($bits-битный PowerShell): $lastErr. Если «не зарегистрирован» — запустите другой разрядности (см. начало файла)."
}

$cols = @($dt.Columns | ForEach-Object { $_.ColumnName })
function Find-Col([string]$Pattern) { foreach ($c in $cols) { if ($c -match $Pattern) { return $c } }; return $null }
$cBin  = Find-Col 'БИН|ИИН'
$cName = Find-Col '^\s*Наименование компании\s*$'
$cPath = Find-Col '^\s*Путь к эцп\s*$'
$cPass = Find-Col '^\s*Пароль ЭЦП\s*$'
$cUrl  = Find-Col '^\s*URL\s*$'
$cToo  = Find-Col '^\s*ТооИп\s*$'
if (-not $cBin) { throw "В таблице «$Table» нет столбца с БИН/ИИН" }
$known = @($cBin, $cName, $cPath, $cPass, $cUrl, $cToo) | Where-Object { $_ }
$skip = '^\s*(Код|ID|Chat ID)\s*$'
# Решение Жанны 07.12.2026: из Access переносим только путь и пароль ЭЦП, пароли ЭСФ, Енбек и госзакупа
$onlyExtra = '^\s*(Пароль ЭСФ|Пароль енбек КЗ|Пароль гос закупа)\s*$'
$extraCols = @($cols | Where-Object { $known -notcontains $_ -and $_ -notmatch $skip -and $_ -match $onlyExtra })

function Get-Cell($Row, $Col) { if (-not $Col) { return '' }; $v = $Row[$Col]; if ($v -is [DBNull] -or $null -eq $v) { return '' }; return ([string]$v).Trim() }

# строки Access → по БИН (повтор БИН — дописываем в первую)
$byBin = [ordered]@{}; $noBin = @(); $dup = 0; $n = 0
foreach ($row in $dt.Rows) {
  $n++
  $bin = (Get-Cell $row $cBin) -replace '\D', ''
  if ($bin.Length -ne 12) { $noBin += $n; continue }
  if (-not $byBin.Contains($bin)) {
    $byBin[$bin] = @{ name = ''; values = @{}; extra = [ordered]@{} }
  } else { $dup++ }
  $e = $byBin[$bin]
  if (-not $e.name) { $e.name = Get-Cell $row $cName }
  $map = @{ 'Пароль ЭЦП' = $cPass; 'Путь к ЭЦП' = $cPath }
  foreach ($k in $map.Keys) { $v = Get-Cell $row $map[$k]; if ($v -and -not $e.values[$k]) { $e.values[$k] = $v } }
  foreach ($c in $extraCols) {
    $v = Get-Cell $row $c
    if ($v -and -not $e.extra.Contains($c)) {
      $hidden = $c -match 'парол|pass|пин|pin|секрет|secret'
      $e.extra[$c] = @{ value = $v; type = $(if ($hidden) { 1 } else { 0 }) }
    }
  }
}
$dt.Clear(); $dt.Dispose()

Write-EsepVaultLog $log ("Access: строк {0}, фирм (разных БИН) {1}, повторов БИН {2}, без БИН/ИИН из 12 цифр {3}{4}" -f $n, $byBin.Count, $dup, $noBin.Count, $(if ($noBin.Count) { ' (строки ' + ($noBin -join ', ') + ')' } else { '' }))
Write-EsepVaultLog $log ("Доп. столбцы → поля записи: " + $(if ($extraCols.Count) { $extraCols -join ', ' } else { 'нет' }))

# 2) в хранилище
$created = @(); $filled = @(); $same = 0; $failed = @(); $inTrash = @()
$lock = $null; $vault = $null; $code = 0
try {
  if (-not $DryRun) {
    $lock = Enter-EsepVaultLock
    $vault = Open-EsepVault
    $items = @{}
    # с корзиной: фирму, удалённую вручную, заново не создаём (запись в корзине не дописываем)
    foreach ($it in (Get-EsepVaultItems $vault -WithTrash)) { $b = Get-EsepItemBin $it; if ($b -and -not $items.ContainsKey($b)) { $items[$b] = $it } }
  }
  foreach ($bin in $byBin.Keys) {
    $e = $byBin[$bin]
    if ($DryRun) { continue }
    try {
      if (-not $items.ContainsKey($bin)) {
        $vals = @{} + $e.values
        if (-not $vals['ТооИп']) { $vals['ТооИп'] = Get-EsepTooIp $e.name }
        $x = @{}; foreach ($k in $e.extra.Keys) { $x[$k] = $e.extra[$k] }
        New-EsepVaultItem $vault $bin $e.name $vals $x | Out-Null
        $created += $bin
        continue
      }
      # запись есть — дописываем только пустое; в корзине — не трогаем
      $it = $items[$bin]; $changed = $false
      if ($it.PSObject.Properties['deletedDate'] -and $it.deletedDate) { $inTrash += $bin; continue }
      if ($e.values['Пароль ЭЦП'] -and -not (Get-EsepItemPassword $it)) { $it.login.password = $e.values['Пароль ЭЦП']; $changed = $true }
      $list = @(); if ($it.PSObject.Properties['fields'] -and $it.fields) { $list = @($it.fields) }
      $want = [ordered]@{}
      foreach ($k in @('Путь к ЭЦП', 'URL 1С', 'ТооИп')) { if ($e.values[$k]) { $want[$k] = @{ value = $e.values[$k]; type = 0 } } }
      if ($e.name) { $want['Наименование'] = @{ value = $e.name; type = 0 } }
      foreach ($k in $e.extra.Keys) { $want[$k] = $e.extra[$k] }
      foreach ($k in $want.Keys) {
        $f = $list | Where-Object { [string]$_.name -eq $k } | Select-Object -First 1
        if ($f) {
          if (-not [string]$f.value) { $f.value = $want[$k].value; $changed = $true }
        } else {
          $list += [pscustomobject]@{ name = $k; value = $want[$k].value; type = $want[$k].type; linkedId = $null }; $changed = $true
        }
      }
      if ($changed) {
        if ($it.PSObject.Properties['fields']) { $it.fields = $list } else { $it | Add-Member -NotePropertyName fields -NotePropertyValue $list }
        Save-EsepVaultItem $vault $it
        $filled += $bin
      } else { $same++ }
    } catch { $failed += ($bin + ' (' + $_.Exception.Message + ')') }
  }
  if (-not $DryRun) { $after = @(Get-EsepVaultItems $vault).Count }
} catch {
  Write-EsepVaultLog $log ('ОШИБКА: ' + $_.Exception.Message); $code = 1
} finally {
  if ($vault) { Close-EsepVault $vault }
  Exit-EsepVaultLock $lock
}

$noPass = @($byBin.Keys | Where-Object { -not $byBin[$_].values['Пароль ЭЦП'] })
$noPath = @($byBin.Keys | Where-Object { -not $byBin[$_].values['Путь к ЭЦП'] })
if ($DryRun) {
  Write-EsepVaultLog $log 'Проверка без записи (-DryRun): хранилище не трогал.'
} elseif ($code -eq 0) {
  Write-EsepVaultLog $log ("Хранилище: создано {0}, дописано {1}, без изменений {2}, ошибок {3}; записей в коллекции теперь {4}" -f $created.Count, $filled.Count, $same, $failed.Count, $after)
  foreach ($f in $failed) { Write-EsepVaultLog $log ('  не перенесено: ' + $f) }
  if ($inTrash.Count) { Write-EsepVaultLog $log ('В корзине хранилища, не тронуто: ' + ($inTrash -join ', ')) }
}
Write-EsepVaultLog $log ("Без пароля ЭЦП в Access ({0}): {1}" -f $noPass.Count, ($noPass -join ', '))
Write-EsepVaultLog $log ("Без пути к ЭЦП в Access ({0}): {1}" -f $noPath.Count, ($noPath -join ', '))
$byBin.Clear(); [GC]::Collect()
if ($failed.Count) { $code = 1 }
exit $code
