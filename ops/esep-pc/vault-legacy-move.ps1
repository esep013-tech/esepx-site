# Разовый уход с Яндекс.Диска (ответ Жанны 09.12.2026, карточка docs/tasks/2026-12-09-ecp-tolko-kabinet.md).
# Для записей коллекции «ЭЦП фирм», где «Путь к ЭЦП» ведёт вне папки ключей компьютера ESEP (Яндекс.Диск или другая папка):
# файл ключа копируется в C:\ESEP\ЭЦП\<БИН>\прежний\, SHA-256 копии сверяется с исходником, «Путь к ЭЦП» переписывается на копию
# (старый путь — в истории записи), в заметке — «Прежний ключ перенесён с Яндекс.Диска дд.мм.гггг». Роботы работают на прежнем ключе,
# пока клиент не загрузит ключ в кабинет (тогда vault-inbox.ps1 уносит «прежний» в архив). Срока нет.
# Исходник на Яндекс.Диске НЕ удаляется — его, Access и папку ключей Жанна удаляет сама через неделю проверки (README.md).
# Файл не найден — БИН в итоге «нет файла», запись не трогается. Повтор безопасен: перенесённые записи уже в папке ключей — пропускаются.
# На экран и в журнал — только БИН, откуда (Яндекс.Диск / другая папка) и итог; без путей и паролей.
# Запуск (PowerShell под пользователем User на компьютере ESEP, папка C:\ESEP\vault):
#   powershell -ExecutionPolicy Bypass -File C:\ESEP\vault\vault-legacy-move.ps1 -DryRun   # сначала: только показать
#   powershell -ExecutionPolicy Bypass -File C:\ESEP\vault\vault-legacy-move.ps1           # перенос
#   -Bin  только эти БИН (проверить на одной-двух фирмах)
param([switch]$DryRun, [string[]]$Bin = @())
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'vault-common.ps1')

$log = 'vault-legacy-move'
$only = @{}
foreach ($x in $Bin) { $d = ([string]$x) -replace '\D', ''; if ($d) { $only[$d] = $true } }
$lock = $null; $vault = $null; $code = 0
$cnt = [ordered]@{ moved = 0; dry = 0; inside = 0; nopath = 0; nofile = 0; hash = 0; error = 0 }
$noFile = @(); $bad = @()
try {
  if (-not (Test-Path -LiteralPath $script:EsepVault.EcpDir -PathType Container)) { throw "Нет папки ключей $($script:EsepVault.EcpDir) — README.md, шаг 1" }
  $lock = Enter-EsepVaultLock
  $vault = Open-EsepVault
  $seen = @{}
  foreach ($it in @(Get-EsepVaultItems $vault)) {
    $b = Get-EsepItemBin $it
    if (-not $b -or $seen.ContainsKey($b)) { continue }
    if ($only.Count -and -not $only.ContainsKey($b)) { continue }
    $seen[$b] = $true
    try {
      $r = Copy-EsepLegacyEcp $vault $it $b -DryRun:$DryRun
      $cnt[$r.Code]++
      switch ($r.Code) {
        'moved'  { Write-EsepVaultLog $log ("$b — перенесён ($($r.From) → «прежний»), SHA-256 совпал") }
        'dry'    { Write-EsepVaultLog $log ("$b — перенёс бы ($($r.From))") }
        'nofile' { $noFile += $b; Write-EsepVaultLog $log ("$b — нет файла ($($r.From)): запись не тронута") }
        'hash'   { $bad += $b; Write-EsepVaultLog $log ("$b — копия не совпала по SHA-256: запись не тронута") }
      }
    } catch {
      $cnt['error']++; $bad += $b
      $t = $_.Exception.Message; if ($t.Length -gt 300) { $t = $t.Substring(0, 300) }
      Write-EsepVaultLog $log ("$b — ОШИБКА: $t")
    }
  }
  $what = if ($DryRun) { 'перенёс бы ' + $cnt['dry'] } else { 'перенесено ' + $cnt['moved'] }
  Write-EsepVaultLog $log ("записей {0}: {1}; уже в папке ключей {2}; без ключа {3}; нет файла {4}{5}; ошибок {6}{7}" -f $seen.Count, $what, $cnt['inside'], $cnt['nopath'],
    $cnt['nofile'], $(if ($noFile.Count) { ' (' + ($noFile -join ', ') + ')' } else { '' }), ($cnt['hash'] + $cnt['error']), $(if ($bad.Count) { ' (' + ($bad -join ', ') + ')' } else { '' }))
  if ($noFile.Count -or $bad.Count) { $code = 2 }
} catch {
  Write-EsepVaultLog $log ('ОШИБКА: ' + $_.Exception.Message)
  $code = 1
} finally {
  if ($vault) { Close-EsepVault $vault }
  Exit-EsepVaultLock $lock
}
exit $code
