# Задание «Хранилище: почтовый ящик» (Планировщик Windows на компьютере ESEP, раз в 5 минут; установка — README.md, шаг 7).
# Клиенты загружают в кабинете ключ ЭЦП и пароли порталов; браузер шифрует их открытым ключом этого компьютера
# (inbox-keygen.ps1). Здесь: забрать конверты (robot-api inbox_take) → расшифровать (RSA-OAEP SHA-256 → AES-256-GCM,
# AAD = company_id|kind|kid) → проверить фирму → ключ ЭЦП: открыть паролем, проверить владельца и срок, положить файл в
# C:\ESEP\ЭЦП\<БИН>\ (старый — в архив), записать пароль и «Путь к ЭЦП» в запись фирмы, файл — вложением;
# пароль портала — в поле записи (старое значение — в истории) → подтвердить кабинету (inbox_done / inbox_error).
# Ключ к robot-api — отдельный ключ почтового ящика (Диспетчер учётных данных «ESEP-InboxKey», решение Жанны 08.12.2026);
# ключ робота «ESEP-RobotKey» — только для строки в «Ошибках».
# ГОСТ-ключ, который Windows не открывает (решения Жанны 08.12.2026 22:54 и 22:57): принимается, только если браузер прочитал его целиком
# при загрузке (пароль верный, владелец = фирма, срок действует — в конверте verified='browser' и сертификат) — сразу в папку фирмы и в
# «Путь к ЭЦП» / «Пароль ЭЦП», прежний — в архив, как RSA. Браузер не прочитал — отказ «файл не читается». Робот UiPath ключи не проверяет.
# Ключи прежней схемы («не проверен», need_check), у которых браузер уже прочитал сертификат, доводятся здесь же (robot-api inbox_gost_list).
# Прежний ключ ESEP (передан до кабинета, <БИН>\прежний\ — vault-legacy-move.ps1) при приёме ключа из кабинета уходит в <БИН>\архив\<дата>\,
# в заметке записи — «Прежний ключ заменён ключом из кабинета дд.мм.гггг» (09.12.2026).
# Пароль «Робота» 1С (10.12.2026, решение Жанны): сервер кладёт копию рабочего пароля базы тем же конвертом (AAD = onec|<база>|<kid>,
# robot-api onec_vault_take) → запись «1С Робот — <база>» в отдельной коллекции «1С Робот» (ESEP_VAULT_ONEC_COLLECTION), при смене — новый
# пароль в той же записи (прежний — в «Истории пароля») → onec_vault_done / onec_vault_error. Клиентам этот пароль не выдаётся.
# Открытый текст — только в памяти; временных файлов вне папки ключей нет. В журнал — только БИН (или хост базы 1С), вид и код результата.
# Только PowerShell 7.4+ (AesGcm с размером тега; в Windows PowerShell 5.1 AES-GCM нет).
#   -DryRun   забрать и проверить, но в хранилище не писать и кабинету не отвечать (конверты вернутся через 15 минут)
#   -Limit    сколько конвертов за раз (по умолчанию 20)
#   -ErrorRobot  код робота для строки в «Управление» → «Ошибки» (своего «робота» у хранилища нет)
#Requires -Version 7.4
param([switch]$DryRun, [int]$Limit = 20, [string]$ErrorRobot = 'kn_monitoring')
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'vault-common.ps1')

$log = 'vault-inbox'
# вид секрета → поля записи фирмы — одна таблица с выдачей владельцу (vault-common.ps1, $script:EsepPortalFields; решение Жанны 08.12.2026, п. 8)
$Map = $script:EsepPortalFields
$Final = @('bad_password', 'wrong_owner', 'expired', 'bad_file', 'not_found_vault', 'bad_env')
class InboxFail : System.Exception { [string]$Code; InboxFail([string]$c, [string]$m) : base($m) { $this.Code = $c } }
function Fail([string]$Code, [string]$Text) { throw [InboxFail]::new($Code, $Text) }

