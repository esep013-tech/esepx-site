# Общие функции хранилища паролей ЭЦП (https://vault.esepx.kz, Vaultwarden) на компьютере ESEP.
# Подключают: vault-sync.ps1 (задание «Хранилище: новые фирмы»), vault-import.ps1 (перенос из Access), vault-read.ps1 (роботы UiPath),
# vault-inbox.ps1 (почтовый ящик: ключи ЭЦП и пароли порталов, загруженные в кабинете; только PowerShell 7),
# vault-outbox.ps1 (выдача утерянных ключей и паролей владельцу фирмы; только PowerShell 7).
# Одно действие — одна функция: вход в хранилище, список записей, создание записи живут только здесь.
# Секретов в файле нет: пароль и API-ключ служебной учётки, ключ робота — в Диспетчере учётных данных Windows
# (решение Жанны 06.12.2026, вопрос 3а). В журнал пишутся только счёт записей, БИН и тексты ошибок — без паролей и путей к ключам.
# Совместим с Windows PowerShell 5.1 и PowerShell 7 (UiPath «Invoke Power Shell»). Файл в UTF-8 с BOM — иначе 5.1 портит кириллицу.

Set-StrictMode -Version 2

# Настройки по умолчанию — боевые. Для проверки на тесте их меняют переменные окружения (README.md, «Проверка на тесте»):
# ESEP_VAULT_API, ESEP_VAULT_SERVER, ESEP_VAULT_ORG, ESEP_VAULT_COLLECTION, ESEP_VAULT_BWDATA, ESEP_VAULT_LOGS, ESEP_VAULT_ROBOTKEY,
# ESEP_VAULT_ECPDIR (папка ключей ЭЦП: бой — C:\ESEP\ЭЦП, тест — C:\ESEP\ЭЦП-тест), ESEP_VAULT_BACKUPKEY, ESEP_VAULT_BACKUPPASS, ESEP_VAULT_BACKUPDIR (копии хранилища),
# ESEP_VAULT_ONEC_COLLECTION (пароли «Робота» 1С: бой — «1С Робот», тест — «1С Робот (тест)»).
function Get-EsepVaultSetting([string]$Name, [string]$Default) {
  $v = [Environment]::GetEnvironmentVariable($Name)
  if ($v) { return $v } else { return $Default }
}
$script:EsepVault = [ordered]@{
  Server       = (Get-EsepVaultSetting 'ESEP_VAULT_SERVER' 'https://vault.esepx.kz').TrimEnd('/')
  Org          = Get-EsepVaultSetting 'ESEP_VAULT_ORG' 'ESEP'
  Collection   = Get-EsepVaultSetting 'ESEP_VAULT_COLLECTION' 'ЭЦП фирм'
  Bw           = 'C:\ESEP\bw\bw.exe'                          # bw CLI, версия — в README.md
  BwData       = Get-EsepVaultSetting 'ESEP_VAULT_BWDATA' 'C:\ESEP\vault\bw-data'   # папка bw (данные в ней зашифрованы)
  Logs         = Get-EsepVaultSetting 'ESEP_VAULT_LOGS' 'C:\ESEP\vault\logs'
  CredApi      = 'ESEP-Vault-API'      # Диспетчер учётных данных: пользователь = client_id, пароль = client_secret служебной учётки
  CredMaster   = 'ESEP-Vault-Master'   # пользователь = почта служебной учётки, пароль = её мастер-пароль
  CredRobotKey = Get-EsepVaultSetting 'ESEP_VAULT_ROBOTKEY' 'ESEP-RobotKey'   # пользователь = robot, пароль = ключ robot-api (esep_…)
  CredInboxKey = Get-EsepVaultSetting 'ESEP_VAULT_INBOXKEY' 'ESEP-InboxKey'   # ключ почтового ящика ЭЦП (отдельный, только inbox_*)
  Api          = Get-EsepVaultSetting 'ESEP_VAULT_API' 'https://db.esepx.kz/functions/v1/robot-api'
  Mutex        = 'Global\ESEP-Vault-bw' # bw не любит, когда его запускают двое сразу (задание и робот)
  EcpDir       = Get-EsepVaultSetting 'ESEP_VAULT_ECPDIR' 'C:\ESEP\ЭЦП'   # файлы ключей: <папка>\<БИН>\, старые — <БИН>\архив\<дата>\
  CredBackupKey  = Get-EsepVaultSetting 'ESEP_VAULT_BACKUPKEY' 'ESEP-BackupKey'    # ключ robot-api вида backup (только backup_latest / backup_report)
  CredBackupPass = Get-EsepVaultSetting 'ESEP_VAULT_BACKUPPASS' 'ESEP-Backup'      # пароль копий хранилища (на бумаге в сейфе рядом с мастер-паролем)
  BackupDir      = Get-EsepVaultSetting 'ESEP_VAULT_BACKUPDIR' 'C:\ESEP\backup'    # копии хранилища .esepbak (тест — C:\ESEP\backup-тест)
  OnecCollection = Get-EsepVaultSetting 'ESEP_VAULT_ONEC_COLLECTION' '1С Робот'   # пароли «Робота» 1С (vault-inbox.ps1); тест — «1С Робот (тест)»
}

# Поля записи «фирма» (кроме пароля ЭЦП — это поле «Пароль» самой записи). Тип: 0 — текст, 1 — скрытое.
$script:EsepVaultFields = @(
  @{ name = 'БИН';          type = 0 },
  @{ name = 'Наименование'; type = 0 },
  @{ name = 'Путь к ЭЦП';   type = 0 },
  @{ name = 'URL 1С';       type = 0 },
  @{ name = 'Логин 1С';     type = 0 },
  @{ name = 'Пароль 1С';    type = 1 },
  @{ name = 'Логин ЭСФ';    type = 0 },
  @{ name = 'Пароль ЭСФ';   type = 1 },
  @{ name = 'Пароль енбек КЗ';   type = 1 },
  @{ name = 'Пароль гос закупа'; type = 1 }
)

