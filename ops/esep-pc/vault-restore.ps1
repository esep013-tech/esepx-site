# Открыть копию хранилища .esepbak (vault-backup.ps1) паролем копии — восстановление Vaultwarden на новом сервере или ежемесячная проверка.
# Карточка docs/tasks/2026-12-10-robot-v-vault-i-kopii.md, часть Б; порядок восстановления — ops/kz/vault.md, «Восстановление на новом сервере».
# Работает на любом компьютере с PowerShell 7.4+: нужны только этот файл, vault-common.ps1 рядом и пароль копии (бумага в сейфе).
#   pwsh -NoProfile -File vault-restore.ps1 -File C:\ESEP\backup\vault-2026-12-10.esepbak -Out D:\restore
#        → D:\restore\vault-2026-12-10.tar.gz (внутри db.sqlite3, attachments, rsa_key* — ключ подписи сервера ОТКРЫТЫМ:
#          перенести на сервер и сразу удалить отсюда и с сервера после восстановления)
#   pwsh -NoProfile -File vault-restore.ps1 -File C:\ESEP\backup\vault-2026-12-10.esepbak -Check
#        → только проверить в памяти, что копия открывается и внутри база хранилища; ничего не пишет (раз в месяц — README, шаг 11)
# Пароль копии спрашивается с экрана (не виден при вводе, не попадает в журнал и историю команд).
# -FromCred — взять пароль из Диспетчера учётных данных («ESEP-Backup»), только на компьютере ESEP и только вместе с -Check.
#Requires -Version 7.4
param([Parameter(Mandatory = $true)][string]$File, [string]$Out = '', [switch]$Check, [switch]$FromCred)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'vault-common.ps1')

$plain = $null; $to = ''
try {
  if (-not (Test-Path -LiteralPath $File -PathType Leaf)) { throw "нет файла $File" }
  if (-not $Check -and -not $Out) { throw 'укажите -Out <папка> (куда положить архив) или -Check (только проверить)' }
  if ($FromCred -and -not $Check) { throw '-FromCred — только с -Check: для восстановления пароль вводится с бумаги' }
  $leaf = Split-Path $File -Leaf
  if ($leaf -notmatch '^vault-(\d{4}-\d{2}-\d{2})\.esepbak$') { throw 'имя файла должно быть vault-ГГГГ-ММ-ДД.esepbak' }
  $tarName = 'vault-' + $Matches[1] + '.tar.gz'
  if ((Get-Item -LiteralPath $File).Length -gt $script:EsepBakMaxBytes) { throw 'копия больше предела для расшифровки в памяти — сообщите Claude' }
  $data = [IO.File]::ReadAllBytes($File)
  if ($FromCred) { $pass = (Get-EsepCred $script:EsepVault.CredBackupPass).Secret }
  else {
    $sec = Read-Host -AsSecureString 'Пароль копии'
    $pass = [Net.NetworkCredential]::new('', $sec).Password; $sec.Dispose()
  }
  $plain = Unprotect-EsepBackup $data $pass
  $pass = $null
  $info = Test-EsepVaultTar $plain
  $what = "файлов {0}, вложений {1}, ключ подписи сервера: {2}, настройки: {3}" -f $info.Files, $info.Attachments, $(if ($info.RsaKey) { 'есть' } else { 'НЕТ' }), $(if ($info.Config) { 'есть' } else { 'нет' })
  if ($Check) { Write-Host ("✓ Копия {0} открывается паролем, внутри база хранилища (db.sqlite3); {1}." -f $leaf, $what); exit 0 }

  if (-not (Test-Path -LiteralPath $Out -PathType Container)) { New-Item -ItemType Directory -Path $Out -Force | Out-Null }
  $to = Join-Path $Out $tarName
  if (Test-Path -LiteralPath $to) { throw "$to уже есть — удалите его или укажите другую папку" }
  [IO.File]::WriteAllBytes($to + '.part', $plain)
  Move-Item -LiteralPath ($to + '.part') -Destination $to
  Write-Host ("✓ {0} → {1}; {2}." -f $leaf, $to, $what)
  Write-Host 'Внутри — ключ подписи сервера (rsa_key) в открытом виде: перенесите архив на сервер (ops/kz/vault.md) и сразу удалите его здесь.'
} catch {
  if ($to -and (Test-Path -LiteralPath ($to + '.part'))) { Remove-Item -LiteralPath ($to + '.part') -Force -ErrorAction SilentlyContinue }
  Write-Host ('ОШИБКА: ' + $_.Exception.Message) -ForegroundColor Red
  exit 1
} finally { Clear-EsepBytes $plain }
