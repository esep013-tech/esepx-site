# Задание «Хранилище: почтовый ящик» (Планировщик Windows на компьютере ESEP, раз в 5 минут; установка — README.md, шаг 7).
# Клиенты загружают в кабинете ключ ЭЦП и пароли порталов; браузер шифрует их открытым ключом этого компьютера
# (inbox-keygen.ps1). Здесь: забрать конверты (robot-api inbox_take) → расшифровать (RSA-OAEP SHA-256 → AES-256-GCM,
# AAD = company_id|kind|kid) → проверить фирму → ключ ЭЦП: открыть паролем, проверить владельца и срок, положить файл в
# C:\ESEP\ЭЦП\<БИН>\ (старый — в архив), записать пароль и «Путь к ЭЦП» в запись фирмы, файл — вложением;
# пароль портала — в поле записи (старое значение — в истории) → подтвердить кабинету (inbox_done / inbox_error).
# Ключ к robot-api — отдельный ключ почтового ящика (Диспетчер учётных данных «ESEP-InboxKey», решение Жанны 08.12.2026);
# ключ робота «ESEP-RobotKey» — только для строки в «Ошибках».
# ГОСТ-ключ, который Windows не открывает: у фирмы уже есть ключ — сохраняется «не проверен», прежний остаётся; ключа не было — сразу
# действующий с need_check. Оба проверяет «Проверка ключа ЭЦП» (vault-gost.ps1, README шаг 8).
# Открытый текст — только в памяти; временных файлов вне папки ключей нет. В журнал — только БИН, вид и код результата.
# Только PowerShell 7.4+ (AesGcm с размером тега; в Windows PowerShell 5.1 AES-GCM нет).
#   -DryRun   забрать и проверить, но в хранилище не писать и кабинету не отвечать (конверты вернутся через 15 минут)
#   -Limit    сколько конвертов за раз (по умолчанию 20)
#   -ErrorRobot  код робота для строки в «Управление» → «Ошибки» (своего «робота» у хранилища нет)
#Requires -Version 7.4
param([switch]$DryRun, [int]$Limit = 20, [string]$ErrorRobot = 'kn_monitoring')
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'vault-common.ps1')

$log = 'vault-inbox'
# вид секрета → поля записи фирмы (названия — как при переносе из Access; решение Жанны 08.12.2026, п. 8)
$Map = @{
  esf      = @{ pass = 'Пароль ЭСФ';        email = 'Логин ЭСФ' }
  enbek    = @{ pass = 'Пароль енбек КЗ';   email = 'Почта енбек КЗ'; phone = 'Телефон енбек КЗ' }
  goszakup = @{ pass = 'Пароль гос закупа'; email = 'Почта гос закупа' }
  egov     = @{ pass = 'Пароль eGov';       login = 'Логин eGov' }
  stat     = @{ pass = 'Пароль Статистика'; login = 'Логин Статистика' }
  ofd      = @{ pass = 'Пароль ОФД';        login = 'Логин ОФД' }
  edo      = @{ pass = 'Пароль ЭДО';        login = 'Логин ЭДО' }
  bank     = @{ pass = 'Пароль банк';       login = 'Логин банк' }
  mail     = @{ pass = 'Пароль почта';      login = 'Логин почта' }
}
$Final = @('bad_password', 'wrong_owner', 'expired', 'bad_file', 'not_found_vault', 'bad_env')
class InboxFail : System.Exception { [string]$Code; InboxFail([string]$c, [string]$m) : base($m) { $this.Code = $c } }
function Fail([string]$Code, [string]$Text) { throw [InboxFail]::new($Code, $Text) }

