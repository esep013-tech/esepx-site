# Задание «Хранилище: новые фирмы» (Планировщик Windows на компьютере ESEP, раз в 15 минут; установка — README.md).
# Новая фирма в кабинете → запись «<название> — <БИН>» в коллекции «ЭЦП фирм» с пустыми паролем ЭЦП и путём к ключу;
# Жанна только дописывает. Существующие записи (и удалённые в корзину) не трогает никогда; фирма ушла в архив — запись остаётся.
# Журнал: C:\ESEP\vault\logs\vault-sync-ГГГГ-ММ.log — только счёт и БИН, без паролей.
# Ошибка → «Управление» → «Ошибки» кабинета (не чаще раза в 6 часов на одинаковый текст).
#   -DryRun      только показать, какие записи были бы созданы
#   -ErrorRobot  код робота, под которым ошибка попадёт в «Ошибки» (своего «робота» у хранилища нет)
param([switch]$DryRun, [string]$ErrorRobot = 'kn_monitoring')
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'vault-common.ps1')

$log = 'vault-sync'
$lock = $null; $vault = $null; $code = 0
try {
  $firms = @(Get-EsepCabinetFirms)
  $lock = Enter-EsepVaultLock
  $vault = Open-EsepVault
  $have = @{}
  foreach ($it in (Get-EsepVaultItems $vault -WithTrash)) { $b = Get-EsepItemBin $it; if ($b) { $have[$b] = $true } }
  $before = $have.Count
  $new = @($firms | Where-Object { $_.bin -and -not $have.ContainsKey([string]$_.bin) })
  $made = @(); $failed = @()
  foreach ($f in $new) {
    $bin = [string]$f.bin
    if ($DryRun) { $made += $bin; continue }
    try {
      New-EsepVaultItem $vault $bin ([string]$f.name) @{ 'ТооИп' = (Get-EsepTooIp ([string]$f.name)) } | Out-Null
      $have[$bin] = $true
      $made += $bin
    } catch { $failed += ($bin + ' (' + $_.Exception.Message + ')') }
  }
  $what = if ($DryRun) { 'создал бы' } else { 'создано' }
  if ($made.Count -or $DryRun) {
    Write-EsepVaultLog $log ("фирм в кабинете {0}, записей в хранилище было {1}, {2} {3}: {4}" -f $firms.Count, $before, $what, $made.Count, ($made -join ', '))
  }
  if ($failed.Count) { throw ('не создал записи: ' + ($failed -join '; ')) }
} catch {
  $msg = $_.Exception.Message
  Write-EsepVaultLog $log ('ОШИБКА: ' + $msg)
  if (-not $DryRun) { Send-EsepVaultError ('задание «новые фирмы»: ' + $msg) $ErrorRobot }
  $code = 1
} finally {
  if ($vault) { Close-EsepVault $vault }
  Exit-EsepVaultLock $lock
}
exit $code
