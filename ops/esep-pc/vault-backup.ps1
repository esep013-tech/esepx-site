# Задание «ESEP Хранилище - копия» (Планировщик Windows на компьютере ESEP, каждую ночь 04:30, «запускать при пропуске»; установка — README.md, шаг 11).
# Карточка docs/tasks/2026-12-10-robot-v-vault-i-kopii.md, часть Б (ответы Жанны 10.12.2026): вторая копия хранилища Vaultwarden —
# на этом компьютере. Сервер db.esepx.kz в 03:40 делает ночную копию (база, вложения, ключи сервера — всё, включая личные записи)
# и кладёт её в закрытый бакет зашифрованной открытым ключом ESEP-Backup-<kid> (ops/kz/vault-backup.sh). Здесь:
#   1) robot-api backup_latest (ключ вида backup из Диспетчера учётных данных «ESEP-BackupKey») → имя, sha256, ссылка на чтение (10 мин);
#      такая копия уже есть в папке — только отчёт «уже есть»;
#   2) скачать в память → sha256 → ключ ESEP-Backup-<kid> → HMAC → расшифровать → проверить, что внутри tar.gz с db.sqlite3;
#   3) сразу перешифровать паролем копии («ESEP-Backup» в Диспетчере учётных данных): PBKDF2-SHA256 600 000 + AES-256-GCM →
#      <папка>\vault-ГГГГ-ММ-ДД.esepbak (.part → переименование), прочитать обратно и сверить;
#   4) хранить -Keep последних (30), старые удалить; robot-api backup_report → «Управление» → «Ошибки».
# Открытый архив на диск не пишется (всё в памяти). Журнал C:\ESEP\vault\logs\vault-backup-ГГГГ-ММ.log — имя, размер, sha256, без секретов.
# Ошибка → backup_report ok=false и «Управление» → «Ошибки» («Хранилище ЭЦП: копия хранилища: …», не чаще раза в 6 ч).
# PowerShell 7.4+ (pwsh), пользователь User (ключ ESEP-Backup-<kid> — ключ этого пользователя).
#   -DryRun      только спросить сервер и показать, что скачал бы; ничего не пишет
#   -Keep N      сколько копий хранить (по умолчанию 30)
#   -Usb <папка> разово скопировать последнюю копию .esepbak на флешку (в сейф) и сверить; сервер не спрашивает (по желанию Жанны, раз в месяц)
#Requires -Version 7.4
param([switch]$DryRun, [int]$Keep = 30, [string]$Usb = '', [string]$ErrorRobot = 'kn_monitoring')
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'vault-common.ps1')