if (-not ('EsepCred' -as [type])) {
  Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class EsepCred {
  [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
  private struct CREDENTIAL {
    public int Flags; public int Type; public string TargetName; public string Comment;
    public System.Runtime.InteropServices.ComTypes.FILETIME LastWritten;
    public int CredentialBlobSize; public IntPtr CredentialBlob; public int Persist;
    public int AttributeCount; public IntPtr Attributes; public string TargetAlias; public string UserName;
  }
  [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
  private static extern bool CredRead(string target, int type, int flags, out IntPtr cred);
  [DllImport("advapi32.dll")]
  private static extern void CredFree(IntPtr cred);
  // Обычная (generic) запись Диспетчера учётных данных: {пользователь, пароль} или null
  public static string[] Read(string target) {
    IntPtr p;
    if (!CredRead(target, 1, 0, out p)) return null;
    try {
      CREDENTIAL c = (CREDENTIAL)Marshal.PtrToStructure(p, typeof(CREDENTIAL));
      string pass = c.CredentialBlobSize > 0 ? Marshal.PtrToStringUni(c.CredentialBlob, c.CredentialBlobSize / 2) : "";
      return new string[] { c.UserName ?? "", pass };
    } finally { CredFree(p); }
  }
}
'@
}

function Get-EsepCred([string]$Target) {
  $c = [EsepCred]::Read($Target)
  if ($null -eq $c -or -not $c[1]) {
    throw "В Диспетчере учётных данных Windows нет записи «$Target» (или пустой пароль) — см. ops/esep-pc/README.md, шаг 3"
  }
  return [pscustomobject]@{ User = $c[0]; Secret = $c[1] }
}

function Write-EsepVaultLog([string]$Name, [string]$Text) {
  $line = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss') + ' ' + $Text
  try {
    if (-not (Test-Path $script:EsepVault.Logs)) { New-Item -ItemType Directory -Path $script:EsepVault.Logs -Force | Out-Null }
    $f = Join-Path $script:EsepVault.Logs ($Name + '-' + (Get-Date -Format 'yyyy-MM') + '.log')
    [IO.File]::AppendAllText($f, $line + "`r`n", [Text.Encoding]::UTF8)
  } catch { }
  Write-Host $line
}

# Запуск bw.exe. Секреты передаются только через переменные окружения дочернего процесса (не в командной строке).
# -StdIn: данные записи (base64) идут через стандартный ввод, а не в командной строке — их не видно в списке процессов.
function Invoke-EsepBw([string[]]$BwArgs, [hashtable]$BwEnv = @{}, [string]$Session = '', [string]$StdIn = '', [int]$TimeoutSec = 180) {
  if (-not (Test-Path $script:EsepVault.Bw)) { throw "Нет $($script:EsepVault.Bw) — установите bw CLI (README.md, шаг 2)" }
  if (-not (Test-Path $script:EsepVault.BwData)) { New-Item -ItemType Directory -Path $script:EsepVault.BwData -Force | Out-Null }
  $psi = New-Object System.Diagnostics.ProcessStartInfo
  $psi.FileName = $script:EsepVault.Bw
  $psi.Arguments = (($BwArgs | ForEach-Object { if ($_ -match '[\s"]') { '"' + ($_ -replace '"', '\"') + '"' } else { $_ } }) -join ' ')
  $psi.UseShellExecute = $false
  $psi.CreateNoWindow = $true
  $psi.RedirectStandardOutput = $true
  $psi.RedirectStandardError = $true
  $psi.RedirectStandardInput = $true
  $psi.StandardOutputEncoding = [Text.Encoding]::UTF8
  $psi.StandardErrorEncoding = [Text.Encoding]::UTF8
  $psi.EnvironmentVariables['BITWARDENCLI_APPDATA_DIR'] = $script:EsepVault.BwData
  $psi.EnvironmentVariables['BW_NOINTERACTION'] = 'true'
  if ($Session) { $psi.EnvironmentVariables['BW_SESSION'] = $Session }
  foreach ($k in $BwEnv.Keys) { $psi.EnvironmentVariables[$k] = [string]$BwEnv[$k] }
  $p = [System.Diagnostics.Process]::Start($psi)
  if ($StdIn) { $p.StandardInput.Write($StdIn) }
  $p.StandardInput.Close()
  $out = $p.StandardOutput.ReadToEndAsync()
  $err = $p.StandardError.ReadToEndAsync()
  if (-not $p.WaitForExit($TimeoutSec * 1000)) { try { $p.Kill() } catch { }; throw "bw $($BwArgs[0]): нет ответа за $TimeoutSec с" }
  $p.WaitForExit()
  $o = $out.Result; $e = $err.Result
  if ($p.ExitCode -ne 0) {
    $msg = (($e + ' ' + $o) -replace '\s+', ' ').Trim()
    if ($msg.Length -gt 300) { $msg = $msg.Substring(0, 300) }
    $what = $BwArgs[0]
    if ($BwArgs.Count -gt 1 -and $BwArgs[0] -in @('list', 'config', 'create', 'edit')) { $what += ' ' + $BwArgs[1] }
    throw "bw ${what}: $msg"
  }
  return $o
}

# JSON-массив из bw → элементы (одинаково в 5.1 и 7)
function ConvertFrom-EsepJson([string]$Text) {
  if (-not $Text -or -not $Text.Trim()) { return }
  $x = ConvertFrom-Json -InputObject $Text
  return $x
}

function ConvertTo-EsepBwArg($Object) {
  $j = ConvertTo-Json -InputObject $Object -Depth 10 -Compress
  return [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($j))
}

# Не даём заданию и роботу запускать bw одновременно. Возвращает мьютекс — отпустить через Exit-EsepVaultLock.
function Enter-EsepVaultLock([int]$WaitSec = 300) {
  $m = New-Object System.Threading.Mutex($false, $script:EsepVault.Mutex)
  try { $ok = $m.WaitOne($WaitSec * 1000) } catch [System.Threading.AbandonedMutexException] { $ok = $true }
  if (-not $ok) { $m.Dispose(); throw "Хранилище занято другим процессом больше $WaitSec с" }
  return $m
}
function Exit-EsepVaultLock($Mutex) {
  if ($Mutex) { try { $Mutex.ReleaseMutex() } catch { }; $Mutex.Dispose() }
}

# Вход и разблокировка служебной учёткой → {Session, OrgId, CollectionId}. Закрыть — Close-EsepVault.
function Open-EsepVault {
  $api = Get-EsepCred $script:EsepVault.CredApi
  $master = Get-EsepCred $script:EsepVault.CredMaster
  $st = ConvertFrom-Json -InputObject (Invoke-EsepBw @('status'))
  $server = [string]$st.serverUrl
  if ($server.TrimEnd('/') -ne $script:EsepVault.Server) {
    if ($st.status -ne 'unauthenticated') { Invoke-EsepBw @('logout') | Out-Null }
    Invoke-EsepBw @('config', 'server', $script:EsepVault.Server) | Out-Null
    $st = ConvertFrom-Json -InputObject (Invoke-EsepBw @('status'))
  }
  if ($st.status -eq 'unauthenticated') {
    Invoke-EsepBw @('login', '--apikey') -BwEnv @{ BW_CLIENTID = $api.User; BW_CLIENTSECRET = $api.Secret } | Out-Null
  }
  $session = (Invoke-EsepBw @('unlock', '--passwordenv', 'BW_PASSWORD', '--raw') -BwEnv @{ BW_PASSWORD = $master.Secret }).Trim()
  if (-not $session) { throw 'bw unlock не выдал ключ сессии' }
  $v = [pscustomobject]@{ Session = $session; OrgId = ''; CollectionId = '' }
  try {
    Invoke-EsepBw @('sync') -Session $session | Out-Null
    $org = @(ConvertFrom-EsepJson (Invoke-EsepBw @('list', 'organizations') -Session $session)) | Where-Object { $_.name -eq $script:EsepVault.Org } | Select-Object -First 1
    if (-not $org) { throw "Служебная учётка не состоит в организации «$($script:EsepVault.Org)»" }
    $col = @(ConvertFrom-EsepJson (Invoke-EsepBw @('list', 'collections', '--organizationid', $org.id) -Session $session)) |
      Where-Object { $_.name -eq $script:EsepVault.Collection } | Select-Object -First 1
    if (-not $col) { throw "Служебной учётке не видна коллекция «$($script:EsepVault.Collection)»" }
    $v.OrgId = $org.id; $v.CollectionId = $col.id
  } catch { Close-EsepVault $v; throw }
  return $v
}

function Close-EsepVault($Vault) {
  try { Invoke-EsepBw @('lock') -Session $Vault.Session | Out-Null } catch { }
  $Vault.Session = ''
}

# Записи коллекции «ЭЦП фирм»; -WithTrash — вместе с корзиной (чтобы удалённое вручную не создавалось заново)
function Get-EsepVaultItems($Vault, [switch]$WithTrash) {
  $a = @(ConvertFrom-EsepJson (Invoke-EsepBw @('list', 'items', '--collectionid', $Vault.CollectionId) -Session $Vault.Session))
  if ($WithTrash) {
    $a += @(ConvertFrom-EsepJson (Invoke-EsepBw @('list', 'items', '--collectionid', $Vault.CollectionId, '--trash') -Session $Vault.Session))
  }
  return $a
}

function Get-EsepItemField($Item, [string]$Name) {
  if (-not $Item.PSObject.Properties['fields'] -or -not $Item.fields) { return '' }
  foreach ($f in $Item.fields) { if ([string]$f.name -eq $Name) { return [string]$f.value } }
  return ''
}

# БИН записи: поле «БИН», иначе имя пользователя (12 цифр) → строка или ''
function Get-EsepItemBin($Item) {
  $b = (Get-EsepItemField $Item 'БИН') -replace '\D', ''
  if ($b.Length -ne 12 -and $Item.PSObject.Properties['login'] -and $Item.login -and $Item.login.PSObject.Properties['username']) { $b = ([string]$Item.login.username) -replace '\D', '' }
  if ($b.Length -eq 12) { return $b } else { return '' }
}

function Get-EsepItemPassword($Item) {
  if ($Item.PSObject.Properties['login'] -and $Item.login -and $Item.login.PSObject.Properties['password'] -and $Item.login.password) { return [string]$Item.login.password }
  return ''
}

# ТООИП по названию, если в записи не заполнено
function Get-EsepTooIp([string]$Name) {
  $n = $Name.Trim().ToUpper()
  if ($n -match '^(ИП|ЖК)\b') { return 'ИП' }
  if ($n -match '^(ТОО|ЖШС|LLP)\b') { return 'ТОО' }
  return ''
}

# Новая запись фирмы; $Values — поля по именам ('Пароль ЭЦП' → пароль записи), пустые — пустые
function New-EsepVaultItem($Vault, [string]$Bin, [string]$Name, [hashtable]$Values = @{}, [hashtable]$Extra = @{}) {
  if (-not $Name) { $Name = $Bin }
  $fields = @()
  foreach ($f in $script:EsepVaultFields) {
    $val = ''
    if ($f.name -eq 'БИН') { $val = $Bin } elseif ($f.name -eq 'Наименование') { $val = $Name }
    elseif ($Values.ContainsKey($f.name)) { $val = [string]$Values[$f.name] }
    elseif ($Extra.ContainsKey($f.name)) { $val = [string]$Extra[$f.name].value }
    $fields += @{ name = $f.name; value = $val; type = $f.type; linkedId = $null }
  }
  $std = @($script:EsepVaultFields | ForEach-Object { $_.name })
  foreach ($k in $Extra.Keys) {
    if ($std -contains $k) { continue }
    $fields += @{ name = $k; value = [string]$Extra[$k].value; type = [int]$Extra[$k].type; linkedId = $null }
  }
  $pass = ''; if ($Values.ContainsKey('Пароль ЭЦП')) { $pass = [string]$Values['Пароль ЭЦП'] }
  $item = [ordered]@{
    organizationId = $Vault.OrgId
    collectionIds  = @($Vault.CollectionId)
    folderId       = $null
    type           = 1
    name           = "$Name — $Bin"
    notes          = 'Запись создана автоматически для фирмы из кабинета ESEP. Пароль ЭЦП — поле «Пароль», файл ключа — вложение.'
    favorite       = $false
    reprompt       = 0
    fields         = $fields
    login          = [ordered]@{ username = $Bin; password = $(if ($pass) { $pass } else { $null }); totp = $null; uris = @() }
  }
  $r = Invoke-EsepBw @('create', 'item') -StdIn (ConvertTo-EsepBwArg $item) -Session $Vault.Session
  return (ConvertFrom-Json -InputObject $r)
}

# Перенести в наш объект записи служебное с сервера: revisionDate и вложения (наши поля, пароль, заметку не трогаем).
# Без этого второе сохранение той же записи (после edit или вложения) сервер отклоняет: «The client copy of this cipher is out of date».
function Update-EsepItemRevision($Item, $Fresh) {
  if ($null -eq $Item -or $null -eq $Fresh) { return }
  foreach ($p in @('revisionDate', 'attachments')) {
    if (-not $Fresh.PSObject.Properties[$p]) { continue }
    if ($Item.PSObject.Properties[$p]) { $Item.$p = $Fresh.$p } else { $Item | Add-Member -NotePropertyName $p -NotePropertyValue $Fresh.$p -Force }
  }
}
# Свежая запись из bw (-Sync — сначала забрать изменения с сервера) → объект или $null
function Get-EsepVaultItem($Vault, [string]$Id, [switch]$Sync) {
  if ($Sync) { Invoke-EsepBw @('sync') -Session $Vault.Session | Out-Null }
  $r = Invoke-EsepBw @('get', 'item', $Id) -Session $Vault.Session
  if (-not $r -or -not $r.Trim()) { return $null }
  return (ConvertFrom-Json -InputObject $r)
}
# Ответ bw (JSON записи) → освежить объект; не JSON — запись берём заново
function Update-EsepItemFromBw($Vault, $Item, [string]$Out) {
  $n = $null
  if ($Out -and $Out.Trim().StartsWith('{')) { try { $n = ConvertFrom-Json -InputObject $Out } catch { $n = $null } }
  if ($null -eq $n -or -not $n.PSObject.Properties['revisionDate']) { $n = Get-EsepVaultItem $Vault ([string]$Item.id) }
  Update-EsepItemRevision $Item $n
}
# Сохранить изменённую запись. Перед сохранением сверяем revisionDate с данными bw; после — берём новую из ответа.
# Сервер ответил «out of date» — bw sync, освежаем revisionDate и вложения, повторяем один раз.
function Save-EsepVaultItem($Vault, $Item) {
  $id = [string]$Item.id
  try { Update-EsepItemRevision $Item (Get-EsepVaultItem $Vault $id) } catch { }
  try {
    $out = Invoke-EsepBw @('edit', 'item', $id) -StdIn (ConvertTo-EsepBwArg $Item) -Session $Vault.Session
  } catch {
    if ($_.Exception.Message -notmatch 'out of date|Resync') { throw }
    Update-EsepItemRevision $Item (Get-EsepVaultItem $Vault $id -Sync)
    $out = Invoke-EsepBw @('edit', 'item', $id) -StdIn (ConvertTo-EsepBwArg $Item) -Session $Vault.Session
  }
  try { Update-EsepItemFromBw $Vault $Item $out } catch { }   # запись уже сохранена; не освежили — следующее сохранение освежит само
}

# robot-api vault_firms → [{bin, name}] действующих фирм кабинета
function Get-EsepCabinetFirms {
  $key = Get-EsepCred $script:EsepVault.CredRobotKey
  [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
  $body = [Text.Encoding]::UTF8.GetBytes('{"action":"vault_firms"}')
  $r = Invoke-RestMethod -Method Post -Uri $script:EsepVault.Api -Headers @{ 'x-robot-key' = $key.Secret } -ContentType 'application/json; charset=utf-8' -Body $body -TimeoutSec 60
  if (-not $r.ok) { throw "robot-api vault_firms: $($r.error)" }
  return @($r.firms)
}

# Путь к ключу — в папке этой фирмы на компьютере ESEP (<EcpDir>\<БИН>\ и её подпапки: «прежний», «не проверен»)? (09.12.2026)
# Ключи вне неё (Яндекс.Диск и любая другая папка) роботам не отдаются (vault-read.ps1) — ответ Жанны 09.12.2026, п. 1.
# Сравнение без учёта регистра, путь приводится к полному (.. и лишние \ не обходят проверку). Пустой или кривой путь — $false.
# Папка <БИН>\, подпапки и сам файл не должны быть символической ссылкой / junction (ReparsePoint): иначе ключ на деле лежит вне папки ключей
# (замечание контролёра 09.12.2026). Несуществующие части пути не проверяются — их отсеет Test-Path у вызывающего.
function Test-EsepEcpPathOk([string]$Path, [string]$Bin) {
  if (-not $Path -or -not $Path.Trim() -or $Bin.Length -ne 12) { return $false }
  try {
    $full = [IO.Path]::GetFullPath($Path.Trim())
    $top = [IO.Path]::GetFullPath((Join-Path $script:EsepVault.EcpDir $Bin)).TrimEnd('\', '/')
  } catch { return $false }
  if (-not $full.StartsWith($top + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase)) { return $false }
  $cur = $full
  while ($cur -and $cur.Length -ge $top.Length) {
    if (Test-Path -LiteralPath $cur) {
      try { $fi = Get-Item -LiteralPath $cur -Force } catch { return $false }
      if ($fi.Attributes -band [IO.FileAttributes]::ReparsePoint) { return $false }
    }
    $cur = [IO.Path]::GetDirectoryName($cur)
  }
  return $true
}
function Test-EsepItemActive($Item) { return -not ($Item.PSObject.Properties['deletedDate'] -and $Item.deletedDate) }

# БИН фирм, у которых ключ ЭЦП лежит в папке ключей компьютера ESEP: запись не в корзине, есть пароль записи (пароль ЭЦП),
# «Путь к ЭЦП» — в <EcpDir>\<БИН>\ и файл на месте. Только БИН — пароли и пути наружу не уходят (решения Жанны 08.12 и 09.12.2026).
# Ключ вне папки (Яндекс.Диск) и одно вложение без файла не считаются: роботам их vault-read.ps1 не отдаёт.
function Get-EsepVaultEcpBins($Items) {
  $bins = @{}
  foreach ($it in @($Items)) {
    if ($null -eq $it -or -not (Test-EsepItemActive $it)) { continue }
    $b = Get-EsepItemBin $it
    if (-not $b -or -not (Get-EsepItemPassword $it)) { continue }
    $p = Get-EsepItemField $it 'Путь к ЭЦП'
    if ((Test-EsepEcpPathOk $p $b) -and (Test-Path -LiteralPath $p -PathType Leaf)) { $bins[$b] = $true }
  }
  return @($bins.Keys | Sort-Object)
}
# Сколько записей ещё ссылаются на ключ вне папки ключей (Яндекс.Диск и пр.): запись не в корзине, есть пароль и «Путь к ЭЦП» не в <EcpDir>\<БИН>\.
# Только число — в кабинет («Управление → Ошибки»), пока не станет 0 (перенос — vault-legacy-move.ps1)
function Get-EsepVaultOutsideCount($Items) {
  $n = 0
  foreach ($it in @($Items)) {
    if ($null -eq $it -or -not (Test-EsepItemActive $it)) { continue }
    $b = Get-EsepItemBin $it; $p = Get-EsepItemField $it 'Путь к ЭЦП'
    if ($b -and $p -and (Get-EsepItemPassword $it) -and -not (Test-EsepEcpPathOk $p $b)) { $n++ }
  }
  return $n
}

# robot-api vault_report: у этих фирм прежний ключ ЭЦП лежит в папке ключей (кабинет: «роботы пока работают на прежнем ключе ESEP») → {count, marked};
# -Left — сколько ключей ещё вне папки ключей (только число; меньше 0 — не отправлять); -NoCopy — сколько ключей без вложения в записи
function Send-EsepVaultReport([string[]]$Bins, [int]$Left = -1, [int]$NoCopy = -1) {
  $body = @{ action = 'vault_report'; bins = @($Bins) }
  if ($Left -ge 0) { $body['yandex'] = $Left }
  if ($NoCopy -ge 0) { $body['nocopy'] = $NoCopy }   # 10.12.2026: сколько ключей не удалось положить вложением в запись (ночная копия хранилища)
  return (Invoke-EsepRobotApi $body 60)
}

# Ошибка во «Управление» → «Ошибки» (robot-api error). Одинаковый текст — не чаще раза в 6 часов.
function Send-EsepVaultError([string]$Text, [string]$Robot = 'kn_monitoring') {
  try {
    $stateFile = Join-Path $script:EsepVault.Logs 'last-error.txt'
    $t = 'Хранилище ЭЦП: ' + $Text
    if ($t.Length -gt 500) { $t = $t.Substring(0, 500) }
    if (Test-Path $stateFile) {
      $last = Get-Content $stateFile -Raw -Encoding UTF8
      $age = (Get-Date) - (Get-Item $stateFile).LastWriteTime
      if ($last -and $last.Trim() -eq $t -and $age.TotalHours -lt 6) { return }
    }
    $key = Get-EsepCred $script:EsepVault.CredRobotKey
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    $body = [Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -InputObject @{ action = 'error'; robot = $Robot; text = $t } -Compress))
    Invoke-RestMethod -Method Post -Uri $script:EsepVault.Api -Headers @{ 'x-robot-key' = $key.Secret } -ContentType 'application/json; charset=utf-8' -Body $body -TimeoutSec 30 | Out-Null
    [IO.File]::WriteAllText($stateFile, $t, [Text.Encoding]::UTF8)
  } catch { }
}

# ---------- почтовый ящик (vault-inbox.ps1): запись секретов в запись фирмы, вложение ключа, архив старых ключей ----------
# Поле записи: добавить, если нет; старое значение скрытого поля — в историю паролей записи (Bitwarden показывает её в «История пароля»),
# ничего не удаляется. Тип: 1 — скрытое (пароли), 0 — текст (почта, телефон, логин, путь).
function Set-EsepItemField($Item, [string]$Name, [string]$Value, [int]$Type = 0) {
  if (-not $Item.PSObject.Properties['fields'] -or $null -eq $Item.fields) { $Item | Add-Member -NotePropertyName fields -NotePropertyValue @() -Force }
  $f = @($Item.fields) | Where-Object { [string]$_.name -eq $Name } | Select-Object -First 1
  if ($f) {
    if ([string]$f.value -eq $Value) { return $false }
    if ($Type -eq 1 -and $f.value) { Add-EsepItemHistory $Item ($Name + ': ' + [string]$f.value) }
    $f.value = $Value
  } else {
    $Item.fields = @($Item.fields) + @([pscustomobject]@{ name = $Name; value = $Value; type = $Type; linkedId = $null })
  }
  return $true
}
function Add-EsepItemHistory($Item, [string]$Old) {
  if (-not $Old) { return }
  $h = @(); if ($Item.PSObject.Properties['passwordHistory'] -and $Item.passwordHistory) { $h = @($Item.passwordHistory) }
  $h = @([pscustomobject]@{ lastUsedDate = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ss.fffZ'); password = $Old }) + $h
  if ($Item.PSObject.Properties['passwordHistory']) { $Item.passwordHistory = $h } else { $Item | Add-Member -NotePropertyName passwordHistory -NotePropertyValue $h -Force }
}
# Секреты фирмы в запись: 'Пароль ЭЦП' — пароль записи (старый — в историю), остальные — поля (имя начинается с «Пароль» — скрытое).
# Сохраняет запись, если что-то поменялось. Возвращает $true/$false.
function Set-EsepVaultSecret($Vault, $Item, [hashtable]$Values) {
  $changed = $false
  foreach ($k in $Values.Keys) {
    $v = [string]$Values[$k]
    if (-not $v) { continue }
    if ($k -eq 'Пароль ЭЦП') {
      if (-not $Item.PSObject.Properties['login'] -or -not $Item.login) { $Item | Add-Member -NotePropertyName login -NotePropertyValue ([pscustomobject]@{ username = ''; password = $null; totp = $null; uris = @() }) -Force }
      $old = [string]$Item.login.password
      if ($old -ne $v) { if ($old) { Add-EsepItemHistory $Item $old }; $Item.login.password = $v; $changed = $true }
      continue
    }
    $t = 0; if ($k -like 'Пароль*') { $t = 1 }
    if (Set-EsepItemField $Item $k $v $t) { $changed = $true }
  }
  if ($changed) { Save-EsepVaultItem $Vault $Item }
  return $changed
}
# Строка в заметке записи (например «ЭЦП заменена 08.12.2026: старый.p12 — в архиве»); заметку не перезаписывает, только дописывает
function Add-EsepItemNote($Item, [string]$Line) {
  $n = ''; if ($Item.PSObject.Properties['notes'] -and $Item.notes) { $n = [string]$Item.notes }
  $Item.notes = ($n.TrimEnd() + "`n" + $Line).Trim()
}
# Файл ключа — вложением в запись фирмы (старые вложения остаются). Вложение меняет revisionDate записи на сервере —
# у объекта $Item сразу освежаем revisionDate и вложения, чтобы следующее сохранение той же записи прошло.
function Add-EsepVaultAttachment($Vault, $Item, [string]$Path) {
  $out = Invoke-EsepBw @('create', 'attachment', '--file', $Path, '--itemid', ([string]$Item.id)) -Session $Vault.Session
  try { Update-EsepItemFromBw $Vault $Item $out } catch { }
}
# Старые файлы ключа фирмы → <папка БИН>\архив\<ГГГГ-ММ-ДД>\ ; возвращает имена перенесённых файлов.
# Вместе с ними — прежний ключ из подпапки «прежний» (перенесён с Яндекс.Диска, vault-legacy-move.ps1; 09.12.2026), пустая «прежний» удаляется.
# -LegacyOnly — только «прежний» (ключ из кабинета уже на месте: повтор после сбоя)
function Move-EsepEcpToArchive([string]$Dir, [switch]$LegacyOnly) {
  $moved = @()
  if (-not (Test-Path -LiteralPath $Dir)) { return $moved }
  $old = @()
  if (-not $LegacyOnly) { $old = @(Get-ChildItem -LiteralPath $Dir -File | Where-Object { $_.Extension -match '^\.(p12|pfx)$' }) }
  $ldir = Join-Path $Dir $script:EsepLegacyDir
  if (Test-Path -LiteralPath $ldir -PathType Container) { $old += @(Get-ChildItem -LiteralPath $ldir -File | Where-Object { $_.Extension -match '^\.(p12|pfx)$' }) }
  if (-not $old.Count) { Remove-EsepEmptyDir $ldir; return $moved }
  $arc = Join-Path (Join-Path $Dir 'архив') (Get-Date -Format 'yyyy-MM-dd')
  if (-not (Test-Path -LiteralPath $arc)) { New-Item -ItemType Directory -Path $arc -Force | Out-Null }
  foreach ($f in $old) {
    $to = Join-Path $arc $f.Name
    if (Test-Path -LiteralPath $to) { $to = Join-Path $arc ($f.BaseName + '-' + (Get-Date -Format 'HHmmss') + $f.Extension) }
    if (Test-Path -LiteralPath $to) { $to = Join-Path $arc ($f.BaseName + '-' + [guid]::NewGuid().ToString('N').Substring(0, 6) + $f.Extension) }
    Move-Item -LiteralPath $f.FullName -Destination $to
    $moved += $f.Name
  }
  Remove-EsepEmptyDir $ldir
  return $moved
}
# В папке фирмы есть прежний ключ (подпапка «прежний» с .p12/.pfx)?
function Test-EsepLegacyEcp([string]$Dir) {
  $ldir = Join-Path $Dir $script:EsepLegacyDir
  if (-not (Test-Path -LiteralPath $ldir -PathType Container)) { return $false }
  return [bool](@(Get-ChildItem -LiteralPath $ldir -File | Where-Object { $_.Extension -match '^\.(p12|pfx)$' }).Count)
}

# ---------- уход с Яндекс.Диска (vault-legacy-move.ps1, ответ Жанны 09.12.2026): прежний ключ — в <EcpDir>\<БИН>\прежний\ ----------
$script:EsepLegacyDir = 'прежний'
# Откуда ключ записи (для экрана и журнала — без пути): 'Яндекс.Диск' | 'другая папка'
function Get-EsepEcpSourceName([string]$Path) { if ($Path -match '(?i)yandex|яндекс') { return 'Яндекс.Диск' } else { return 'другая папка' } }
# Один прежний ключ записи: скопировать файл «Путь к ЭЦП» (вне папки ключей) в <EcpDir>\<БИН>\прежний\, сверить SHA-256,
# переписать «Путь к ЭЦП» (старый путь — в истории записи), строка в заметке. Исходник не трогаем — удаляет Жанна после проверки.
# Повтор безопасен: тот же файл (по SHA-256) уже в «прежний» — берём его. -DryRun — ничего не копирует и не сохраняет.
# → @{ Code = 'moved' | 'dry' | 'inside' (уже в папке ключей) | 'nopath' | 'nofile' | 'hash' (копия не совпала); From = 'Яндекс.Диск' | 'другая папка' | '' }
function Copy-EsepLegacyEcp($Vault, $Item, [string]$Bin, [switch]$DryRun) {
  $src = Get-EsepItemField $Item 'Путь к ЭЦП'
  if (-not $src) { return @{ Code = 'nopath'; From = '' } }
  if (Test-EsepEcpPathOk $src $Bin) { return @{ Code = 'inside'; From = '' } }
  $from = Get-EsepEcpSourceName $src
  if (-not (Test-Path -LiteralPath $src -PathType Leaf)) { return @{ Code = 'nofile'; From = $from } }
  if ($DryRun) { return @{ Code = 'dry'; From = $from } }
  $ldir = Join-Path (Join-Path $script:EsepVault.EcpDir $Bin) $script:EsepLegacyDir
  if (-not (Test-Path -LiteralPath $ldir)) { New-Item -ItemType Directory -Path $ldir -Force | Out-Null }   # права — по наследованию от папки ключей
  $hash = Get-EsepSha256 $src
  $same = @(Get-ChildItem -LiteralPath $ldir -File | Where-Object { (Get-EsepSha256 $_.FullName) -eq $hash }) | Select-Object -First 1
  if ($same) { $to = $same.FullName }
  else {
    $fname = Split-Path $src -Leaf
    $to = Join-Path $ldir $fname
    if (Test-Path -LiteralPath $to) { $to = Join-Path $ldir ([IO.Path]::GetFileNameWithoutExtension($fname) + '-' + (Get-Date -Format 'HHmmss') + [IO.Path]::GetExtension($fname)) }
    Copy-Item -LiteralPath $src -Destination $to
    if ((Get-EsepSha256 $to) -ne $hash) { Remove-Item -LiteralPath $to -Force -ErrorAction SilentlyContinue; return @{ Code = 'hash'; From = $from } }
  }
  Add-EsepItemHistory $Item ('Путь к ЭЦП: ' + $src)
  [void](Set-EsepItemField $Item 'Путь к ЭЦП' $to 0)
  Add-EsepItemNote $Item ('Прежний ключ перенесён с ' + $(if ($from -eq 'Яндекс.Диск') { 'Яндекс.Диска' } else { 'другой папки' }) + ' ' + (Get-Date -Format 'dd.MM.yyyy') + ': ' + (Split-Path $to -Leaf) + ' — в папке «' + $script:EsepLegacyDir + '»')
  Save-EsepVaultItem $Vault $Item
  return @{ Code = 'moved'; From = $from }
}

# Вызов robot-api: {action, …} → ответ (ошибка — исключение). -Cred — запись Диспетчера учётных данных (по умолчанию ключ робота)
function Invoke-EsepRobotApi([hashtable]$Body, [int]$TimeoutSec = 60, [string]$Cred = '') {
  if (-not $Cred) { $Cred = $script:EsepVault.CredRobotKey }
  $key = Get-EsepCred $Cred
  [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
  $b = [Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -InputObject $Body -Depth 6 -Compress))
  $r = Invoke-RestMethod -Method Post -Uri $script:EsepVault.Api -Headers @{ 'x-robot-key' = $key.Secret } -ContentType 'application/json; charset=utf-8' -Body $b -TimeoutSec $TimeoutSec
  if ($null -eq $r -or ($r.PSObject.Properties['ok'] -and -not $r.ok)) { throw ('robot-api ' + $Body.action + ': ' + $(if ($r) { [string]$r.error } else { 'пустой ответ' })) }
  return $r
}

# ---------- ГОСТ-ключ: итог проверки компьютером ESEP (vault-gost.ps1, «Проверка ключа ЭЦП», решение Жанны 08.12.2026) ----------
# Режим pending — у фирмы был ключ, новый лежит в <БИН>\не проверен\ и в полях «(не проверен)»; режим active — ключа не было,
# ГОСТ-ключ уже действующий («Пароль ЭЦП», «Путь к ЭЦП»). Порядок как в vault-inbox.ps1: сначала запись, потом файлы;
# повтор после сбоя доделывает перенос и не трогает уже переключённое. Пароли — только в записи хранилища, в журнал не пишутся.
$script:EsepGostPass = 'Пароль ГОСТ-ключа (не проверен)'
$script:EsepGostPath = 'Путь к ГОСТ-ключу (не проверен)'
function Get-EsepSha256([string]$Path) { return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash }
function Get-EsepItemNotes($Item) { if ($Item.PSObject.Properties['notes'] -and $Item.notes) { return [string]$Item.notes } else { return '' } }
# пустую папку («не проверен», «новый») — удалить; с файлами — не трогать (без -Recurse; решение Жанны 08.12.2026 22:55)
function Remove-EsepEmptyDir([string]$Dir) {
  if (-not $Dir -or -not (Test-Path -LiteralPath $Dir -PathType Container)) { return }
  if (@(Get-ChildItem -LiteralPath $Dir -Force).Count -eq 0) { Remove-Item -LiteralPath $Dir -Force -ErrorAction SilentlyContinue }
}
# файлы ключей (.p12/.pfx) папки → в <папка>\<дата> (для «не принят»); возвращает имена
function Move-EsepEcpFiles([string]$From, [string]$To) {
  $moved = @()
  if (-not (Test-Path -LiteralPath $From)) { return $moved }
  foreach ($f in @(Get-ChildItem -LiteralPath $From -File | Where-Object { $_.Extension -match '^\.(p12|pfx)$' })) {
    if (-not (Test-Path -LiteralPath $To)) { New-Item -ItemType Directory -Path $To -Force | Out-Null }
    $t = Join-Path $To $f.Name
    if (Test-Path -LiteralPath $t) { $t = Join-Path $To ($f.BaseName + '-' + (Get-Date -Format 'HHmmss') + $f.Extension) }
    Move-Item -LiteralPath $f.FullName -Destination $t
    $moved += $f.Name
  }
  return $moved
}
# Итог страницы проверки перепроверяется так же, как на сервере (robot-api gost.ts): владелец = фирма — в ключе есть БИН организации (OU=BIN) →
# сверяется только он (ключ ТОО на ИП-руководителя — не ключ ИП), БИН нет → ИИН владельца (ИП); срок не истёк; ещё не начал действовать — not_yet.
# → @{ Code = 'ok' | 'wrong_owner' | 'expired' | 'not_yet' | 'robot_error'; Text = … }
function Test-EsepGostCert([string]$Bin, $Cert) {
  $ob = ([string]$Cert['owner_bin']) -replace '\D', ''; $oi = ([string]$Cert['owner_iin']) -replace '\D', ''
  if ($Bin.Length -ne 12) { return @{ Code = 'robot_error'; Text = 'у фирмы нет БИН/ИИН' } }
  $mine = if ($ob) { $ob -eq $Bin } else { $oi -eq $Bin }
  if (-not $mine) {
    $who = if ($ob.Length -eq 12) { "БИН $ob" } elseif ($oi.Length -eq 12) { "ИИН $oi (ключ физического лица, без БИН организации)" } else { 'неизвестного владельца' }
    return @{ Code = 'wrong_owner'; Text = "ключ выписан на $who, а фирма — $Bin" }
  }
  $to = [string]$Cert['valid_to']
  if ($to -notmatch '^\d{4}-\d{2}-\d{2}$') { return @{ Code = 'robot_error'; Text = 'нет срока ключа' } }
  $today = [DateTime]::UtcNow.AddHours(5).ToString('yyyy-MM-dd')
  if ([string]::CompareOrdinal($to, $today) -lt 0) { return @{ Code = 'expired'; Text = ('срок ключа закончился ' + ($to -replace '^(\d{4})-(\d{2})-(\d{2})$', '$3.$2.$1')) } }
  $from = [string]$Cert['valid_from']
  if ($from -match '^\d{4}-\d{2}-\d{2}$' -and [string]::CompareOrdinal($from, $today) -gt 0) { return @{ Code = 'not_yet'; Text = ('ключ начнёт действовать ' + ($from -replace '^(\d{4})-(\d{2})-(\d{2})$', '$3.$2.$1')) } }
  return @{ Code = 'ok'; Text = '' }
}
# Ключ проверен, режим pending: файл из «не проверен» — в папку фирмы (через «новый»), прежний — в архив\<дата>\,
# «Пароль ЭЦП» ← «Пароль ГОСТ-ключа (не проверен)» (старый — в историю), «Путь к ЭЦП» ← новый путь, поля «(не проверен)» — пустые.
# $FileName — имя файла из кабинета: в записи другой непроверенный ключ (успели загрузить новый) — ничего не трогаем.
# $By — кем проверен, для заметки: «роботом» (vault-gost.ps1) или «браузером» (vault-inbox.ps1, ключ прочитан при загрузке в кабинете).
# Пустая папка «не проверен» после переноса удаляется (решение Жанны 08.12.2026 22:55).
# → 'ok' | 'already' (переключено раньше, доделан перенос) | 'nothing'
function Switch-EsepEcpPending($Vault, $Item, [string]$Bin, [string]$FileName = '', [string]$By = 'роботом') {
  $dir = Join-Path $script:EsepVault.EcpDir $Bin
  $stageDir = Join-Path $dir 'новый'
  $gdir = Join-Path $dir 'не проверен'
  $line = 'ГОСТ-ключ проверен ' + $By + ' и переключён ' + (Get-Date -Format 'dd.MM.yyyy')
  $gp = Get-EsepItemField $Item $script:EsepGostPath
  $gw = Get-EsepItemField $Item $script:EsepGostPass
  if (-not $gp -and -not $gw) {
    # повтор после сбоя: запись уже переключена — доделать перенос файлов
    $cur = Get-EsepItemField $Item 'Путь к ЭЦП'
    if ($cur) {
      $staged = Join-Path $stageDir (Split-Path $cur -Leaf)
      if ((Test-Path -LiteralPath $staged) -and -not (Test-Path -LiteralPath $cur)) {
        [void](Move-EsepEcpToArchive $dir)
        Move-Item -LiteralPath $staged -Destination $cur -Force
      }
      if ((Test-Path -LiteralPath $cur) -and (Test-Path -LiteralPath $gdir)) {
        $h = Get-EsepSha256 $cur
        Get-ChildItem -LiteralPath $gdir -File | Where-Object { (Get-EsepSha256 $_.FullName) -eq $h } | Remove-Item -Force -ErrorAction SilentlyContinue
      }
    }
    if (Test-Path -LiteralPath $stageDir) { Remove-Item -LiteralPath $stageDir -Recurse -Force -ErrorAction SilentlyContinue }
    Remove-EsepEmptyDir $gdir
    # «уже переключён» — по строке заметки с именем этого файла (не по сегодняшней дате: повтор может быть на другой день)
    if ($FileName -and (Get-EsepItemNotes $Item) -match ('переключён \d\d\.\d\d\.\d{4}: ' + [regex]::Escape($FileName))) { return 'already' } else { return 'nothing' }
  }
  if ($FileName -and $gp -and (Split-Path $gp -Leaf) -ne $FileName) { throw 'в записи другой непроверенный ключ (загружен новый) — пропущено' }
  if (-not $gw) { throw 'в записи нет «Пароль ГОСТ-ключа (не проверен)»' }
  if (-not $gp -or -not (Test-Path -LiteralPath $gp)) { throw 'нет файла ГОСТ-ключа в папке «не проверен»' }
  $fname = Split-Path $gp -Leaf
  if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
  $hash = Get-EsepSha256 $gp
  $same = @(Get-ChildItem -LiteralPath $dir -File | Where-Object { $_.Extension -match '^\.(p12|pfx)$' -and (Get-EsepSha256 $_.FullName) -eq $hash }) | Select-Object -First 1
  $target = if ($same) { $same.FullName } else { Join-Path $dir $fname }
  $stage = Join-Path $stageDir $fname
  if (-not $same) {
    New-Item -ItemType Directory -Path $stageDir -Force | Out-Null
    Copy-Item -LiteralPath $gp -Destination $stage -Force
  }
  # запись: сначала пароль и путь (сохраняется), потом поля «(не проверен)» и заметка
  [void](Set-EsepVaultSecret $Vault $Item @{ 'Пароль ЭЦП' = $gw; 'Путь к ЭЦП' = $target })
  [void](Set-EsepItemField $Item $script:EsepGostPass '' 1)
  [void](Set-EsepItemField $Item $script:EsepGostPath '' 0)
  Add-EsepItemNote $Item ($line + ': ' + $fname)
  Save-EsepVaultItem $Vault $Item
  $hadOld = Test-EsepLegacyEcp $dir   # прежний ключ ESEP (до кабинета) — в архив вместе со старыми, как в vault-inbox.ps1 (09.12.2026)
  if (-not $same) {
    $moved = @(Move-EsepEcpToArchive $dir)
    Move-Item -LiteralPath $stage -Destination $target -Force
  } else { $moved = @(); if ($hadOld) { $moved = @(Move-EsepEcpToArchive $dir -LegacyOnly) } }
  if ($moved.Count) {
    Add-EsepItemNote $Item ('ЭЦП заменена ' + (Get-Date -Format 'dd.MM.yyyy') + ': ' + ($moved -join ', ') + ' — в архиве (' + (Join-Path $dir 'архив') + ')')
    if ($hadOld) { Add-EsepItemNote $Item ('Прежний ключ заменён ключом из кабинета ' + (Get-Date -Format 'dd.MM.yyyy')) }
    Save-EsepVaultItem $Vault $Item
  }
  if (Test-Path -LiteralPath $stageDir) { Remove-Item -LiteralPath $stageDir -Recurse -Force -ErrorAction SilentlyContinue }
  Remove-Item -LiteralPath $gp -Force -ErrorAction SilentlyContinue   # копия уже в папке фирмы и во вложении записи
  Remove-EsepEmptyDir $gdir
  return 'ok'
}
# Ключ проверен, режим active (ключа раньше не было, ГОСТ уже действующий): только заметка → 'ok' | 'already' | 'nothing' (ключа в записи нет)
# $FileName — имя файла из кабинета: в «Путь к ЭЦП» другой ключ — ничего не трогаем; $By — «роботом» или «браузером» (как у Switch-EsepEcpPending)
function Confirm-EsepEcpActive($Vault, $Item, [string]$ValidTo = '', [string]$FileName = '', [string]$By = 'роботом') {
  $cur = Get-EsepItemField $Item 'Путь к ЭЦП'
  if (-not $cur) { return 'nothing' }
  $fname = Split-Path $cur -Leaf
  if ($FileName -and $fname -ne $FileName) { throw 'в записи другой ключ ЭЦП — пропущено' }
  if ((Get-EsepItemNotes $Item) -match ('проверен (роботом|браузером) \d\d\.\d\d\.\d{4}: ' + [regex]::Escape($fname))) { return 'already' }
  $line = 'ГОСТ-ключ проверен ' + $By + ' ' + (Get-Date -Format 'dd.MM.yyyy') + ': ' + $fname
  Add-EsepItemNote $Item ($line + $(if ($ValidTo) { ' (действует по ' + ($ValidTo -replace '^(\d{4})-(\d{2})-(\d{2})$', '$3.$2.$1') + ')' } else { '' }))
  Save-EsepVaultItem $Vault $Item
  return 'ok'
}
# Ключ не принят (окончательно): pending — файл из «не проверен» в <БИН>\не принят\<дата>\, поля «(не проверен)» очистить, прежний ключ не трогать;
# active — «Пароль ЭЦП» и «Путь к ЭЦП» очистить (старое — в истории записи; решение Жанны 08.12.2026, вопрос 1), файл — в «не принят».
# $FileName — имя файла из кабинета: в записи другой ключ — ничего не трогаем. → 'ok' | 'already' | 'nothing'
function Reject-EsepEcpPending($Vault, $Item, [string]$Bin, [string]$Mode, [string]$Code, [string]$FileName = '') {
  $dir = Join-Path $script:EsepVault.EcpDir $Bin
  $rej = Join-Path (Join-Path $dir 'не принят') (Get-Date -Format 'yyyy-MM-dd')
  $line = 'ГОСТ-ключ не принят ' + (Get-Date -Format 'dd.MM.yyyy') + ': ' + $Code
  # «уже отклонён» — по строке заметки с кодом и именем этого файла (не по сегодняшней дате)
  $done = $FileName -and ((Get-EsepItemNotes $Item) -match ('не принят \d\d\.\d\d\.\d{4}: ' + [regex]::Escape($Code) + ' — ' + [regex]::Escape($FileName)))
  if ($Mode -eq 'pending') {
    $gp = Get-EsepItemField $Item $script:EsepGostPath
    $gw = Get-EsepItemField $Item $script:EsepGostPass
    if (-not $gp -and -not $gw) {
      if ($done) { [void](Move-EsepEcpFiles (Join-Path $dir 'не проверен') $rej); Remove-EsepEmptyDir (Join-Path $dir 'не проверен'); return 'already' }
      return 'nothing'
    }
    if ($FileName -and $gp -and (Split-Path $gp -Leaf) -ne $FileName) { throw 'в записи другой непроверенный ключ (загружен новый) — пропущено' }
    [void](Set-EsepItemField $Item $script:EsepGostPass '' 1)
    [void](Set-EsepItemField $Item $script:EsepGostPath '' 0)
    Add-EsepItemNote $Item ($line + $(if ($gp) { ' — ' + (Split-Path $gp -Leaf) + ' в папке «не принят»' } else { '' }) + '; роботы работают с прежним ключом')
    Save-EsepVaultItem $Vault $Item
    if ($gp -and (Test-Path -LiteralPath $gp)) {
      if (-not (Test-Path -LiteralPath $rej)) { New-Item -ItemType Directory -Path $rej -Force | Out-Null }
      Move-Item -LiteralPath $gp -Destination (Join-Path $rej (Split-Path $gp -Leaf)) -Force
    }
    Remove-EsepEmptyDir (Join-Path $dir 'не проверен')
    return 'ok'
  }
  $cur = Get-EsepItemField $Item 'Путь к ЭЦП'
  $pw = Get-EsepItemPassword $Item
  if (-not $cur -and -not $pw) { if ($done) { return 'already' } else { return 'nothing' } }
  if ($FileName -and $cur -and (Split-Path $cur -Leaf) -ne $FileName) { throw 'в записи другой ключ ЭЦП — пропущено' }
  if ($pw) { Add-EsepItemHistory $Item $pw; $Item.login.password = $null }
  [void](Set-EsepItemField $Item 'Путь к ЭЦП' '' 0)
  Add-EsepItemNote $Item ($line + $(if ($cur) { ' — ' + (Split-Path $cur -Leaf) + ' в папке «не принят»' } else { '' }) + '; «Пароль ЭЦП» и «Путь к ЭЦП» очищены (прежнее — в истории записи)')
  Save-EsepVaultItem $Vault $Item
  if ($cur -and (Test-Path -LiteralPath $cur)) {
    if (-not (Test-Path -LiteralPath $rej)) { New-Item -ItemType Directory -Path $rej -Force | Out-Null }
    Move-Item -LiteralPath $cur -Destination (Join-Path $rej (Split-Path $cur -Leaf)) -Force
  }
  return 'ok'
}

# ---------- выдача утерянных ключей и паролей владельцу фирмы (vault-outbox.ps1, карточка 2026-12-10-uteryannye-klyuchi; только PowerShell 7.4+) ----------
# Вид пароля портала → поля записи фирмы: одна таблица для приёма (vault-inbox.ps1) и выдачи (vault-outbox.ps1); названия — как при переносе из Access
$script:EsepPortalFields = @{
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
$script:EsepOutMaxBytes = 256KB   # прежние ключи: не больше 256 КБ файлов за одну выдачу (конверт ≤ 700 000 знаков)
$script:EsepOutMaxFiles = 12

# Прежние пароли ЭЦП из «Истории пароля» записи: только пароли записи — всё вида «Имя: значение» (история полей: пароли порталов, путь, логины)
# пропускаем, даже если имя поля незнакомое (замечание контролёра 10.12.2026); без повторов, до 10
function Get-EsepOldEcpPasswords($Item) {
  $out = @()
  if (-not $Item.PSObject.Properties['passwordHistory'] -or -not $Item.passwordHistory) { return $out }
  foreach ($h in @($Item.passwordHistory)) {
    $p = [string]$h.password
    if (-not $p -or $p -match '^[^:\r\n]{1,60}: ') { continue }
    if ($out -notcontains $p) { $out += $p }
    if ($out.Count -ge 10) { break }
  }
  return $out
}

# Файл ключа → @{ name; b64; where } (where — «текущий», «прежний» или «архив <дата>»); байты сразу стираются
function Get-EsepKeyFileForOut([string]$Path, [string]$Where) {
  $b = [IO.File]::ReadAllBytes($Path)
  try {
    if ($b.Length -lt 100 -or $b.Length -gt 32768) { return $null }
    return [ordered]@{ name = [IO.Path]::GetFileName($Path); b64 = [Convert]::ToBase64String($b); where = $Where; size = $b.Length }
  } finally { [Array]::Clear($b, 0, $b.Length) }
}

# Что выдать по виду заявки — только из записи фирмы и папки ключей <EcpDir>\<БИН>\ (никогда не Яндекс.Диск и не другие папки).
# → @{ Code = 'ok' | 'not_found_vault' | 'no_file' | 'refused'; Text; Data (секреты — только в памяти); Meta (несекретное: files, names, legacy) }
# Пароль «Робота» 1С здесь не хранится и не выдаётся; «Логин 1С / Пароль 1С» записи — вход самого клиента (ответ Жанны 10.12.2026, п. 1),
# но если там логин «Робот» — отказ.
function Get-EsepVaultSecret($Item, [string]$Kind, [string]$Bin) {
  $no = { param($c, $t) @{ Code = $c; Text = $t; Data = $null; Meta = @{} } }
  switch ($Kind) {
    'ecp' {
      $pass = Get-EsepItemPassword $Item
      $path = Get-EsepItemField $Item 'Путь к ЭЦП'
      if (-not $pass) { return (& $no 'not_found_vault' 'в записи нет пароля ЭЦП') }
      if (-not (Test-EsepEcpPathOk $path $Bin) -or -not (Test-Path -LiteralPath $path -PathType Leaf)) { return (& $no 'no_file' 'файла ключа нет в папке ключей компьютера ESEP') }
      $legacy = (Split-Path (Split-Path $path -Parent) -Leaf) -eq $script:EsepLegacyDir
      $f = Get-EsepKeyFileForOut $path $(if ($legacy) { 'прежний' } else { 'текущий' })
      if (-not $f) { return (& $no 'no_file' 'файл ключа неверного размера') }
      return @{ Code = 'ok'; Data = [ordered]@{ files = @($f); password = $pass; legacy = $legacy }; Meta = @{ files = 1; names = @($f.name); legacy = $legacy } }
    }
    'ecp_old' {
      # прежние ключи: <БИН>\архив\<дата>\ и <БИН>\прежний\ (кроме текущего), новые сверху; пароли — текущий и прежние из истории записи
      # (какой к какому ключу — не записано: владелец подбирает, NCALayer скажет «неверный пароль»)
      $dir = Join-Path $script:EsepVault.EcpDir $Bin
      $cur = Get-EsepItemField $Item 'Путь к ЭЦП'
      # текущий ключ не повторяем, кроме прежнего ключа ESEP (папка «прежний»): для владельца это тоже прежний ключ (решение 10.12.2026)
      $curFull = ''; if ($cur -and (Test-EsepEcpPathOk $cur $Bin) -and (Split-Path (Split-Path $cur -Parent) -Leaf) -ne $script:EsepLegacyDir) { $curFull = [IO.Path]::GetFullPath($cur) }
      $cand = @()
      foreach ($sub in @('архив', $script:EsepLegacyDir)) {
        $d = Join-Path $dir $sub
        if (-not (Test-Path -LiteralPath $d -PathType Container)) { continue }
        $cand += @(Get-ChildItem -LiteralPath $d -File -Recurse | Where-Object { $_.Extension -match '^\.(p12|pfx)$' -and $_.FullName -ne $curFull -and (Test-EsepEcpPathOk $_.FullName $Bin) })
      }
      if (-not $cand.Count) { return (& $no 'not_found_vault' 'в архиве ключей фирмы нет прежних ключей') }
      $files = @(); $total = 0; $skipped = 0
      foreach ($c in ($cand | Sort-Object LastWriteTime -Descending)) {
        if ($files.Count -ge $script:EsepOutMaxFiles -or $total + $c.Length -gt $script:EsepOutMaxBytes) { $skipped++; continue }
        $where = if ($c.Directory.Name -eq $script:EsepLegacyDir) { 'прежний' } else { 'архив ' + $c.Directory.Name }
        $f = Get-EsepKeyFileForOut $c.FullName $where
        if ($f) { $files += $f; $total += $f.size }
      }
      if (-not $files.Count) { return (& $no 'not_found_vault' 'прежние ключи неверного размера') }
      $pw = @(); $p0 = Get-EsepItemPassword $Item; if ($p0) { $pw += $p0 }
      foreach ($p in (Get-EsepOldEcpPasswords $Item)) { if ($pw -notcontains $p) { $pw += $p } }
      return @{ Code = 'ok'; Data = [ordered]@{ files = $files; passwords = $pw; skipped = $skipped }; Meta = @{ files = $files.Count; names = @($files | ForEach-Object { $_.name }); legacy = $false } }
    }
    'ecp_pass' {
      $pass = Get-EsepItemPassword $Item
      if (-not $pass) { return (& $no 'not_found_vault' 'в записи нет пароля ЭЦП') }
      return @{ Code = 'ok'; Data = [ordered]@{ password = $pass }; Meta = @{} }
    }
    'onec_user' {
      $login = Get-EsepItemField $Item 'Логин 1С'; $pass = Get-EsepItemField $Item 'Пароль 1С'
      if ($login -match '^\s*(робот|robot)\b') { return (& $no 'refused' 'это вход «Робота» ESEP в 1С — он не выдаётся никому') }
      if (-not $pass) { return (& $no 'not_found_vault' 'в записи нет пароля 1С') }
      return @{ Code = 'ok'; Data = [ordered]@{ login = $login; password = $pass }; Meta = @{} }
    }
    default {
      $m = $script:EsepPortalFields[$Kind]
      if (-not $m) { return (& $no 'refused' 'этот вид ESEP не выдаёт') }
      $pass = Get-EsepItemField $Item $m.pass
      if (-not $pass) { return (& $no 'not_found_vault' ('в записи нет поля «' + $m.pass + '»')) }
      $d = [ordered]@{ password = $pass }
      foreach ($k in @('login', 'email', 'phone')) { if ($m.ContainsKey($k)) { $v = Get-EsepItemField $Item $m[$k]; if ($v) { $d[$k] = $v } } }
      return @{ Code = 'ok'; Data = $d; Meta = @{} }
    }
  }
}

# Конверт для браузера владельца: AES-256-GCM (случайный ключ, iv 12 байт, AAD) + ключ AES под открытый ключ браузера RSA-OAEP SHA-256 (4096).
# $PubB64 — SPKI base64 из заявки; $Plain — байты JSON (вызывающий стирает). → @{ v = '1'; ek; iv; ct } (ct — шифротекст и тег 16 байт в конце, как у WebCrypto)
function Protect-EsepForBrowser([string]$PubB64, [string]$Aad, [byte[]]$Plain) {
  $rsa = [System.Security.Cryptography.RSA]::Create()
  $key = $null
  try {
    $read = 0
    $rsa.ImportSubjectPublicKeyInfo([Convert]::FromBase64String($PubB64), [ref]$read)
    if ($rsa.KeySize -ne 4096) { throw "ключ браузера не RSA 4096 ($($rsa.KeySize))" }
    $key = [System.Security.Cryptography.RandomNumberGenerator]::GetBytes(32)
    $iv = [System.Security.Cryptography.RandomNumberGenerator]::GetBytes(12)
    $ct = [byte[]]::new($Plain.Length); $tag = [byte[]]::new(16)
    $g = [System.Security.Cryptography.AesGcm]::new($key, 16)
    try { $g.Encrypt($iv, $Plain, $ct, $tag, [Text.Encoding]::UTF8.GetBytes($Aad)) } finally { $g.Dispose() }
    $all = [byte[]]::new($ct.Length + 16)
    [Array]::Copy($ct, 0, $all, 0, $ct.Length); [Array]::Copy($tag, 0, $all, $ct.Length, 16)
    $ek = $rsa.Encrypt($key, [System.Security.Cryptography.RSAEncryptionPadding]::OaepSHA256)
    return [ordered]@{ v = '1'; ek = [Convert]::ToBase64String($ek); iv = [Convert]::ToBase64String($iv); ct = [Convert]::ToBase64String($all) }
  } finally {
    if ($key) { [Array]::Clear($key, 0, $key.Length) }
    $rsa.Dispose()
  }
}

# ---------- папка ЭЦП в ночной копии хранилища (vault-sync.ps1, карточка 2026-12-10-robot-v-vault-i-kopii, часть Б; Windows PowerShell 5.1 и 7) ----------
# Ночная копия хранилища (сервер → компьютер ESEP) содержит вложения записей, но не папку C:\ESEP\ЭЦП. Поэтому каждый действующий ключ
# («Путь к ЭЦП» в папке фирмы, файл на месте, есть пароль) должен лежать и вложением в записи фирмы: сверка по SHA-256 файла с вложением.
# Нет такого вложения — файл дозагружается вложением (прежние вложения остаются). Вложение для сверки скачивается один раз:
# SHA-256 запоминается по id вложения в <Logs>\ecp-attach-sha.json (только id и хэш, без имён и путей).
# Временный файл вложения — в C:\ESEP\vault\tmp (права папки C:\ESEP), удаляется сразу после подсчёта хэша; остатки убитого процесса — при следующем запуске.
# → @{ Checked; Uploaded = @(БИН); Failed = @(БИН); Would = @(БИН) (только -DryRun) }
function Sync-EsepEcpAttachments($Vault, $Items, [switch]$DryRun) {
  $res = @{ Checked = 0; Uploaded = @(); Failed = @(); Would = @() }
  $cacheFile = Join-Path $script:EsepVault.Logs 'ecp-attach-sha.json'
  $cache = @{}
  if (Test-Path -LiteralPath $cacheFile) {
    try { $o = ConvertFrom-Json -InputObject ([IO.File]::ReadAllText($cacheFile)); foreach ($p in $o.PSObject.Properties) { $cache[$p.Name] = [string]$p.Value } } catch { $cache = @{} }
  }
  $seen = @{}
  $tmp = Join-Path (Split-Path $script:EsepVault.BwData -Parent) 'tmp'
  # остатки прошлого запуска (процесс убит между скачиванием и удалением) — удалить сразу
  if (Test-Path -LiteralPath $tmp) { Get-ChildItem -LiteralPath $tmp -File -Filter '*.bin' -ErrorAction SilentlyContinue | Remove-Item -Force -ErrorAction SilentlyContinue }
  foreach ($it in @($Items)) {
    if ($null -eq $it -or -not (Test-EsepItemActive $it)) { continue }
    $b = Get-EsepItemBin $it
    if (-not $b -or -not (Get-EsepItemPassword $it)) { continue }
    $p = Get-EsepItemField $it 'Путь к ЭЦП'
    if (-not (Test-EsepEcpPathOk $p $b) -or -not (Test-Path -LiteralPath $p -PathType Leaf)) { continue }
    $res.Checked++
    try {
      $fh = (Get-EsepSha256 $p).ToLowerInvariant(); $flen = (Get-Item -LiteralPath $p).Length
      $atts = @(); if ($it.PSObject.Properties['attachments'] -and $it.attachments) { $atts = @($it.attachments) }
      $same = $false
      foreach ($a in $atts) {
        $aid = [string]$a.id; if (-not $aid) { continue }
        $seen[$aid] = $true
        $asz = -1L; [void][long]::TryParse([string]$a.size, [ref]$asz)
        if ($asz -ne $flen) { continue }
        if (-not $cache.ContainsKey($aid)) {
          if (-not (Test-Path -LiteralPath $tmp)) { New-Item -ItemType Directory -Path $tmp -Force | Out-Null }
          $tf = Join-Path $tmp ([guid]::NewGuid().ToString('N') + '.bin')
          try {
            Invoke-EsepBw @('get', 'attachment', $aid, '--itemid', ([string]$it.id), '--output', $tf) -Session $Vault.Session | Out-Null
            $cache[$aid] = (Get-EsepSha256 $tf).ToLowerInvariant()
          } finally { if (Test-Path -LiteralPath $tf) { Remove-Item -LiteralPath $tf -Force -ErrorAction SilentlyContinue } }
        }
        if ($cache[$aid] -eq $fh) { $same = $true; break }
      }
      if ($same) { continue }
      if ($DryRun) { $res.Would += $b; continue }
      $before = @{}; foreach ($a in $atts) { $before[[string]$a.id] = $true }
      Add-EsepVaultAttachment $Vault $it $p
      $new = @(); if ($it.PSObject.Properties['attachments'] -and $it.attachments) { $new = @($it.attachments | Where-Object { -not $before.ContainsKey([string]$_.id) }) }
      foreach ($a in $new) { $cache[[string]$a.id] = $fh; $seen[[string]$a.id] = $true }
      $res.Uploaded += $b
    } catch { $res.Failed += $b }
  }
  # в кэше — только вложения, которые ещё есть в записях
  $keep = [ordered]@{}; foreach ($k in $cache.Keys) { if ($seen.ContainsKey($k)) { $keep[$k] = $cache[$k] } }
  if (-not $DryRun) { try { [IO.File]::WriteAllText($cacheFile, (ConvertTo-Json -InputObject $keep -Compress), [Text.Encoding]::UTF8) } catch { } }
  return $res
}

# ---------- копия хранилища: ночная копия сервера на компьютер ESEP (vault-backup.ps1, vault-restore.ps1; только PowerShell 7.4+) ----------
# Карточка docs/tasks/2026-12-10-robot-v-vault-i-kopii.md, часть Б (ответы Жанны 10.12.2026). Сервер (ops/kz/vault-backup.sh) шифрует копию
# открытым ключом ESEP-Backup-<kid> (inbox-keygen.ps1 -Purpose backup); здесь — расшифровка в памяти и перешифровка паролем копии.
# Открытый архив на диск не пишется: всё в памяти, массивы с ключами и архивом стираются после работы.
# Формат .esepsrv — см. ops/kz/vault-backup.sh. Формат .esepbak (пароль копии из Диспетчера учётных данных «ESEP-Backup»):
#   «ESEPBAK1» | число итераций PBKDF2 (4 байта, старший первым) | соль (16) | iv (12) | тег (16) | шифротекст;
#   ключ = PBKDF2-SHA256(пароль UTF-8, соль, итерации, 32 байта); AES-256-GCM, доп. данные (AAD) — первые 40 байт (метка, итерации, соль, iv).
$script:EsepBakMagic = 'ESEPBAK1'
$script:EsepBakIter = 600000
$script:EsepBakMaxBytes = 512MB   # больше — в памяти не расшифровываем (README, «Копия хранилища»: сказать Claude, сделать потоком)

function Get-EsepBytes([byte[]]$A, [long]$Offset, [long]$Count) {
  if ($Offset -lt 0 -or $Count -lt 0 -or $Offset + $Count -gt $A.Length) { throw 'файл копии обрезан или повреждён' }
  $r = [byte[]]::new($Count); [Array]::Copy($A, $Offset, $r, 0, $Count); return , $r
}
function Clear-EsepBytes { foreach ($a in $args) { if ($a -is [byte[]]) { [Array]::Clear($a, 0, $a.Length) } } }
function Test-EsepBytesEqual([byte[]]$A, [byte[]]$B) {   # сравнение за постоянное время
  if ($A.Length -ne $B.Length) { return $false }
  $d = 0; for ($i = 0; $i -lt $A.Length; $i++) { $d = $d -bor ($A[$i] -bxor $B[$i]) }
  return ($d -eq 0)
}
function Get-EsepSha256Bytes([byte[]]$A) { return ([System.Security.Cryptography.SHA256]::HashData($A) | ForEach-Object { $_.ToString('x2') }) -join '' }

# kid серверной копии (без расшифровки) → строка
function Get-EsepServerBackupKid([byte[]]$Data) {
  if ($Data.Length -lt 64 -or [Text.Encoding]::ASCII.GetString($Data, 0, 8) -ne 'ESEPSRV1') { throw 'это не копия сервера ESEP (нет метки ESEPSRV1)' }
  return [Text.Encoding]::ASCII.GetString($Data, 9, $Data[8])
}
# Серверная копия .esepsrv → tar.gz (массив байт). $Rsa — закрытый ключ (на компьютере ESEP — CNG ESEP-Backup-<kid>).
# Сначала HMAC по всему файлу (не совпал — 'копия повреждена (HMAC)', ничего не расшифровываем), потом AES-256-CBC.
function Open-EsepServerBackup([byte[]]$Data, [System.Security.Cryptography.RSA]$Rsa) {
  $kid = Get-EsepServerBackupKid $Data
  $o = 9 + $Data[8]
  $ekn = [int]$Data[$o] * 256 + [int]$Data[$o + 1]
  $ek = Get-EsepBytes $Data ($o + 2) $ekn
  $body = $o + 2 + $ekn; $macAt = $Data.Length - 32
  if ($macAt - $body -lt 32) { throw 'файл копии обрезан или повреждён' }
  $sm = $null; $s = $null; $m = $null; $pass = $null; $kdf = $null; $key = $null
  try {
    try { $sm = $Rsa.Decrypt($ek, [System.Security.Cryptography.RSAEncryptionPadding]::OaepSHA256) }
    catch { throw "ключ компьютера ESEP не подходит к копии (kid $kid)" }
    if ($sm.Length -ne 64) { throw 'копия повреждена (ключ)' }
    $s = Get-EsepBytes $sm 0 32; $m = Get-EsepBytes $sm 32 32
    $h = [System.Security.Cryptography.HMACSHA256]::new($m)
    try { $calc = $h.ComputeHash($Data, 0, $macAt) } finally { $h.Dispose() }
    if (-not (Test-EsepBytesEqual $calc (Get-EsepBytes $Data $macAt 32))) { throw 'копия повреждена (HMAC)' }
    if ([Text.Encoding]::ASCII.GetString($Data, $body, 8) -ne 'Salted__') { throw 'копия повреждена (нет соли)' }
    $salt = Get-EsepBytes $Data ($body + 8) 8
    $ct = Get-EsepBytes $Data ($body + 16) ($macAt - $body - 16)
    $pass = [Text.Encoding]::ASCII.GetBytes(([Convert]::ToHexString($s)).ToLowerInvariant())
    $kdf = [System.Security.Cryptography.Rfc2898DeriveBytes]::Pbkdf2($pass, $salt, 10000, [System.Security.Cryptography.HashAlgorithmName]::SHA256, 48)
    $key = Get-EsepBytes $kdf 0 32
    $aes = [System.Security.Cryptography.Aes]::Create()
    try { $aes.Key = $key; $plain = $aes.DecryptCbc($ct, (Get-EsepBytes $kdf 32 16), [System.Security.Cryptography.PaddingMode]::PKCS7) } finally { $aes.Dispose() }
    return , $plain
  } finally { Clear-EsepBytes $sm $s $m $pass $kdf $key }
}

# Ключ из пароля копии (PBKDF2-SHA256)
function Get-EsepBakKey([string]$Password, [byte[]]$Salt, [int]$Iter) {
  $p = [Text.Encoding]::UTF8.GetBytes($Password)
  try { return , [System.Security.Cryptography.Rfc2898DeriveBytes]::Pbkdf2($p, $Salt, $Iter, [System.Security.Cryptography.HashAlgorithmName]::SHA256, 32) }
  finally { Clear-EsepBytes $p }
}
# tar.gz → .esepbak паролем копии; соль и iv — случайные каждый раз
function Protect-EsepBackup([byte[]]$Plain, [string]$Password) {
  if (-not $Password -or $Password.Length -lt 16) { throw 'пароль копии короче 16 знаков — задайте длинный (README, «Копия хранилища»)' }
  $salt = [System.Security.Cryptography.RandomNumberGenerator]::GetBytes(16)
  $iv = [System.Security.Cryptography.RandomNumberGenerator]::GetBytes(12)
  $it = [BitConverter]::GetBytes([int]$script:EsepBakIter); if ([BitConverter]::IsLittleEndian) { [Array]::Reverse($it) }
  $hdr = [byte[]]::new(40)
  [Array]::Copy([Text.Encoding]::ASCII.GetBytes($script:EsepBakMagic), 0, $hdr, 0, 8); [Array]::Copy($it, 0, $hdr, 8, 4)
  [Array]::Copy($salt, 0, $hdr, 12, 16); [Array]::Copy($iv, 0, $hdr, 28, 12)
  $key = Get-EsepBakKey $Password $salt $script:EsepBakIter
  try {
    $out = [byte[]]::new(56 + $Plain.Length); $ct = [byte[]]::new($Plain.Length); $tag = [byte[]]::new(16)
    $g = [System.Security.Cryptography.AesGcm]::new($key, 16)
    try { $g.Encrypt($iv, $Plain, $ct, $tag, $hdr) } finally { $g.Dispose() }
    [Array]::Copy($hdr, 0, $out, 0, 40); [Array]::Copy($tag, 0, $out, 40, 16); [Array]::Copy($ct, 0, $out, 56, $ct.Length)
    return , $out
  } finally { Clear-EsepBytes $key }
}
# .esepbak → tar.gz; неверный пароль или испорченный файл — 'пароль не подходит или файл повреждён'
function Unprotect-EsepBackup([byte[]]$Data, [string]$Password) {
  if ($Data.Length -lt 57 -or [Text.Encoding]::ASCII.GetString($Data, 0, 8) -ne $script:EsepBakMagic) { throw 'это не копия хранилища ESEP (нет метки ESEPBAK1)' }
  $it = Get-EsepBytes $Data 8 4; if ([BitConverter]::IsLittleEndian) { [Array]::Reverse($it) }
  $iter = [BitConverter]::ToInt32($it, 0)
  if ($iter -lt 100000 -or $iter -gt 10000000) { throw 'файл копии повреждён (итерации)' }
  $hdr = Get-EsepBytes $Data 0 40
  $key = Get-EsepBakKey $Password (Get-EsepBytes $Data 12 16) $iter
  try {
    $ct = Get-EsepBytes $Data 56 ($Data.Length - 56); $plain = [byte[]]::new($ct.Length)
    $g = [System.Security.Cryptography.AesGcm]::new($key, 16)
    try { $g.Decrypt((Get-EsepBytes $Data 28 12), $ct, (Get-EsepBytes $Data 40 16), $plain, $hdr) }
    catch { throw 'пароль не подходит или файл повреждён' }
    finally { $g.Dispose() }
    return , $plain
  } finally { Clear-EsepBytes $key }
}

# Что внутри tar.gz копии (в памяти): → @{ Files; Db (db.sqlite3 — база SQLite); Attachments; RsaKey; Config }
# Без db.sqlite3 или с не-SQLite внутри — это не копия Vaultwarden.
function Test-EsepVaultTar([byte[]]$Gz) {
  if ($Gz.Length -lt 2 -or $Gz[0] -ne 0x1F -or $Gz[1] -ne 0x8B) { throw 'внутри не архив tar.gz' }
  Add-Type -AssemblyName System.Formats.Tar -ErrorAction SilentlyContinue
  $r = @{ Files = 0; Db = $false; Attachments = 0; RsaKey = $false; Config = $false }
  $ms = [IO.MemoryStream]::new($Gz, $false)
  $zs = [IO.Compression.GZipStream]::new($ms, [IO.Compression.CompressionMode]::Decompress)
  $tr = [System.Formats.Tar.TarReader]::new($zs)
  try {
    while ($null -ne ($e = $tr.GetNextEntry())) {
      if ($e.EntryType -notin @([System.Formats.Tar.TarEntryType]::RegularFile, [System.Formats.Tar.TarEntryType]::V7RegularFile)) { continue }
      $n = ([string]$e.Name) -replace '^\./', ''
      $r.Files++
      if ($n -eq 'db.sqlite3' -and $e.DataStream) {
        $b = [byte[]]::new(16); $k = 0
        while ($k -lt 16) { $x = $e.DataStream.Read($b, $k, 16 - $k); if ($x -le 0) { break }; $k += $x }
        $r.Db = ([Text.Encoding]::ASCII.GetString($b, 0, $k) -eq "SQLite format 3`0")
      }
      elseif ($n -like 'attachments/*') { $r.Attachments++ }
      elseif ($n -like 'rsa_key*') { $r.RsaKey = $true }
      elseif ($n -eq 'config.json') { $r.Config = $true }
    }
  } finally { $tr.Dispose(); $zs.Dispose(); $ms.Dispose() }
  if (-not $r.Db) { throw 'в копии нет базы db.sqlite3 — это не копия Vaultwarden' }
  return $r
}

# Хранить последние $Keep копий .esepbak в папке; старые удалить → сколько осталось
function Remove-EsepOldBackups([string]$Dir, [int]$Keep) {
  $all = @(Get-ChildItem -LiteralPath $Dir -File -Filter 'vault-*.esepbak' | Sort-Object Name -Descending)
  for ($i = [Math]::Max($Keep, 1); $i -lt $all.Count; $i++) { Remove-Item -LiteralPath $all[$i].FullName -Force }
  return [Math]::Min($all.Count, [Math]::Max($Keep, 1))
}

# ---------- пароль «Робота» 1С — копия в хранилище ESEP (vault-inbox.ps1, решение Жанны 10.12.2026) ----------
# Записи «1С Робот — <база>» лежат в отдельной коллекции (ESEP_VAULT_ONEC_COLLECTION, по умолчанию «1С Робот»): vault-sync.ps1 и
# vault-outbox.ps1 работают только с коллекцией «ЭЦП фирм» и этих записей не видят — клиентам пароль «Робота» не выдаётся.
# Запись вида «Логин»: логин, пароль, адрес базы (URI), скрытое поле «База» (нормализованный адрес — по нему ищем, не по имени), заметка.
$script:EsepOnecBaseField = 'База'
# id коллекции по имени в организации открытого хранилища; нет такой (или не видна служебной учётке) — ''; сбой bw — исключение
function Get-EsepVaultCollectionId($Vault, [string]$Name) {
  $col = @(ConvertFrom-EsepJson (Invoke-EsepBw @('list', 'collections', '--organizationid', $Vault.OrgId) -Session $Vault.Session)) |
    Where-Object { $_.name -ceq $Name } | Select-Object -First 1
  if (-not $col) { return '' }
  return [string]$col.id
}
# запись коллекции с полем $Field = $Value (без корзины) → объект или $null
function Find-EsepVaultLogin($Vault, [string]$CollectionId, [string]$Field, [string]$Value) {
  $all = @(ConvertFrom-EsepJson (Invoke-EsepBw @('list', 'items', '--collectionid', $CollectionId) -Session $Vault.Session))
  return ($all | Where-Object { (Get-EsepItemField $_ $Field) -ceq $Value } | Select-Object -First 1)
}
# новая запись «Логин» в коллекции; $Fields — @{ имя = @{ value; type } }
function New-EsepVaultLogin($Vault, [string]$CollectionId, [string]$Name, [string]$User, [string]$Password, [string]$Uri, [hashtable]$Fields = @{}, [string]$Notes = '') {
  $fl = @()
  foreach ($k in $Fields.Keys) { $fl += @{ name = $k; value = [string]$Fields[$k].value; type = [int]$Fields[$k].type; linkedId = $null } }
  $item = [ordered]@{
    organizationId = $Vault.OrgId
    collectionIds  = @($CollectionId)
    folderId       = $null
    type           = 1
    name           = $Name
    notes          = $Notes
    favorite       = $false
    reprompt       = 1
    fields         = $fl
    login          = [ordered]@{ username = $User; password = $Password; totp = $null; uris = @(@{ match = $null; uri = $Uri }) }
  }
  $r = Invoke-EsepBw @('create', 'item') -StdIn (ConvertTo-EsepBwArg $item) -Session $Vault.Session
  return (ConvertFrom-Json -InputObject $r)
}
# сменить логин и пароль записи «Логин» (прежний пароль — в «Историю пароля»), строку — в заметку; сохраняет. → $true, если что-то поменялось
function Set-EsepVaultLogin($Vault, $Item, [string]$User, [string]$Password, [string]$NoteLine = '') {
  if (-not $Item.PSObject.Properties['login'] -or -not $Item.login) { $Item | Add-Member -NotePropertyName login -NotePropertyValue ([pscustomobject]@{ username = ''; password = $null; totp = $null; uris = @() }) -Force }
  $changed = $false
  # сравнение с учётом регистра: пароль, отличающийся только регистром, — другой пароль
  if ([string]$Item.login.username -cne $User) { $Item.login.username = $User; $changed = $true }
  $old = [string]$Item.login.password
  if ($old -cne $Password) { if ($old) { Add-EsepItemHistory $Item $old }; $Item.login.password = $Password; $changed = $true }
  if ($changed -and $NoteLine) { Add-EsepItemNote $Item $NoteLine }
  if ($changed) {
    Save-EsepVaultItem $Vault $Item
    # bw при edit может сам дописать прежний пароль в историю — тогда он там дважды; оставляем одну запись (пароли случайные, повторов не бывает)
    if ($old -and $old -cne $Password) {
      try {
        $f = Get-EsepVaultItem $Vault ([string]$Item.id)
        $h = @(); if ($f -and $f.PSObject.Properties['passwordHistory'] -and $f.passwordHistory) { $h = @($f.passwordHistory) }
        if (@($h | Where-Object { [string]$_.password -ceq $old }).Count -gt 1) {
          $keep = @(); $seen = $false
          foreach ($x in $h) { if ([string]$x.password -cne $old) { $keep += $x } elseif (-not $seen) { $seen = $true; $keep += $x } }
          if ($Item.PSObject.Properties['passwordHistory']) { $Item.passwordHistory = $keep } else { $Item | Add-Member -NotePropertyName passwordHistory -NotePropertyValue $keep -Force }
          Save-EsepVaultItem $Vault $Item
        }
      } catch { }   # пароль уже сохранён; лишняя строка истории — не беда
    }
  }
  return $changed
}
