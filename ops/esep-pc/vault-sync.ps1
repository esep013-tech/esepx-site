# Задание «Хранилище: новые фирмы» (Планировщик Windows на компьютере ESEP, раз в 15 минут; установка — README.md).
# Новая фирма в кабинете → запись «<название> — <БИН>» в коллекции «ЭЦП фирм» с пустыми паролем ЭЦП и путём к ключу;
# Жанна только дописывает. Существующие записи (и удалённые в корзину) не трогает никогда; фирма ушла в архив — запись остаётся.
# Затем сообщает кабинету (robot-api vault_report), у каких фирм ключ ЭЦП уже есть в хранилище — только БИН (без паролей и путей):
# по этому кабинет пишет «роботы пока работают на прежнем ключе ESEP» вместо «нет ключа ЭЦП» (08.12.2026; с 09.12.2026 — только ключи,
# лежащие в папке фирмы C:\ESEP\ЭЦП\<БИН>\, и число записей с ключом вне неё — Яндекс.Диск, для «Управление → Ошибки»).
# С 10.12.2026 ещё сверяет, что каждый действующий ключ ЭЦП лежит вложением в записи фирмы (SHA-256 файла = вложение), иначе дозагружает:
# так ключи попадают в ночную копию хранилища (карточка 2026-12-10-robot-v-vault-i-kopii, часть Б); не вышло — «Ошибки».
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
  $items = @(Get-EsepVaultItems $vault -WithTrash)
  foreach ($it in $items) { $b = Get-EsepItemBin $it; if ($b) { $have[$b] = $true } }
  $before = $have.Count
  $new = @($firms | Where-Object { $_.bin -and -not $have.ContainsKey([string]$_.bin) })
  $made = @(); $failed = @()
  foreach ($f in $new) {
    $bin = [string]$f.bin
    if ($DryRun) { $made += $bin; continue }
    try {
      New-EsepVaultItem $vault $bin ([string]$f.name) | Out-Null
      $have[$bin] = $true
      $made += $bin
    } catch { $failed += ($bin + ' (' + $_.Exception.Message + ')') }
  }
  $what = if ($DryRun) { 'создал бы' } else { 'создано' }
  if ($made.Count -or $DryRun) {
    Write-EsepVaultLog $log ("фирм в кабинете {0}, записей в хранилище было {1}, {2} {3}: {4}" -f $firms.Count, $before, $what, $made.Count, ($made -join ', '))
  }
  # у каких фирм ключ ЭЦП лежит в папке ключей — в кабинет только БИН и число ключей вне папки; в журнал — только числа, когда изменились
  $ecp = @(Get-EsepVaultEcpBins $items)
  $out = Get-EsepVaultOutsideCount $items
  # 10.12.2026: каждый действующий ключ — и вложением в записи фирмы (тогда он в ночной копии хранилища); нет — дозагрузить
  $att = Sync-EsepEcpAttachments $vault $items -DryRun:$DryRun
  if ($DryRun) {
    Write-EsepVaultLog $log ("ключ ЭЦП в папке ключей у {0} фирм, вне папки (Яндекс.Диск) — {1} — отправил бы в кабинет" -f $ecp.Count, $out)
    Write-EsepVaultLog $log ("ключи ЭЦП вложением в записи: проверено {0}, дозагрузил бы {1}: {2}" -f $att.Checked, $att.Would.Count, ($att.Would -join ', '))
  }
  else {
    if ($att.Uploaded.Count) { Write-EsepVaultLog $log ("ключ ЭЦП дозагружен вложением в запись: {0}" -f ($att.Uploaded -join ', ')) }
    if ($att.Failed.Count) {
      Write-EsepVaultLog $log ("ключ ЭЦП не скопирован вложением в запись: {0}" -f ($att.Failed -join ', '))
      Send-EsepVaultError ('ключ ЭЦП не скопирован в хранилище (его нет в ночной копии): БИН ' + ($att.Failed -join ', ')) $ErrorRobot
    }
    $rep = Send-EsepVaultReport $ecp $out $att.Failed.Count
    $nf = Join-Path $script:EsepVault.Logs 'vault-report-count.txt'
    $last = ''; if (Test-Path $nf) { $last = (Get-Content $nf -Raw -Encoding UTF8).Trim() }
    $now = [string]$ecp.Count + '/' + [string]$out
    if ($last -ne $now) {
      Write-EsepVaultLog $log ("ключ ЭЦП в папке ключей у {0} фирм, отмечено в кабинете {1}; вне папки (Яндекс.Диск) — {2}" -f $ecp.Count, $rep.marked, $out)
      try { [IO.File]::WriteAllText($nf, $now, [Text.Encoding]::UTF8) } catch { }
    }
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