$log = 'vault-backup'
$dir = $script:EsepVault.BackupDir
$code = 0; $name = ''; $sha = ''; $size = 0
try {
  if (-not $IsWindows) { throw 'Копия хранилища — только на компьютере ESEP (Windows)' }
  if ($Keep -lt 1 -or $Keep -gt 365) { throw '-Keep — от 1 до 365' }
  if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }   # права — по наследованию от C:\ESEP (README, шаг 1.4)

  # ---------- флешка: последняя копия → <папка>, со сверкой ----------
  if ($Usb) {
    $last = Get-ChildItem -LiteralPath $dir -File -Filter 'vault-*.esepbak' | Sort-Object Name -Descending | Select-Object -First 1
    if (-not $last) { throw "в $dir ещё нет копий" }
    if (-not (Test-Path -LiteralPath $Usb -PathType Container)) { throw "нет папки $Usb (флешка вставлена?)" }
    $to = Join-Path $Usb $last.Name
    Copy-Item -LiteralPath $last.FullName -Destination ($to + '.part') -Force
    if ((Get-EsepSha256 ($to + '.part')) -ne (Get-EsepSha256 $last.FullName)) { Remove-Item -LiteralPath ($to + '.part') -Force; throw 'копия на флешке не совпала с исходной — флешка неисправна?' }
    Move-Item -LiteralPath ($to + '.part') -Destination $to -Force
    Write-EsepVaultLog $log ("на флешку: {0} ({1} байт) — сверено" -f $last.Name, $last.Length)
    exit 0
  }

  $r = Invoke-EsepRobotApi @{ action = 'backup_latest' } 60 $script:EsepVault.CredBackupKey
  if ($r.PSObject.Properties['none'] -and $r.none) { throw 'на сервере ещё нет копии для компьютера ESEP (бакет пуст: vault.sh не перезапущен или нет открытого ключа)' }
  $name = [string]$r.name; $sha = ([string]$r.sha256).ToLowerInvariant(); $size = [long]$r.size; $kid = [string]$r.kid
  if ($name -notmatch '^vault-(\d{4}-\d{2}-\d{2})\.esepsrv$') { throw "сервер вернул странное имя копии" }
  $out = Join-Path $dir ('vault-' + $Matches[1] + '.esepbak')
  if (Test-Path -LiteralPath $out) {
    $kept = @(Get-ChildItem -LiteralPath $dir -File -Filter 'vault-*.esepbak').Count
    if (-not $DryRun) { Invoke-EsepRobotApi @{ action = 'backup_report'; name = $name; sha256 = $sha; size = $size; ok = $true; skip = $true; kept = $kept } 60 $script:EsepVault.CredBackupKey | Out-Null }
    Write-EsepVaultLog $log ("{0} уже есть ({1}), хранится копий: {2}" -f $name, (Split-Path $out -Leaf), $kept)
    exit 0
  }
  if ($size -le 0 -or $size -gt $script:EsepBakMaxBytes) { throw ("копия {0} байт — больше {1} МБ в памяти не расшифровываем, сообщите Claude" -f $size, ($script:EsepBakMaxBytes / 1MB)) }
  if ($DryRun) { Write-EsepVaultLog $log ("проверка: скачал бы {0}, размер {1} байт, kid {2}, сделана {3}" -f $name, $size, $kid, $r.at); exit 0 }

  # ---------- 2) скачать в память и открыть ключом компьютера ESEP ----------
  $base = ([Uri]$script:EsepVault.Api).GetLeftPart([UriPartial]::Authority)
  $path = [string]$r.path
  if (-not $path.StartsWith('/storage/v1/object/sign/')) { throw 'сервер не дал ссылку на копию' }
  $http = [System.Net.Http.HttpClient]::new(); $http.Timeout = [TimeSpan]::FromMinutes(15)
  try { $data = $http.GetByteArrayAsync($base + $path).GetAwaiter().GetResult() } finally { $http.Dispose() }
  if ($data.Length -ne $size) { throw ("скачано {0} байт вместо {1}" -f $data.Length, $size) }
  if ((Get-EsepSha256Bytes $data) -ne $sha) { throw 'копия повреждена при передаче (sha256 не совпал)' }
  if ((Get-EsepServerBackupKid $data) -ne $kid) { throw 'kid в файле копии не совпал с журналом сервера' }
  $kname = 'ESEP-Backup-' + $kid
  if (-not [System.Security.Cryptography.CngKey]::Exists($kname)) { throw "на компьютере ESEP нет ключа $kname (inbox-keygen.ps1 -Purpose backup)" }
  $plain = $null; $sealed = $null; $check = $null; $pass = $null
  $ck = [System.Security.Cryptography.CngKey]::Open($kname)
  try {
    $rsa = [System.Security.Cryptography.RSACng]::new($ck)
    try { $plain = Open-EsepServerBackup $data $rsa } finally { $rsa.Dispose() }
    $info = Test-EsepVaultTar $plain
    $plainSha = Get-EsepSha256Bytes $plain

    # ---------- 3) перешифровать паролем копии, записать, прочитать обратно и сверить ----------
    $pass = (Get-EsepCred $script:EsepVault.CredBackupPass).Secret
    $sealed = Protect-EsepBackup $plain $pass
    Clear-EsepBytes $plain; $plain = $null
    [IO.File]::WriteAllBytes($out + '.part', $sealed)
    $check = Unprotect-EsepBackup ([IO.File]::ReadAllBytes($out + '.part')) $pass
    $ok = (Get-EsepSha256Bytes $check) -eq $plainSha
    Clear-EsepBytes $check; $check = $null
    if (-not $ok) { Remove-Item -LiteralPath ($out + '.part') -Force; throw 'записанная копия не сошлась при проверке — диск?' }
    Move-Item -LiteralPath ($out + '.part') -Destination $out -Force
  } finally {
    Clear-EsepBytes $plain $check; $ck.Dispose(); $pass = $null
    if (Test-Path -LiteralPath ($out + '.part')) { Remove-Item -LiteralPath ($out + '.part') -Force -ErrorAction SilentlyContinue }
  }

  # ---------- 4) хранить N последних, отчёт ----------
  $kept = Remove-EsepOldBackups $dir $Keep
  Invoke-EsepRobotApi @{ action = 'backup_report'; name = $name; sha256 = $sha; size = $size; ok = $true; kept = $kept } 60 $script:EsepVault.CredBackupKey | Out-Null
  Write-EsepVaultLog $log ("{0} → {1}: {2} байт, sha256 {3}, внутри файлов {4} (вложений {5}), хранится копий: {6}" -f $name, (Split-Path $out -Leaf), $size, $sha.Substring(0, 16), $info.Files, $info.Attachments, $kept)
} catch {
  $msg = $_.Exception.Message
  Write-EsepVaultLog $log ('ОШИБКА: ' + $msg)
  if (-not $DryRun -and -not $Usb) {
    try { Invoke-EsepRobotApi @{ action = 'backup_report'; name = $name; sha256 = $sha; size = $size; ok = $false; error = $msg } 60 $script:EsepVault.CredBackupKey | Out-Null } catch { }
    Send-EsepVaultError ('копия хранилища: ' + $msg) $ErrorRobot
  }
  $code = 1
}
exit $code
