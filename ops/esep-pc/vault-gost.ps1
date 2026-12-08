# «Проверка ключа ЭЦП» (ГОСТ) на компьютере ESEP — хранилище и кабинет (карточка docs/tasks/2026-12-08-gost-avtoproverka.md,
# решения Жанны 08.12.2026: проверять без входа на госпортал — служебная страница gost-check.html + NCALayer; не принят и ключа не было —
# «Пароль ЭЦП» и «Путь к ЭЦП» очистить). Вызывает робот UiPath (ops/uipath/README-gost.md) через «Invoke Power Shell».
# Паролей в аргументах нет: всё нужное берётся из записи фирмы в хранилище. -Cert — только несекретное (строка r-json со страницы).
#   -List                          → DataTable фирм на проверке (robot-api gost_list); сначала досылает в кабинет неотправленные итоги
#   -List -Bin <БИН>               → то же, но только эта фирма (запуск из кабинета «Управление» → «Проверить», аргумент in_БИН);
#                                    фирмы нет на проверке — пустая таблица и строка в журнал
#   -Bin <БИН> -Result <код> [-Cert <r-json>] [-Text <пояснение>]
#        Result: ok — ключ подписал на странице; bad_password — NCALayer «Неверный пароль.»; wrong_owner / expired / revoked / bad_file;
#        другое (ncalayer, canceled, robot_error, portal_down …) — временная неудача: хранилище не трогается, кабинет считает попытки.
#        ok перепроверяется (владелец = фирма, срок) — иначе wrong_owner / expired. Порядок: сначала хранилище, потом кабинет
#        (robot-api gost_checked); кабинет не ответил — итог ждёт в <logs>\gost-pending\ и уходит при следующем -List.
#        Выводит одну строку: «ok» | «already» | «nothing» (в записи нет этого ключа — в кабинет временная неудача vault_nothing) |
#        «skip» (временная неудача) | «error: …» — и в журнал то же, без паролей.
# Совместим с Windows PowerShell 5.1 (UiPath) и PowerShell 7. Общий мьютекс хранилища — как у vault-read.ps1 и vault-inbox.ps1.
param([switch]$List, [string]$Bin = '', [string]$Result = '', [string]$Cert = '', [string]$Text = '', [string]$ErrorRobot = 'statistics')
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'vault-common.ps1')

$log = 'vault-gost'
$Final = @('bad_password', 'wrong_owner', 'expired', 'revoked', 'bad_file')
$queue = Join-Path $script:EsepVault.Logs 'gost-pending'

# строка r-json со страницы → несекретные поля в нашем виде
function ConvertTo-GostCert([string]$Json) {
  $c = @{}
  if (-not $Json -or -not $Json.Trim()) { return $c }
  $o = ConvertFrom-Json -InputObject $Json
  $map = @{ iin = 'owner_iin'; bin = 'owner_bin'; owner = 'owner_name'; org = 'org'; from = 'valid_from'; to = 'valid_to'; issuer = 'issuer'; alg = 'alg'; serial = 'serial' }
  foreach ($k in $map.Keys) {
    if ($o.PSObject.Properties[$k] -and [string]$o.$k) { $v = ([string]$o.$k).Trim(); if ($v.Length -gt 200) { $v = $v.Substring(0, 200) }; $c[$map[$k]] = $v }
  }
  if ($o.PSObject.Properties['result'] -and [string]$o.result) { $c['_result'] = [string]$o.result }
  return $c
}

