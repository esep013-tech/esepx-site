# Задание «Хранилище: почтовый ящик» (Планировщик Windows на компьютере ESEP, раз в 5 минут; установка — README.md, шаг 7).
# Клиенты загружают в кабинете ключ ЭЦП и пароли порталов; браузер шифрует их открытым ключом этого компьютера
# (inbox-keygen.ps1). Здесь: забрать конверты (robot-api inbox_take) → расшифровать (RSA-OAEP SHA-256 → AES-256-GCM,
# AAD = company_id|kind|kid) → проверить фирму → ключ ЭЦП: открыть паролем, проверить владельца и срок, положить файл в
# C:\ESEP\ЭЦП\<БИН>\ (старый — в архив), записать пароль и «Путь к ЭЦП» в запись фирмы, файл — вложением;
# пароль портала — в поле записи (старое значение — в истории) → подтвердить кабинету (inbox_done / inbox_error).
# Открытый текст — только в памяти; временных файлов вне папки ключей нет. В журнал — только БИН, вид и код результата.
# Только PowerShell 7 (в Windows PowerShell 5.1 нет AES-GCM).
#   -DryRun   забрать и проверить, но в хранилище не писать и кабинету не отвечать (конверты вернутся через 15 минут)
#   -Limit    сколько конвертов за раз (по умолчанию 20)
#   -ErrorRobot  код робота для строки в «Управление» → «Ошибки» (своего «робота» у хранилища нет)
#Requires -Version 7.2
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

# ключ ЭЦП: открыть паролем, владелец и срок → {Cert, Info}
function Test-EcpKey([byte[]]$Bytes, [string]$Password, [string]$Bin) {
  $flags = [System.Security.Cryptography.X509Certificates.X509KeyStorageFlags]::EphemeralKeySet
  try { $c = [System.Security.Cryptography.X509Certificates.X509Certificate2]::new($Bytes, $Password, $flags) }
  catch {
    # 0x80070056 — «указан неверный сетевой пароль»: пароль не подходит к ключу
    $h = $_.Exception.HResult; $inner = $_.Exception.InnerException
    if ($h -eq -2147024810 -or ($inner -and $inner.HResult -eq -2147024810) -or $_.Exception.Message -match 'password|парол') { Fail 'bad_password' 'пароль не подходит к ключу' }
    return $null   # не читается .NET (ГОСТ, Kalkan) — срок и пароль проверит робот при первом входе (этап 3: KalkanCrypt)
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
  $r = Invoke-EsepRobotApi @{ action = 'inbox_take'; limit = $Limit }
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
        $info = Test-EcpKey $bytes $secret $bin
        $fname = Get-SafeFileName ([string]$o.file.name)
        $file = if ($info) { $info } else { @{ alg = 'ГОСТ'; checked = 'false' } }
        $file.name = $fname
        if (-not $DryRun) {
          $dir = Join-Path $script:EsepVault.EcpDir $bin
          if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
          $moved = @(Move-EsepEcpToArchive $dir)
          $path = Join-Path $dir $fname
          [IO.File]::WriteAllBytes($path, $bytes)
          if ($moved.Count) { Add-EsepItemNote $vi ('ЭЦП заменена ' + (Get-Date -Format 'dd.MM.yyyy') + ': ' + ($moved -join ', ') + ' — в архиве (' + (Join-Path $dir 'архив') + ')') }
          Set-EsepVaultSecret $vault $vi @{ 'Пароль ЭЦП' = $secret; 'Путь к ЭЦП' = $path } | Out-Null
          if ($moved.Count) { Save-EsepVaultItem $vault $vi }
          Add-EsepVaultAttachment $vault ([string]$vi.id) $path
        }
      } else {
        $m = $Map[$kind]; if (-not $m) { Fail 'bad_env' "неизвестный вид $kind" }
        $vals = @{ ($m.pass) = $secret }
        foreach ($k in @('email', 'phone', 'login')) { if ($m.ContainsKey($k) -and $o.PSObject.Properties[$k] -and [string]$o.$k) { $vals[$m[$k]] = [string]$o.$k } }
        if (-not $DryRun) { Set-EsepVaultSecret $vault $vi $vals | Out-Null }
      }
      if ($DryRun) { Write-EsepVaultLog $log ("проверка: $bin $kind — расшифрован" + $(if ($kind -eq 'ecp') { ', ключ ' + $(if ($file.checked -eq 'true') { 'RSA, до ' + $file.valid_to } else { 'не читается .NET (ГОСТ)' }) } else { '' })); continue }
      Invoke-EsepRobotApi @{ action = 'inbox_done'; id = [string]$it.id; file = $file } | Out-Null
      Write-EsepVaultLog $log ("принято: $bin $kind")
      $done++
    } catch {
      $ex = $_.Exception; $c = if ($ex -is [InboxFail]) { $ex.Code } else { 'vault_down' }
      $t = $ex.Message; if ($t.Length -gt 300) { $t = $t.Substring(0, 300) }
      if ($Final -contains $c) { $bad++ } else { $later++ }
      Write-EsepVaultLog $log ("не принято: $bin $kind — $c" + $(if ($Final -contains $c) { '' } else { ': ' + $t }))
      if (-not $DryRun) {
        try { Invoke-EsepRobotApi @{ action = 'inbox_error'; id = [string]$it.id; code = $c; text = $(if ($c -in @('wrong_owner', 'expired') -or $Final -notcontains $c) { $t } else { '' }) } | Out-Null } catch { }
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
