# Ключевая пара «почтового ящика» компьютера ESEP (карточка docs/tasks/2026-12-08-ecp-cherez-kabinet.md).
# Кабинет шифрует ключи ЭЦП и пароли порталов ОТКРЫТЫМ ключом этой пары; расшифровать может только этот компьютер
# под пользователем Windows User: закрытый ключ RSA 4096 создаётся в хранилище ключей Windows (CNG, Microsoft Software Key
# Storage Provider), НЕЭКСПОРТИРУЕМЫЙ, защищён DPAPI пользователя. Резервной копии закрытого ключа нет сознательно:
# потеря компьютера = только незабранные конверты (клиенты загрузят заново), хранилище целое.
# Запуск — PowerShell 7.4+ (pwsh), под пользователем User, один раз (смена — раз в год или при подозрении):
#   pwsh -NoProfile -File C:\ESEP\vault\inbox-keygen.ps1          → боевой ключ  ESEP-Inbox-<ГГГГ-ММ-ДД>
#   pwsh -NoProfile -File C:\ESEP\vault\inbox-keygen.ps1 -Test    → тестовый ключ ESEP-Inbox-test-<ГГГГ-ММ-ДД>
# Печатает строку для cabinet/inbox-key.json (или inbox-key-test.json) и отпечаток — его Жанна сверяет в «Управление → Ошибки».
# Закрытый ключ наружу не выдаётся никогда.
#Requires -Version 7.4
param([switch]$Test, [string]$Kid = '')
$ErrorActionPreference = 'Stop'
if (-not $IsWindows) { throw 'Ключ создаётся только на компьютере ESEP (Windows)' }

if (-not $Kid) { $Kid = $(if ($Test) { 'test-' } else { '' }) + (Get-Date -Format 'yyyy-MM-dd') }
if ($Kid -notmatch '^[A-Za-z0-9-]{4,40}$') { throw 'Kid — только латиница, цифры и дефис' }
if ($Test -and $Kid -notlike 'test-*') { throw 'Тестовый ключ должен начинаться с test-' }
if (-not $Test -and $Kid -like 'test-*') { throw 'Боевой ключ не может начинаться с test-' }
$name = 'ESEP-Inbox-' + $Kid
$C = [System.Security.Cryptography.CngKey]
if ($C::Exists($name)) { throw "Ключ $name уже есть. Для смены ключа укажите другой -Kid (например, с другой датой)" }

$p = [System.Security.Cryptography.CngKeyCreationParameters]::new()
$p.Provider = [System.Security.Cryptography.CngProvider]::MicrosoftSoftwareKeyStorageProvider
$p.ExportPolicy = [System.Security.Cryptography.CngExportPolicies]::None        # закрытый ключ не экспортируется
$p.KeyCreationOptions = [System.Security.Cryptography.CngKeyCreationOptions]::None  # ключ пользователя (не компьютера)
$p.KeyUsage = [System.Security.Cryptography.CngKeyUsages]::Decryption
$p.Parameters.Add([System.Security.Cryptography.CngProperty]::new('Length', [BitConverter]::GetBytes([int]4096), [System.Security.Cryptography.CngPropertyOptions]::None))
$key = $C::Create([System.Security.Cryptography.CngAlgorithm]::Rsa, $name, $p)
try {
  $rsa = [System.Security.Cryptography.RSACng]::new($key)
  $spki = $rsa.ExportSubjectPublicKeyInfo()
  $fp = ([System.Security.Cryptography.SHA256]::HashData($spki) | ForEach-Object { $_.ToString('x2') }) -join ''
  $row = [ordered]@{ kid = $Kid; spki = [Convert]::ToBase64String($spki); fp = $fp; created = (Get-Date -Format 'yyyy-MM-dd') }
  $json = ConvertTo-Json -InputObject $row -Compress
  $out = Join-Path $PSScriptRoot ('inbox-key-' + $Kid + '.json')
  [IO.File]::WriteAllText($out, $json, [Text.UTF8Encoding]::new($false))
  Write-Host ''
  Write-Host "Создан ключ $name (RSA 4096, неэкспортируемый, пользователь $env:USERNAME)."
  Write-Host ('Отпечаток: ' + (($fp -split '(.{4})' | Where-Object { $_ }) -join ' '))
  Write-Host "Открытый ключ (только он!) сохранён в $out — пришлите этот файл Claude, он положит его в cabinet/$(if ($Test) { 'inbox-key-test.json' } else { 'inbox-key.json' })"
  Write-Host "и разрешит kid «$Kid» в базе (private.settings inbox_kids)."
} finally { $key.Dispose() }