# итог → кабинет; не ответил — сохранить (без секретов) и дослать позже
function Send-GostChecked([string]$B, [string]$R, [hashtable]$C, [string]$T) {
  $cert = @{}; foreach ($k in $C.Keys) { if ($k -ne '_result') { $cert[$k] = $C[$k] } }
  $body = @{ action = 'gost_checked'; bin = $B; result = $R; cert = $cert; text = $T }
  try {
    $r = Invoke-EsepRobotApi $body
    $what = if ($r.PSObject.Properties['already'] -and $r.already) { 'уже записано' } else { $(if ($r.PSObject.Properties['result']) { [string]$r.result } elseif ($r.PSObject.Properties['ok']) { 'ok=' + [string]$r.ok } else { 'принято' }) + $(if ($r.PSObject.Properties['code'] -and $r.code) { ' ' + $r.code } else { '' }) }
    Write-EsepVaultLog $log ("кабинет: $B — $what")
    return $true
  } catch {
    if (-not (Test-Path -LiteralPath $queue)) { New-Item -ItemType Directory -Path $queue -Force | Out-Null }
    [IO.File]::WriteAllText((Join-Path $queue ($B + '.json')), (ConvertTo-Json -InputObject $body -Depth 5 -Compress), (New-Object Text.UTF8Encoding $false))
    Write-EsepVaultLog $log ("кабинет не ответил: $B — итог ждёт отправки: " + $_.Exception.Message)
    return $false
  }
}
function Send-GostQueued {
  if (-not (Test-Path -LiteralPath $queue)) { return }
  foreach ($f in @(Get-ChildItem -LiteralPath $queue -File -Filter '*.json')) {
    try {
      $b = ConvertFrom-Json -InputObject ([IO.File]::ReadAllText($f.FullName, [Text.Encoding]::UTF8))
      $h = @{ action = 'gost_checked'; bin = [string]$b.bin; result = [string]$b.result; text = [string]$b.text; cert = @{} }
      if ($b.cert) { foreach ($p in $b.cert.PSObject.Properties) { $h.cert[$p.Name] = [string]$p.Value } }
      [void](Invoke-EsepRobotApi $h)
      Remove-Item -LiteralPath $f.FullName -Force
      Write-EsepVaultLog $log ("кабинет: дослан итог $($h.bin) — $($h.result)")
    } catch { Write-EsepVaultLog $log ("кабинет: итог $($f.BaseName) пока не дослан: " + $_.Exception.Message) }
  }
}

if ($List) {
  $dt = New-Object System.Data.DataTable 'ГОСТ-ключи на проверке'
  foreach ($c in @('БИН', 'Наименование', 'Режим', 'Файл', 'Попыток', 'company_id')) { [void]$dt.Columns.Add($c, [string]) }
  try {
    Send-GostQueued
    $only = $Bin -replace '\D', ''; if ($only.Length -ne 12) { $only = '' }
    $r = Invoke-EsepRobotApi @{ action = 'gost_list' }
    foreach ($it in @($r.items)) {
      $b = ([string]$it.bin) -replace '\D', ''; if ($b.Length -ne 12) { continue }
      if ($only -and $b -ne $only) { continue }
      $row = $dt.NewRow()
      $row['БИН'] = $b; $row['Наименование'] = [string]$it.name; $row['Режим'] = [string]$it.mode; $row['Файл'] = [string]$it.file_name
      $row['Попыток'] = [string]$it.tries; $row['company_id'] = [string]$it.company_id
      $dt.Rows.Add($row)
    }
    if ($only -and -not $dt.Rows.Count) { Write-EsepVaultLog $log ("$only — не на проверке") }
    elseif ($dt.Rows.Count) { Write-EsepVaultLog $log ('на проверке: ' + $dt.Rows.Count + $(if ($only) { " (только $only)" } else { '' })) }
  } catch {
    Write-EsepVaultLog $log ('ОШИБКА списка: ' + $_.Exception.Message)
    Send-EsepVaultError ('Проверка ключа ЭЦП: список — ' + $_.Exception.Message) $ErrorRobot
  }
  Write-Output -NoEnumerate $dt
  return
}