# конверт → объект с содержимым (только в памяти)
function Open-Envelope($It) {
  $kid = [string]$It.kid
  if ($kid -notmatch '^[A-Za-z0-9-]{4,40}$') { Fail 'bad_env' 'неверный kid' }
  $name = 'ESEP-Inbox-' + $kid
  if (-not [System.Security.Cryptography.CngKey]::Exists($name)) { Fail 'no_key' "на компьютере ESEP нет ключа $name (inbox-keygen.ps1)" }
  $e0 = $It.env
  if ($null -eq $e0 -or [string]$e0.v -ne '1' -or [string]$e0.kid -ne $kid) { Fail 'bad_env' 'конверт неверного вида' }
  $key = [System.Security.Cryptography.CngKey]::Open($name)
  $aes = $null; $pt = $null
  try {
    $rsa = [System.Security.Cryptography.RSACng]::new($key)
    try { $aes = $rsa.Decrypt([Convert]::FromBase64String([string]$e0.ek), [System.Security.Cryptography.RSAEncryptionPadding]::OaepSHA256) }
    catch { Fail 'bad_env' 'ключ конверта не расшифровался' }
    $iv = [Convert]::FromBase64String([string]$e0.iv); $ct = [Convert]::FromBase64String([string]$e0.ct)
    if ($iv.Length -ne 12 -or $ct.Length -lt 17) { Fail 'bad_env' 'конверт повреждён' }
    $n = $ct.Length - 16
    $body = [byte[]]::new($n); $tag = [byte[]]::new(16); $pt = [byte[]]::new($n)
    [Array]::Copy($ct, 0, $body, 0, $n); [Array]::Copy($ct, $n, $tag, 0, 16)
    $aad = [Text.Encoding]::UTF8.GetBytes([string]$It.company_id + '|' + [string]$It.kind + '|' + $kid)
    $g = [System.Security.Cryptography.AesGcm]::new($aes, 16)
    try { $g.Decrypt($iv, $body, $tag, $pt, $aad) } catch { Fail 'bad_env' 'конверт не расшифровался (подменён или не для этой фирмы)' } finally { $g.Dispose() }
    $o = ConvertFrom-Json -InputObject ([Text.Encoding]::UTF8.GetString($pt))
    return $o
  } finally {
    if ($aes) { [Array]::Clear($aes, 0, $aes.Length) }
    if ($pt) { [Array]::Clear($pt, 0, $pt.Length) }
    $key.Dispose()
  }
}

# ключ ГОСТ РК: имя файла GOST…/GOSTKNCA_… или в файле есть номер алгоритма НУЦ РК (OID 1.2.398.3.10… — байты 2A 83 0E 03 0A)
function Test-GostLike([byte[]]$Bytes, [string]$Name) {
  if ([IO.Path]::GetFileName([string]$Name) -match '^GOST') { return $true }
  $pat = [byte[]](0x2A, 0x83, 0x0E, 0x03, 0x0A)
  for ($i = 0; $i -le $Bytes.Length - $pat.Length; $i++) {
    if ($Bytes[$i] -ne 0x2A) { continue }
    $hit = $true
    for ($j = 1; $j -lt $pat.Length; $j++) { if ($Bytes[$i + $j] -ne $pat[$j]) { $hit = $false; break } }
    if ($hit) { return $true }
  }
  return $false
}

# ключ ЭЦП: открыть паролем, владелец и срок → сведения или $null (Windows не читает — проверит «Проверка ключа ЭЦП»)
# «Пароль не подходит» от Windows окончательный только для ключа, который не похож на ГОСТ: на ГОСТ-ключе Windows может ответить
# так же, не зная алгоритма контейнера — такой ключ идёт в проверку роботом (карточка 2026-12-08-gost-avtoproverka)
function Test-EcpKey([byte[]]$Bytes, [string]$Password, [string]$Bin, [string]$Name = '') {
  $flags = [System.Security.Cryptography.X509Certificates.X509KeyStorageFlags]::EphemeralKeySet
  try { $c = [System.Security.Cryptography.X509Certificates.X509Certificate2]::new($Bytes, $Password, $flags) }
  catch {
    # 0x80070056 — «указан неверный сетевой пароль»: пароль не подходит к ключу
    $h = $_.Exception.HResult; $inner = $_.Exception.InnerException
    $badPass = $h -eq -2147024810 -or ($inner -and $inner.HResult -eq -2147024810) -or $_.Exception.Message -match 'password|парол'
    if ($badPass -and -not (Test-GostLike $Bytes $Name)) { Fail 'bad_password' 'пароль не подходит к ключу' }
    return $null   # не читается .NET (ГОСТ, Kalkan) — пароль, владельца и срок проверит «Проверка ключа ЭЦП» (NCALayer)
  }
  try {
    $s = $c.Subject
    $iin = if ($s -match 'SERIALNUMBER=IIN(\d{12})') { $Matches[1] } else { '' }
    $bin = if ($s -match 'OU=BIN(\d{12})') { $Matches[1] } else { '' }
    if ($bin -ne $Bin -and $iin -ne $Bin) {
      $who = if ($bin) { "БИН $bin" } elseif ($iin) { "ИИН $iin (ключ физического лица, без БИН организации)" } else { 'неизвестного владельца' }
      Fail 'wrong_owner' "ключ выписан на $who, а фирма — $Bin"
    }
    if ($c.NotAfter -lt (Get-Date)) { Fail 'expired' ('срок ключа закончился ' + $c.NotAfter.ToString('dd.MM.yyyy')) }
    $cn = $c.GetNameInfo([System.Security.Cryptography.X509Certificates.X509NameType]::SimpleName, $false)
    $gn = if ($s -match '(?:^|,\s*)G=([^,]+)') { $Matches[1].Trim() } else { '' }
    $org = if ($s -match '(?:^|,\s*)O="?([^,"]+)') { $Matches[1].Trim() } else { '' }
    return @{ valid_from = $c.NotBefore.ToString('yyyy-MM-dd'); valid_to = $c.NotAfter.ToString('yyyy-MM-dd'); owner_iin = $iin; owner_bin = $bin
      owner_name = (($cn, $gn) | Where-Object { $_ }) -join ' '; org = $org; alg = 'RSA'; checked = 'true' }
  } finally { $c.Dispose() }
}

