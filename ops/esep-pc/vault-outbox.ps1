# Задание «Хранилище: выдача владельцу» (Планировщик Windows на компьютере ESEP, раз в 5 минут; установка — README.md, шаг 10).
# Владелец фирмы потерял ключ ЭЦП или пароль и запросил копию в кабинете; администратор ESEP подтвердил её в «Управление» → «Выдача ключей»
# (после звонка владельцу). Здесь: забрать подтверждённые заявки (robot-api out_take) → найти запись фирмы в хранилище по БИН → взять
# секрет (Get-EsepVaultSecret: ключ ЭЦП — только из папки ключей C:\ESEP\ЭЦП\<БИН>\, прежние — из <БИН>\архив\ и <БИН>\прежний\;
# пароли — из полей записи) → зашифровать под открытый ключ браузера владельца (Protect-EsepForBrowser: RSA-OAEP 4096 + AES-256-GCM,
# AAD = id|company_id|kind) → out_done. Сервер кабинета секрет не видит; скачать можно один раз и только в том браузере, где запрашивали.
# Пароль пользователя «Робот» в 1С не выдаётся (кабинет такую заявку не принимает; логин «Робот» в записи — отказ).
# Открытый текст — только в памяти; временных файлов нет; в журнал — только БИН, вид и код результата (решение Жанны 08.12.2026).
# Ключ к robot-api — ключ почтового ящика (Диспетчер учётных данных «ESEP-InboxKey»); ключ робота «ESEP-RobotKey» — только для строки в «Ошибках».
# Только PowerShell 7.4+ (AES-GCM с размером тега, импорт открытого ключа SPKI).
#   -DryRun   забрать и зашифровать, но кабинету не отвечать (заявки вернутся в очередь через 15 минут)
#   -Limit    сколько заявок за раз (по умолчанию 10)
#   -ErrorRobot  код робота для строки в «Управление» → «Ошибки»
#Requires -Version 7.4
param([switch]$DryRun, [int]$Limit = 10, [string]$ErrorRobot = 'kn_monitoring')
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'vault-common.ps1')

$log = 'vault-outbox'
$Final = @('not_found_vault', 'no_file', 'bad_pubkey', 'refused', 'too_big')
class OutFail : System.Exception { [string]$Code; OutFail([string]$c, [string]$m) : base($m) { $this.Code = $c } }
function Fail([string]$Code, [string]$Text) { throw [OutFail]::new($Code, $Text) }

$lock = $null; $vault = $null; $code = 0; $done = 0; $bad = 0; $later = 0
try {
  $r = Invoke-EsepRobotApi @{ action = 'out_take'; limit = $Limit } -Cred $script:EsepVault.CredInboxKey
  $items = @($r.items)
  if (-not $items.Count) { exit 0 }
  $lock = Enter-EsepVaultLock
  $vault = Open-EsepVault
  $byBin = @{}
  foreach ($vi in (Get-EsepVaultItems $vault)) {
    if (-not (Test-EsepItemActive $vi)) { continue }
    $b = Get-EsepItemBin $vi; if ($b -and -not $byBin.ContainsKey($b)) { $byBin[$b] = $vi }
  }
  foreach ($it in $items) {
    $id = [string]$it.id; $bin = ([string]$it.bin) -replace '\D', ''; $kind = [string]$it.kind
    $s = $null; $payload = $null; $plain = $null
    try {
      if ($id -notmatch '^[0-9a-fA-F-]{36}$') { Fail 'bad_pubkey' 'неверный id заявки' }
      if ($kind -match 'robot') { Fail 'refused' 'пароль «Робота» 1С не выдаётся никому' }
      if ($bin.Length -ne 12) { Fail 'not_found_vault' 'у фирмы в кабинете нет БИН/ИИН' }
      $vi = $byBin[$bin]
      if (-not $vi) { Fail 'not_found_vault' 'в хранилище нет записи фирмы' }
      $s = Get-EsepVaultSecret $vi $kind $bin
      if ($s.Code -ne 'ok') { Fail $s.Code $s.Text }
      $payload = [ordered]@{ v = 1; id = $id; company_id = [string]$it.company_id; kind = $kind; bin = $bin; at = (Get-Date).ToUniversalTime().ToString('o') }
      foreach ($k in $s.Data.Keys) { $payload[$k] = $s.Data[$k] }
      $plain = [Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -InputObject $payload -Depth 5 -Compress))
      try { $box = Protect-EsepForBrowser ([string]$it.pubkey) ($id + '|' + [string]$it.company_id + '|' + $kind) $plain }
      catch { Fail 'bad_pubkey' ('ключ браузера не подошёл: ' + $_.Exception.Message) }
      if (($box.ek.Length + $box.ct.Length) -gt 690000) { Fail 'too_big' 'конверт больше 690 000 знаков' }
      $files = 0; if ($s.Meta.ContainsKey('files')) { $files = $s.Meta.files }
      if ($DryRun) { Write-EsepVaultLog $log ("проверка: $bin $kind — готово к выдаче, файлов $files"); continue }
      Invoke-EsepRobotApi @{ action = 'out_done'; id = $id; env = $box; meta = $s.Meta } -TimeoutSec 120 -Cred $script:EsepVault.CredInboxKey | Out-Null
      Write-EsepVaultLog $log ("выдано: $bin $kind, файлов $files")
      $done++
    } catch {
      $ex = $_.Exception; $c = if ($ex -is [OutFail]) { $ex.Code } else { 'vault_down' }
      $t = $ex.Message; if ($t.Length -gt 300) { $t = $t.Substring(0, 300) }
      if ($Final -contains $c) { $bad++ } else { $later++ }
      Write-EsepVaultLog $log ("не выдано: $bin $kind — $c" + $(if ($Final -contains $c) { '' } else { ': ' + $t }))
      if (-not $DryRun) {
        # владельцу — текст кабинета по коду; свой текст — только у «refused» (без путей и секретов)
        try { Invoke-EsepRobotApi @{ action = 'out_error'; id = $id; code = $c; text = $(if ($c -eq 'refused' -or $Final -notcontains $c) { $t } else { '' }) } -Cred $script:EsepVault.CredInboxKey | Out-Null } catch { }
        if ($Final -notcontains $c) { Send-EsepVaultError ('выдача владельцу: ' + $bin + ' ' + $kind + ' — ' + $t) $ErrorRobot }
      }
    } finally {
      if ($plain) { [Array]::Clear($plain, 0, $plain.Length) }
      $s = $null; $payload = $null; $plain = $null
    }
  }
  Write-EsepVaultLog $log ("заявок {0}: выдано {1}, отказ {2}, повтор позже {3}" -f $items.Count, $done, $bad, $later)
} catch {
  $msg = $_.Exception.Message
  Write-EsepVaultLog $log ('ОШИБКА: ' + $msg)
  if (-not $DryRun) { Send-EsepVaultError ('выдача владельцу: ' + $msg) $ErrorRobot }
  $code = 1
} finally {
  if ($vault) { Close-EsepVault $vault }
  Exit-EsepVaultLock $lock
  [GC]::Collect()
}
exit $code