$Bin = $Bin -replace '\D', ''
$out = 'nothing'
try {
  if ($Bin.Length -ne 12) { throw 'нужен -Bin (12 цифр)' }
  $certInfo = ConvertTo-GostCert $Cert
  $code = ([string]$Result).Trim().ToLower() -replace '[^a-z_]', ''
  if (-not $code -and $certInfo.ContainsKey('_result')) { $code = ([string]$certInfo['_result']).ToLower() -replace '[^a-z_]', '' }
  if (-not $code) { $code = 'robot_error' }
  if ($code -eq 'ok') {
    $v = Test-EsepGostCert $Bin $certInfo
    if ($v.Code -ne 'ok') { $code = $v.Code; $Text = $v.Text }
  }
  if ($Text.Length -gt 300) { $Text = $Text.Substring(0, 300) }
  # фирма на проверке и режим — только из кабинета (иначе можно очистить действующий ключ)
  $firm = @((Invoke-EsepRobotApi @{ action = 'gost_list' }).items) | Where-Object { (([string]$_.bin) -replace '\D', '') -eq $Bin } | Select-Object -First 1
  if (-not $firm) {
    Write-EsepVaultLog $log ("$Bin — не на проверке в кабинете, пропущено ($code)")
    Write-Output 'nothing'
    return
  }
  $mode = [string]$firm.mode; $fileName = [string]$firm.file_name
  if ($code -eq 'ok' -or $Final -contains $code) {
    $lock = $null; $vault = $null
    try {
      $lock = Enter-EsepVaultLock
      $vault = Open-EsepVault
      $vi = @(Get-EsepVaultItems $vault) | Where-Object { (Get-EsepItemBin $_) -eq $Bin } | Select-Object -First 1
      if (-not $vi) { throw 'в хранилище нет записи фирмы' }
      if ($code -eq 'ok') {
        $out = if ($mode -eq 'pending') { Switch-EsepEcpPending $vault $vi $Bin $fileName } else { Confirm-EsepEcpActive $vault $vi ([string]$certInfo['valid_to']) $fileName }
      } else {
        $out = Reject-EsepEcpPending $vault $vi $Bin $mode $code $fileName
      }
    } catch {
      # хранилище не записалось — в кабинет временная неудача (статус не меняется, попытка засчитана)
      $t = $_.Exception.Message; if ($t.Length -gt 250) { $t = $t.Substring(0, 250) }
      Write-EsepVaultLog $log ("$Bin $mode $code — хранилище: ОШИБКА $t")
      Send-EsepVaultError ("Проверка ключа ЭЦП: $Bin — хранилище: $t") $ErrorRobot
      [void](Send-GostChecked $Bin 'vault_error' @{} $t)
      Write-Output ('error: ' + $t)
      return
    } finally {
      if ($vault) { Close-EsepVault $vault }
      Exit-EsepVaultLock $lock
    }
    Write-EsepVaultLog $log ("$Bin $mode $code — хранилище: $out")
    if ($out -eq 'nothing') {
      # в записи нет непроверенного ключа (и итог не записан раньше) — проверяли, скорее всего, действующий ключ: итог не засчитываем,
      # в кабинет — временная неудача (после 3 попыток — задача администратору; замечание контролёра 08.12.2026)
      [void](Send-GostChecked $Bin 'vault_nothing' @{} 'в хранилище нет непроверенного ключа этой фирмы')
      Write-Output 'nothing'
      return
    }
  } else {
    $out = 'skip'
    Write-EsepVaultLog $log ("$Bin $mode $code — временная неудача, хранилище не трогаем")
  }
  [void](Send-GostChecked $Bin $code $certInfo $Text)
  Write-Output $out
} catch {
  $t = $_.Exception.Message; if ($t.Length -gt 250) { $t = $t.Substring(0, 250) }
  Write-EsepVaultLog $log ("$Bin — ОШИБКА $t")
  Send-EsepVaultError ("Проверка ключа ЭЦП: $Bin — $t") $ErrorRobot
  Write-Output ('error: ' + $t)
}