# конверт → объект с содержимым (только в памяти). AAD = $AadHead|kid: фирма — company_id|kind, пароль «Робота» 1С — onec|<база>
function Open-Envelope($It, [string]$AadHead) {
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
    $aad = [Text.Encoding]::UTF8.GetBytes($AadHead + '|' + $kid)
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

# ключ ЭЦП: открыть паролем, владелец и срок → сведения или $null (Windows не читает — решает проверка браузера, Get-BrowserCert)
# «Пароль не подходит» от Windows окончательный только для ключа, который не похож на ГОСТ: на ГОСТ-ключе Windows может ответить
# так же, не зная алгоритма контейнера
function Test-EcpKey([byte[]]$Bytes, [string]$Password, [string]$Bin, [string]$Name = '') {
  $flags = [System.Security.Cryptography.X509Certificates.X509KeyStorageFlags]::EphemeralKeySet
  try { $c = [System.Security.Cryptography.X509Certificates.X509Certificate2]::new($Bytes, $Password, $flags) }
  catch {
    # 0x80070056 — «указан неверный сетевой пароль»: пароль не подходит к ключу
    $h = $_.Exception.HResult; $inner = $_.Exception.InnerException
    $badPass = $h -eq -2147024810 -or ($inner -and $inner.HResult -eq -2147024810) -or $_.Exception.Message -match 'password|парол'
    if ($badPass -and -not (Test-GostLike $Bytes $Name)) { Fail 'bad_password' 'пароль не подходит к ключу' }
    return $null   # не читается .NET (ГОСТ) — пароль, владельца и срок уже проверил браузер (Get-BrowserCert)
  }
  try {
    $s = $c.Subject
    # имена локальных — не $bin/$iin: PowerShell не различает регистр, $bin затёр бы параметр $Bin (замечание контролёра 08.12.2026)
    $ki = if ($s -match 'SERIALNUMBER=IIN(\d{12})') { $Matches[1] } else { '' }
    $kb = if ($s -match 'OU=BIN(\d{12})') { $Matches[1] } else { '' }
    if ($kb -ne $Bin -and $ki -ne $Bin) {
      $who = if ($kb) { "БИН $kb" } elseif ($ki) { "ИИН $ki (ключ физического лица, без БИН организации)" } else { 'неизвестного владельца' }
      Fail 'wrong_owner' "ключ выписан на $who, а фирма — $Bin"
    }
    if ($c.NotAfter -lt (Get-Date)) { Fail 'expired' ('срок ключа закончился ' + $c.NotAfter.ToString('dd.MM.yyyy')) }
    $cn = $c.GetNameInfo([System.Security.Cryptography.X509Certificates.X509NameType]::SimpleName, $false)
    $gn = if ($s -match '(?:^|,\s*)G=([^,]+)') { $Matches[1].Trim() } else { '' }
    $org = if ($s -match '(?:^|,\s*)O="?([^,"]+)') { $Matches[1].Trim() } else { '' }
    return @{ valid_from = $c.NotBefore.ToString('yyyy-MM-dd'); valid_to = $c.NotAfter.ToString('yyyy-MM-dd'); owner_iin = $ki; owner_bin = $kb
      owner_name = (($cn, $gn) | Where-Object { $_ }) -join ' '; org = $org; alg = 'RSA'; checked = 'true' }
  } finally { $c.Dispose() }
}

# что браузер прочитал из ключа при загрузке (пароль подошёл, владелец и срок сверены в кабинете): из конверта (verified='browser', cert),
# у конвертов кабинета до 08.12.2026 22:57 — из meta загрузки (checked='true'). → hashtable несекретных полей или $null (браузер не прочитал)
function Get-BrowserCert($O, $It) {
  $c = $null
  if ($O.PSObject.Properties['verified'] -and [string]$O.verified -eq 'browser' -and $O.PSObject.Properties['cert'] -and $O.cert) { $c = $O.cert }
  elseif ($It.PSObject.Properties['meta'] -and $It.meta -and $It.meta.PSObject.Properties['checked'] -and [string]$It.meta.checked -eq 'true') { $c = $It.meta }
  if (-not $c) { return $null }
  $h = @{}
  foreach ($k in @('valid_from', 'valid_to', 'owner_iin', 'owner_bin', 'owner_name', 'org', 'alg')) {
    if ($c.PSObject.Properties[$k] -and [string]$c.$k) { $v = ([string]$c.$k).Trim(); if ($v.Length -gt 200) { $v = $v.Substring(0, 200) }; $h[$k] = $v }
  }
  foreach ($k in @('owner_iin', 'owner_bin')) { if ($h.ContainsKey($k) -and $h[$k] -notmatch '^\d{12}$') { $h.Remove($k) } }
  foreach ($k in @('valid_from', 'valid_to')) { if ($h.ContainsKey($k) -and $h[$k] -notmatch '^\d{4}-\d{2}-\d{2}$') { $h.Remove($k) } }
  if (-not $h.ContainsKey('valid_to') -or -not ($h.ContainsKey('owner_iin') -or $h.ContainsKey('owner_bin'))) { return $null }
  if (-not $h.ContainsKey('alg')) { $h['alg'] = 'ГОСТ' }
  $h['checked'] = 'true'
  return $h
}

function Get-SafeFileName([string]$Name) {
  $n = [IO.Path]::GetFileName([string]$Name)
  foreach ($ch in [IO.Path]::GetInvalidFileNameChars()) { $n = $n.Replace([string]$ch, '_') }
  if ($n -notmatch '\.(p12|pfx)$') { $n = $n + '.p12' }
  if ($n.Length -gt 120) { $n = $n.Substring($n.Length - 120) }
  return $n
}

$lock = $null; $vault = $null; $code = 0; $done = 0; $bad = 0; $later = 0; $switched = 0; $onecDone = 0; $onecBad = 0; $onecLater = 0
$esfBins = @()   # принят пароль «ИС ЭСФ» — после приёма сразу записать его в 1С (esf-pass-sync.ps1, 11.12.2026)
try {
  $r = Invoke-EsepRobotApi @{ action = 'inbox_take'; limit = $Limit } -Cred $script:EsepVault.CredInboxKey
  $items = @($r.items)
  # ключи прежней схемы (до 08.12.2026 22:57), прочитанные браузером, — переключить; список не получен — не мешает приёму конвертов
  $legacy = @()
  try { $lr = Invoke-EsepRobotApi @{ action = 'inbox_gost_list' } -Cred $script:EsepVault.CredInboxKey; if ($lr.PSObject.Properties['items'] -and $lr.items) { $legacy = @($lr.items) } }
  catch { Write-EsepVaultLog $log ('ключи прежней схемы: список не получен — ' + $_.Exception.Message) }
  # строгая сверка (владелец, срок) — до хранилища: не прошёл — причина один раз в кабинет (inbox_gost_skip: строка в «Ошибках» и задача
  # администратору), ключ из списка уходит до новой загрузки; хранилище ради него не открываем (замечание контролёра 08.12.2026)
  $legacy = @(foreach ($g in $legacy) {
    $gb = ([string]$g.bin) -replace '\D', ''
    if ($gb.Length -ne 12) { continue }
    $cert = @{}
    if ($g.PSObject.Properties['cert'] -and $g.cert) { foreach ($p in $g.cert.PSObject.Properties) { $cert[$p.Name] = [string]$p.Value } }
    $v = Test-EsepGostCert $gb $cert
    if ($v.Code -eq 'ok') { $g; continue }
    Write-EsepVaultLog $log ("прежняя схема: $gb — не переключён (" + $v.Code + '), ручная проверка')
    if (-not $DryRun) {
      try { Invoke-EsepRobotApi @{ action = 'inbox_gost_skip'; bin = $gb; code = $v.Code; text = [string]$v.Text } -Cred $script:EsepVault.CredInboxKey | Out-Null }
      catch { Write-EsepVaultLog $log ("прежняя схема: $gb — отметка в кабинете не записана: " + $_.Exception.Message) }
    }
  })
  # копии паролей «Робота» 1С; список не получен (сервер без onec_vault_*) — не мешает остальному
  $onec = @()
  try { $or = Invoke-EsepRobotApi @{ action = 'onec_vault_take'; limit = $Limit } -Cred $script:EsepVault.CredInboxKey; if ($or.PSObject.Properties['items'] -and $or.items) { $onec = @($or.items) } }
  catch { Write-EsepVaultLog $log ('пароли «Робота» 1С: список не получен — ' + $_.Exception.Message) }
  if (-not $items.Count -and -not $legacy.Count -and -not $onec.Count) { exit 0 }
  $lock = Enter-EsepVaultLock
  $vault = Open-EsepVault
  $byBin = @{}
  foreach ($vi in (Get-EsepVaultItems $vault)) { $b = Get-EsepItemBin $vi; if ($b -and -not $byBin.ContainsKey($b)) { $byBin[$b] = $vi } }
  foreach ($it in $items) {
    $bin = ([string]$it.bin) -replace '\D', ''; $kind = [string]$it.kind; $o = $null; $bytes = $null; $secret = $null; $vals = $null
    try {
      if ($bin.Length -ne 12) { Fail 'bad_env' 'у фирмы в кабинете нет БИН/ИИН' }
      $o = Open-Envelope $it ([string]$it.company_id + '|' + $kind)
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
        if (-not $info) {
          # Windows не открыла ключ (ГОСТ): принимаем, только если браузер прочитал его целиком (решение Жанны 08.12.2026 22:57);
          # владелец и срок — ещё раз здесь, по тем же правилам, что у RSA (Test-EcpKey)
          $info = Get-BrowserCert $o $it
          if (-not $info) { Fail 'bad_file' 'файл ключа не читается — загрузите ключ НУЦ РК (.p12) или напишите в ESEP' }
          $ob = if ($info.ContainsKey('owner_bin')) { [string]$info['owner_bin'] } else { '' }
          $oi = if ($info.ContainsKey('owner_iin')) { [string]$info['owner_iin'] } else { '' }
          if ($ob -ne $bin -and $oi -ne $bin) {
            $who = if ($ob) { "БИН $ob" } elseif ($oi) { "ИИН $oi (ключ физического лица, без БИН организации)" } else { 'неизвестного владельца' }
            Fail 'wrong_owner' "ключ выписан на $who, а фирма — $bin"
          }
          $today = [DateTime]::UtcNow.AddHours(5).ToString('yyyy-MM-dd')
          if ([string]::CompareOrdinal([string]$info['valid_to'], $today) -lt 0) { Fail 'expired' ('срок ключа закончился ' + (([string]$info['valid_to']) -replace '^(\d{4})-(\d{2})-(\d{2})$', '$3.$2.$1')) }
        }
        $fname = Get-SafeFileName ([string]$o.file.name)
        $file = $info
        $file.name = $fname
        if (-not $DryRun) {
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
          # непроверенный файл прежней схемы — в архив, пустая папка «не проверен» — удалить (решение Жанны 08.12.2026 22:55)
          $gdir = Join-Path $dir 'не проверен'
          if ($gc) { [void](Move-EsepEcpFiles $gdir (Join-Path (Join-Path $dir 'архив') (Get-Date -Format 'yyyy-MM-dd'))) }
          Remove-EsepEmptyDir $gdir
          # вложение: такое же (имя и размер) уже есть — второй раз не добавляем
          $att = @(); if ($vi.PSObject.Properties['attachments'] -and $vi.attachments) { $att = @($vi.attachments) }
          if (-not ($att | Where-Object { [string]$_.fileName -eq (Split-Path $path -Leaf) -and [string]$_.size -eq [string]$bytes.Length })) {
            Add-EsepVaultAttachment $vault $vi $(if ($same) { $path } else { $stage })
          }
          $hadOld = Test-EsepLegacyEcp $dir   # прежний ключ ESEP (до кабинета) — уходит в архив вместе со старыми
          if (-not $same) {
            $moved = @(Move-EsepEcpToArchive $dir)
            Move-Item -LiteralPath $stage -Destination $path -Force
            Remove-Item -LiteralPath (Split-Path $stage) -Force -ErrorAction SilentlyContinue
            if ($moved.Count) {
              Add-EsepItemNote $vi ('ЭЦП заменена ' + (Get-Date -Format 'dd.MM.yyyy') + ': ' + ($moved -join ', ') + ' — в архиве (' + (Join-Path $dir 'архив') + ')')
              if ($hadOld) { Add-EsepItemNote $vi ('Прежний ключ заменён ключом из кабинета ' + (Get-Date -Format 'dd.MM.yyyy')) }
              Save-EsepVaultItem $vault $vi
            }
          } else {
            # ключ из кабинета уже на месте (тот же файл или повтор после сбоя), а прежний ещё лежит в «прежний» — в архив
            if ($hadOld) {
              $lm = @(Move-EsepEcpToArchive $dir -LegacyOnly)
              if ($lm.Count) {
                # та же строка «ЭЦП заменена <дата>», что и при обычной замене, — ниже она второй раз не допишется
                Add-EsepItemNote $vi ('ЭЦП заменена ' + (Get-Date -Format 'dd.MM.yyyy') + ': ' + ($lm -join ', ') + ' — в архиве (' + (Join-Path $dir 'архив') + ')')
                Add-EsepItemNote $vi ('Прежний ключ заменён ключом из кабинета ' + (Get-Date -Format 'dd.MM.yyyy'))
                Save-EsepVaultItem $vault $vi
              }
            }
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
      if ($DryRun) { Write-EsepVaultLog $log ("проверка: $bin $kind — расшифрован" + $(if ($kind -eq 'ecp') { ', ключ ' + [string]$file['alg'] + ', до ' + [string]$file['valid_to'] } else { '' })); continue }
      Invoke-EsepRobotApi @{ action = 'inbox_done'; id = [string]$it.id; file = $file } -Cred $script:EsepVault.CredInboxKey | Out-Null
      Write-EsepVaultLog $log ("принято: $bin $kind")
      $done++
      if ($kind -eq 'esf') { $esfBins += $bin }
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
  # ключи прежней схемы, прочитанные браузером: pending — из «не проверен» в папку фирмы (прежний — в архив), active — заметка; потом кабинет
  foreach ($g in $legacy) {
    $gb = ([string]$g.bin) -replace '\D', ''
    if ($gb.Length -ne 12) { continue }
    try {
      $cert = @{}
      if ($g.PSObject.Properties['cert'] -and $g.cert) { foreach ($p in $g.cert.PSObject.Properties) { $cert[$p.Name] = [string]$p.Value } }
      $mode = [string]$g.mode; $fn = [string]$g.file_name
      if ($DryRun) { Write-EsepVaultLog $log ("проверка: прежняя схема $gb $mode — переключил бы"); continue }
      $vi = $byBin[$gb]
      if (-not $vi) { throw 'в хранилище нет записи фирмы' }
      $out = if ($mode -eq 'pending') { Switch-EsepEcpPending $vault $vi $gb $fn 'браузером' } else { Confirm-EsepEcpActive $vault $vi ([string]$cert['valid_to']) $fn 'браузером' }
      Write-EsepVaultLog $log ("прежняя схема: $gb $mode — хранилище: $out")
      if ($out -eq 'nothing') {
        # в записи нет этого ключа — ручная проверка администратором; причина один раз в кабинет, больше не берём
        Invoke-EsepRobotApi @{ action = 'inbox_gost_skip'; bin = $gb; code = 'vault_nothing'; text = 'в хранилище нет непроверенного ключа этой фирмы' } -Cred $script:EsepVault.CredInboxKey | Out-Null
        continue
      }
      Invoke-EsepRobotApi @{ action = 'inbox_gost_done'; bin = $gb } -Cred $script:EsepVault.CredInboxKey | Out-Null
      $switched++
    } catch {
      $t = $_.Exception.Message; if ($t.Length -gt 300) { $t = $t.Substring(0, 300) }
      Write-EsepVaultLog $log ("прежняя схема: $gb — ОШИБКА $t")
      if (-not $DryRun) { Send-EsepVaultError ('почтовый ящик: ключ прежней схемы ' + $gb + ' — ' + $t) $ErrorRobot }
    }
  }
  # пароли «Робота» 1С — копия в хранилище ESEP (решение Жанны 10.12.2026): запись «1С Робот — <база>» в коллекции «1С Робот»,
  # ищем по скрытому полю «База»; есть — новый пароль (прежний — в «Историю пароля»), нет — создаём. В журнал — только хост базы и итог.
  # нет коллекции «1С Робот» / нет ключа компьютера ESEP — беда общая для всех баз: проверяем коллекцию один раз за запуск, в «Ошибки» —
  # одна строка на код без хоста; остальные конверты этого запуска сразу возвращаются в очередь (onec_vault_error), без новых строк
  $onecCol = $null; $onecColErr = $null; $onecSent = @{}
  foreach ($it in $onec) {
    $o = $null; $pass = $null; $base = [string]$it.base; $h = '?'
    try { $h = ([Uri]$base).Authority } catch { }
    try {
      if ($base -notmatch '^https://[^/\s]+') { Fail 'bad_env' 'адрес базы не https' }
      $o = Open-Envelope $it ('onec|' + $base)
      if ([string]$o.base -ne $base) { Fail 'bad_env' 'конверт не для этой базы' }
      $login = [string]$o.login; $pass = [string]$o.password
      if (-not $login -or $login -match '[:\r\n]' -or -not $pass) { Fail 'bad_env' 'в конверте нет логина или пароля' }
      if ($DryRun) { Write-EsepVaultLog $log ("проверка: 1С $h — расшифрован"); continue }
      if ($onecColErr) { Fail $onecColErr.Code $onecColErr.Text }
      if (-not $onecCol) {
        # нет коллекции — no_collection (README); сбой bw / сети — vault_down с текстом сбоя. И то и другое — до конца запуска
        try { $onecCol = Get-EsepVaultCollectionId $vault $script:EsepVault.OnecCollection }
        catch { $onecColErr = @{ Code = 'vault_down'; Text = 'хранилище: список коллекций не получен — ' + $_.Exception.Message }; Fail $onecColErr.Code $onecColErr.Text }
        if (-not $onecCol) { $onecColErr = @{ Code = 'no_collection'; Text = 'нет коллекции «' + $script:EsepVault.OnecCollection + '» или она не видна служебной учётке — README, шаг 7, п. 6' }; Fail $onecColErr.Code $onecColErr.Text }
      }
      $firms = [string]$o.firms; $day = Get-Date -Format 'dd.MM.yyyy'
      $vi = Find-EsepVaultLogin $vault $onecCol $script:EsepOnecBaseField $base
      if ($vi) {
        $res = if (Set-EsepVaultLogin $vault $vi $login $pass ('Пароль сменён ' + $day + $(if ($firms) { '; фирмы: ' + $firms } else { '' }))) { 'обновлён' } else { 'без изменений' }
      } else {
        New-EsepVaultLogin $vault $onecCol ('1С Робот — ' + $base.Substring(8)) $login $pass $base @{ $script:EsepOnecBaseField = @{ value = $base; type = 1 } } ('Фирмы: ' + $firms + '; задан ' + $day) | Out-Null
        $res = 'создан'
      }
      Invoke-EsepRobotApi @{ action = 'onec_vault_done'; id = [string]$it.id } -Cred $script:EsepVault.CredInboxKey | Out-Null
      Write-EsepVaultLog $log ("1С $h — пароль «Робота» в хранилище: $res")
      $onecDone++
    } catch {
      $ex = $_.Exception; $c = if ($ex -is [InboxFail]) { $ex.Code } else { 'vault_down' }
      $t = $ex.Message; if ($t.Length -gt 300) { $t = $t.Substring(0, 300) }
      $fin = $c -eq 'bad_env'
      if ($fin) { $onecBad++ } else { $onecLater++ }
      Write-EsepVaultLog $log ("1С $h — не принято: $c" + $(if ($fin) { '' } else { ': ' + $t }))
      if (-not $DryRun) {
        try { Invoke-EsepRobotApi @{ action = 'onec_vault_error'; id = [string]$it.id; code = $c; text = $(if ($fin) { '' } else { $t }) } -Cred $script:EsepVault.CredInboxKey | Out-Null } catch { }
        # временная беда — одна строка в «Ошибки» на код за запуск; общие (коллекция, ключ) — без хоста базы
        if (-not $fin -and -not $onecSent.ContainsKey($c)) {
          $onecSent[$c] = $true
          Send-EsepVaultError ('пароль «Робота» 1С: ' + $(if ($c -in @('no_collection', 'no_key') -or $onecColErr) { '' } else { $h + ' — ' }) + $t) $ErrorRobot
        }
      }
    } finally {
      $o = $null; $pass = $null; $login = $null
    }
  }
  Write-EsepVaultLog $log ("конвертов {0}: принято {1}, отказ {2}, повтор позже {3}; прежняя схема — переключено {4} из {5}; пароли «Робота» 1С — {6}: принято {7}, отказ {8}, повтор позже {9}" -f $items.Count, $done, $bad, $later, $switched, $legacy.Count, $onec.Count, $onecDone, $onecBad, $onecLater)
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
# пароль ИС ЭСФ принят — сразу в 1С этих фирм (после снятия блокировки хранилища; сбой не влияет на итог почтового ящика)
if ($esfBins.Count -and -not $DryRun) {
  try { & (Join-Path $PSScriptRoot 'esf-pass-sync.ps1') -Bins $esfBins -ErrorRobot $ErrorRobot | Out-Null }
  catch { Write-EsepVaultLog $log ('пароль ИС ЭСФ в 1С: ' + $_.Exception.Message) }
}
exit $code