function Get-SafeFileName([string]$Name) {
  $n = [IO.Path]::GetFileName([string]$Name)
  foreach ($ch in [IO.Path]::GetInvalidFileNameChars()) { $n = $n.Replace([string]$ch, '_') }
  if ($n -notmatch '\.(p12|pfx)$') { $n = $n + '.p12' }
  if ($n.Length -gt 120) { $n = $n.Substring($n.Length - 120) }
  return $n
}

$lock = $null; $vault = $null; $code = 0; $done = 0; $bad = 0; $later = 0
try {
  $r = Invoke-EsepRobotApi @{ action = 'inbox_take'; limit = $Limit } -Cred $script:EsepVault.CredInboxKey
  $items = @($r.items)
  if (-not $items.Count) { exit 0 }
  $lock = Enter-EsepVaultLock
  $vault = Open-EsepVault
  $byBin = @{}
  foreach ($vi in (Get-EsepVaultItems $vault)) { $b = Get-EsepItemBin $vi; if ($b -and -not $byBin.ContainsKey($b)) { $byBin[$b] = $vi } }
  foreach ($it in $items) {
    $bin = ([string]$it.bin) -replace '\D', ''; $kind = [string]$it.kind; $o = $null; $bytes = $null; $secret = $null; $vals = $null
    try {
      if ($bin.Length -ne 12) { Fail 'bad_env' 'у фирмы в кабинете нет БИН/ИИН' }
      $o = Open-Envelope $it
      if ([string]$o.company_id -ne [string]$it.company_id -or [string]$o.kind -ne $kind -or (([string]$o.bin) -replace '\D', '') -ne $bin) { Fail 'bad_env' 'конверт не для этой фирмы' }
      $secret = [string]$o.password
      if (-not $secret) { Fail 'bad_env' 'в конверте нет пароля' }
      $vi = $byBin[$bin]
      if (-not $vi -and -not $DryRun) { $vi = New-EsepVaultItem $vault $bin ([string]$it.name); $byBin[$bin] = $vi }
      $file = @{}
      if ($kind -eq 'ecp') {
        $bytes = [Convert]::FromBase64String([string]$o.file.b64)
        if ($bytes.Length -lt 100 -or $bytes.Length -gt 32768) { Fail 'bad_file' 'файл ключа неверного размера' }
        $info = Test-EcpKey $bytes $secret $bin ([string]$o.file.name)
        $fname = Get-SafeFileName ([string]$o.file.name)
        # alg «ГОСТ» — только по имени файла или номеру алгоритма НУЦ РК в файле; иначе «не читается»
        $file = if ($info) { $info } else { @{ alg = $(if (Test-GostLike $bytes ([string]$o.file.name)) { 'ГОСТ' } else { 'не читается' }); checked = 'false' } }
        $file.name = $fname
        # ключ, который Windows не проверила (решение Жанны 08.12.2026): у фирмы уже есть ключ — старый НЕ заменяем, новый — «не проверен»
        # (отдельные поля и папка, inbox_done с pending); ключа ещё нет — новый сразу действующий (need_check). Оба проверяет
        # «Проверка ключа ЭЦП» (vault-gost.ps1 + UiPath + NCALayer); задача администратору — только если проверка не удалась
        $pending = (-not $info) -and $vi -and ((Get-EsepItemPassword $vi) -or (Get-EsepItemField $vi 'Путь к ЭЦП'))
        if ($pending) { $file.pending = 'true' } elseif (-not $info) { $file.need_check = 'true' }
        if (-not $DryRun -and $pending) {
          $gdir = Join-Path (Join-Path $script:EsepVault.EcpDir $bin) 'не проверен'
          if (-not (Test-Path -LiteralPath $gdir)) { New-Item -ItemType Directory -Path $gdir -Force | Out-Null }
          $hash = [Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData($bytes))
          $same = @(Get-ChildItem -LiteralPath $gdir -File | Where-Object { (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash -eq $hash }) | Select-Object -First 1
          $gpath = if ($same) { $same.FullName } else { Join-Path $gdir $fname }
          if (-not $same) { [IO.File]::WriteAllBytes($gpath, $bytes) }
          if (Set-EsepVaultSecret $vault $vi @{ 'Пароль ГОСТ-ключа (не проверен)' = $secret; 'Путь к ГОСТ-ключу (не проверен)' = $gpath }) {
            Add-EsepItemNote $vi ('Загружен ГОСТ-ключ ' + (Split-Path $gpath -Leaf) + ' ' + (Get-Date -Format 'dd.MM.yyyy') + ' — не проверен, роботы работают со старым ключом')
            Save-EsepVaultItem $vault $vi
          }
          $att = @(); if ($vi.PSObject.Properties['attachments'] -and $vi.attachments) { $att = @($vi.attachments) }
          if (-not ($att | Where-Object { [string]$_.fileName -eq (Split-Path $gpath -Leaf) -and [string]$_.size -eq [string]$bytes.Length })) { Add-EsepVaultAttachment $vault $vi $gpath }
        } elseif (-not $DryRun) {
          # порядок (замечание контролёра 08.12.2026): файл — во временную папку внутри папки ключей фирмы → запись в хранилище
          # (пароль, путь, вложение) → только потом старый ключ в архив и новый на место. Сбой хранилища — ничего не перенесено,
          # повтор не архивирует новый файл и не пишет ложное «ЭЦП заменена»; тот же файл (по SHA-256) уже на месте — не трогаем.
          $dir = Join-Path $script:EsepVault.EcpDir $bin
          if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
          $hash = [Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData($bytes))
          $same = @(Get-ChildItem -LiteralPath $dir -File | Where-Object { $_.Extension -match '^\.(p12|pfx)$' -and (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash -eq $hash }) | Select-Object -First 1
          $path = if ($same) { $same.FullName } else { Join-Path $dir $fname }
          $stage = Join-Path (Join-Path $dir 'новый') $fname
          if (-not $same) {
            New-Item -ItemType Directory -Path (Split-Path $stage) -Force | Out-Null
            [IO.File]::WriteAllBytes($stage, $bytes)
          }
          Set-EsepVaultSecret $vault $vi @{ 'Пароль ЭЦП' = $secret; 'Путь к ЭЦП' = $path } | Out-Null
          # принят действующий ключ, а в записи ждал проверки ГОСТ-ключ — поля «(не проверен)» очищаем (старое — в истории записи)
          $gc = $false
          foreach ($gn in @('Пароль ГОСТ-ключа (не проверен)', 'Путь к ГОСТ-ключу (не проверен)')) {
            if (Get-EsepItemField $vi $gn) { [void](Set-EsepItemField $vi $gn '' $(if ($gn -like 'Пароль*') { 1 } else { 0 })); $gc = $true }
          }
          if ($gc) { Add-EsepItemNote $vi ('Непроверенный ГОСТ-ключ заменён новым ключом ' + (Get-Date -Format 'dd.MM.yyyy')); Save-EsepVaultItem $vault $vi }
          # вложение: такое же (имя и размер) уже есть — второй раз не добавляем
          $att = @(); if ($vi.PSObject.Properties['attachments'] -and $vi.attachments) { $att = @($vi.attachments) }
          if (-not ($att | Where-Object { [string]$_.fileName -eq (Split-Path $path -Leaf) -and [string]$_.size -eq [string]$bytes.Length })) {
            Add-EsepVaultAttachment $vault $vi $(if ($same) { $path } else { $stage })
          }
          if (-not $same) {
            $moved = @(Move-EsepEcpToArchive $dir)
            Move-Item -LiteralPath $stage -Destination $path -Force
            Remove-Item -LiteralPath (Split-Path $stage) -Force -ErrorAction SilentlyContinue
            if ($moved.Count) {
              Add-EsepItemNote $vi ('ЭЦП заменена ' + (Get-Date -Format 'dd.MM.yyyy') + ': ' + ($moved -join ', ') + ' — в архиве (' + (Join-Path $dir 'архив') + ')')
              Save-EsepVaultItem $vault $vi
            }
          } else {
            # повтор после сбоя: ключ уже на месте и старый сегодня ушёл в архив, а строка «ЭЦП заменена» не записалась — дописываем
            $arc = Join-Path (Join-Path $dir 'архив') (Get-Date -Format 'yyyy-MM-dd')
            $today = 'ЭЦП заменена ' + (Get-Date -Format 'dd.MM.yyyy')
            $note = ''; if ($vi.PSObject.Properties['notes'] -and $vi.notes) { $note = [string]$vi.notes }
            if ((Test-Path -LiteralPath $arc) -and -not $note.Contains($today)) {
              $moved = @(Get-ChildItem -LiteralPath $arc -File | Where-Object { $_.Extension -match '^\.(p12|pfx)$' } | ForEach-Object { $_.Name })
              if ($moved.Count) {
                Add-EsepItemNote $vi ($today + ': ' + ($moved -join ', ') + ' — в архиве (' + (Join-Path $dir 'архив') + ')')
                Save-EsepVaultItem $vault $vi
              }
            }
            if (Test-Path -LiteralPath (Split-Path $stage)) { Remove-Item -LiteralPath (Split-Path $stage) -Recurse -Force -ErrorAction SilentlyContinue }
          }
        }
      } else {
        $m = $Map[$kind]; if (-not $m) { Fail 'bad_env' "неизвестный вид $kind" }
        $vals = @{ ($m.pass) = $secret }
        foreach ($k in @('email', 'phone', 'login')) { if ($m.ContainsKey($k) -and $o.PSObject.Properties[$k] -and [string]$o.$k) { $vals[$m[$k]] = [string]$o.$k } }
        if (-not $DryRun) { Set-EsepVaultSecret $vault $vi $vals | Out-Null }
      }
      if ($DryRun) { Write-EsepVaultLog $log ("проверка: $bin $kind — расшифрован" + $(if ($kind -eq 'ecp') { ', ключ ' + $(if ($file.checked -eq 'true') { 'RSA, до ' + $file.valid_to } else { 'не читается .NET (' + $file.alg + ') — проверит «Проверка ключа ЭЦП»' }) } else { '' })); continue }
      Invoke-EsepRobotApi @{ action = 'inbox_done'; id = [string]$it.id; file = $file } -Cred $script:EsepVault.CredInboxKey | Out-Null
      Write-EsepVaultLog $log ("принято: $bin $kind")
      $done++
    } catch {
      $ex = $_.Exception; $c = if ($ex -is [InboxFail]) { $ex.Code } else { 'vault_down' }
      $t = $ex.Message; if ($t.Length -gt 300) { $t = $t.Substring(0, 300) }
      if ($Final -contains $c) { $bad++ } else { $later++ }
      Write-EsepVaultLog $log ("не принято: $bin $kind — $c" + $(if ($Final -contains $c) { '' } else { ': ' + $t }))
      if (-not $DryRun) {
        try { Invoke-EsepRobotApi @{ action = 'inbox_error'; id = [string]$it.id; code = $c; text = $(if ($c -in @('wrong_owner', 'expired') -or $Final -notcontains $c) { $t } else { '' }) } -Cred $script:EsepVault.CredInboxKey | Out-Null } catch { }
        if ($Final -notcontains $c) { Send-EsepVaultError ('почтовый ящик: ' + $bin + ' ' + $kind + ' — ' + $t) $ErrorRobot }
      }
    } finally {
      if ($bytes) { [Array]::Clear($bytes, 0, $bytes.Length) }
      $o = $null; $secret = $null; $vals = $null
    }
  }
  Write-EsepVaultLog $log ("конвертов {0}: принято {1}, отказ {2}, повтор позже {3}" -f $items.Count, $done, $bad, $later)
} catch {
  $msg = $_.Exception.Message
  Write-EsepVaultLog $log ('ОШИБКА: ' + $msg)
  if (-not $DryRun) { Send-EsepVaultError ('почтовый ящик: ' + $msg) $ErrorRobot }
  $code = 1
} finally {
  if ($vault) { Close-EsepVault $vault }
  Exit-EsepVaultLock $lock
  [GC]::Collect()
}
exit $code
