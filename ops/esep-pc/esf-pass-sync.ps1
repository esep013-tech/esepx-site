# Задание «ИС ЭСФ: пароль в 1С» (Планировщик Windows на компьютере ESEP, раз в 15 минут, и сразу после приёма пароля «ИС ЭСФ» почтовым ящиком;
# установка — README.md, шаг 12). Карточка docs/tasks/2026-12-11-profil-is-esf.md, решения Жанны 11.12.2026.
# Пароль ИС ЭСФ хранится в 1С клиента — в пользователе ИС ЭСФ «Робот» (реквизит ПарольАутентификации справочника ПользователиИСЭСФ).
# Пользователя и профиль ИС ЭСФ «Робот» создаёт обработка «Подключение ESEP» (без пароля); пароль пишет это задание:
#   robot-api esf_pass_list → фирмы, где обработка создала пользователя ИС ЭСФ «Робот» (БИН, база 1С, ИИН владельца ключа ЭЦП)
#   → пароль ИС ЭСФ из хранилища («ЭЦП фирм» → запись фирмы → «Пароль ЭСФ»), пароль «Робота» базы — из коллекции «1С Робот»
#   → OData 1С «Роботом»: пользователь ИС ЭСФ «Робота» (владелец — пользователь «Робот») с этим ИИН → PATCH ПарольАутентификации → прочитать
#     и сверить → robot-api esf_pass_report {bin, st} (без пароля).
# Когда записывать заново: в C:\ESEP\esf-pass\<БИН>.txt — только отпечаток HMAC-SHA256 (пароль + БИН + ИИН + элемент 1С; ключ — fp-key.dpapi
# там же, DPAPI CurrentUser), не пароль. Пароль в
# «Доступах к порталам» сменили (или пользователь ИС ЭСФ пересоздан) — отпечаток другой, пароль пишется снова; совпал — ничего не делаем.
# Пароли — только в памяти: в журнал, файлы и кабинет не попадают. В журнал — БИН, хост базы и итог, без ИИН.
# Ничего, кроме пароля пользователя ИС ЭСФ «Робота» этой фирмы, в 1С не меняется. Нет пользователя — no_user (его создаёт обработка).
# Только PowerShell 7 (как vault-inbox.ps1).
#   -Bins      только эти фирмы (vault-inbox.ps1 после приёма пароля «ИС ЭСФ»)
#   -Force     записать, даже если отпечаток совпал
#   -DryRun    всё проверить, но в 1С не писать и кабинету не отвечать
#   -ErrorRobot  код робота для строки в «Управление» → «Ошибки»
#Requires -Version 7.0
param([string[]]$Bins = @(), [switch]$Force, [switch]$DryRun, [string]$ErrorRobot = 'kn_monitoring')
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'vault-common.ps1')

$log = 'esf-pass-sync'
$FpDir = Get-EsepVaultSetting 'ESEP_ESF_PASS_DIR' 'C:\ESEP\esf-pass'   # тест — C:\ESEP\esf-pass-тест
$PassField = $script:EsepPortalFields['esf'].pass                       # «Пароль ЭСФ»
$OnecLogin = 'Робот'

class EsfFail : System.Exception { [string]$Code; EsfFail([string]$c, [string]$m) : base($m) { $this.Code = $c } }
function Fail([string]$Code, [string]$Text) { throw [EsfFail]::new($Code, $Text) }

# Ключ отпечатков: 32 случайных байта, создаётся один раз в $FpDir\fp-key.dpapi, зашифрован DPAPI (CurrentUser — расшифрует только эта
# учётная запись Windows на этом компьютере). Без ключа отпечаток из файла не проверить подбором пароля. Ключа нет или он не читается —
# создаётся новый: старые отпечатки не совпадут, и пароли ИС ЭСФ один раз запишутся заново.
function Get-EsfFpKey {
  $kf = Join-Path $FpDir 'fp-key.dpapi'
  if (Test-Path -LiteralPath $kf) {
    try {
      $ss = ConvertTo-SecureString -String ([IO.File]::ReadAllText($kf).Trim())
      $k = [Convert]::FromBase64String([Net.NetworkCredential]::new('', $ss).Password)
      if ($k.Length -eq 32) { return ,$k }
    } catch { }
    Write-EsepVaultLog $log 'ключ отпечатков не читается — создаю новый (пароли ИС ЭСФ запишутся заново)'
  }
  $k = [System.Security.Cryptography.RandomNumberGenerator]::GetBytes(32)
  $ss = ConvertTo-SecureString -String ([Convert]::ToBase64String($k)) -AsPlainText -Force
  [IO.File]::WriteAllText($kf, (ConvertFrom-SecureString -SecureString $ss))
  return ,$k
}
# отпечаток: HMAC-SHA256 с ключом отпечатков (не голый SHA-256 — слабый пароль ИС ЭСФ по файлу не подобрать)
function Get-EsfFp([string]$Text) {
  $b = [Text.Encoding]::UTF8.GetBytes($Text)
  try { return ([System.Security.Cryptography.HMACSHA256]::HashData($script:FpKey, $b) | ForEach-Object { $_.ToString('x2') }) -join '' } finally { [Array]::Clear($b, 0, $b.Length) }
}

# OData базы 1С «Роботом»: путь после /odata/standard.odata/ → {Status, Json}. Адрес — только https и только внутри базы.
function Invoke-EsepOdata([string]$Base, [string]$User, [string]$Pass, [string]$Path, [string]$Method = 'GET', $Body = $null) {
  if ($Base -notmatch '^https://[^/\s]+') { Fail 'error' 'адрес базы 1С не https' }
  $u = [Uri]::new($Base.TrimEnd('/') + '/odata/standard.odata/' + $Path)
  $b = [Uri]::new($Base.TrimEnd('/') + '/')
  if ($u.Authority -ne $b.Authority -or -not $u.AbsolutePath.StartsWith($b.AbsolutePath)) { Fail 'error' 'запрос не к адресу этой 1С' }
  $auth = 'Basic ' + [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($User + ':' + $Pass))
  $p = @{ Uri = $u; Method = $Method; Headers = @{ Authorization = $auth; Accept = 'application/json' }; TimeoutSec = 60; SkipHttpErrorCheck = $true; MaximumRedirection = 0 }
  if ($null -ne $Body) { $p.Body = [Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -InputObject $Body -Compress)); $p.ContentType = 'application/json; charset=utf-8' }
  try { $r = Invoke-WebRequest @p } catch { Fail 'error' ('1С не ответила: ' + $_.Exception.Message) } finally { $auth = $null; $p = $null }
  $j = $null
  if ($r.Content) { try { $j = ConvertFrom-Json -InputObject ([string]$r.Content) } catch { $j = $null } }
  return [pscustomobject]@{ Status = [int]$r.StatusCode; Json = $j }
}
function Get-OdataValue($R) { if ($R.Json -and $R.Json.PSObject.Properties['value']) { return @($R.Json.value) } else { return @() } }
$q = { param([string]$s) [Uri]::EscapeDataString($s) }

$lock = $null; $vault = $null; $code = 0; $nOk = 0; $nSame = 0; $nBad = 0
try {
  $r = Invoke-EsepRobotApi @{ action = 'esf_pass_list' }
  $list = @(); if ($r.PSObject.Properties['items'] -and $r.items) { $list = @($r.items) }
  if ($Bins.Count) { $want = @($Bins | ForEach-Object { ([string]$_) -replace '\D', '' }); $list = @($list | Where-Object { $want -contains [string]$_.bin }) }
  if (-not $list.Count) { exit 0 }
  if (-not (Test-Path -LiteralPath $FpDir)) { New-Item -ItemType Directory -Path $FpDir -Force | Out-Null }

  $lock = Enter-EsepVaultLock
  $script:FpKey = Get-EsfFpKey   # под замком: два запуска сразу не создадут два ключа
  $vault = Open-EsepVault
  $byBin = @{}
  foreach ($it in @(Get-EsepVaultItems $vault)) { $b = Get-EsepItemBin $it; if ($b -and -not $byBin.ContainsKey($b)) { $byBin[$b] = $it } }
  # пароли «Робота» баз — коллекция «1С Робот», запись по скрытому полю «База»
  $robot = @{}
  $col = Get-EsepVaultCollectionId $vault $script:EsepVault.OnecCollection
  if ($col) {
    foreach ($it in @(ConvertFrom-EsepJson (Invoke-EsepBw @('list', 'items', '--collectionid', $col) -Session $vault.Session))) {
      $bb = Get-EsepItemField $it $script:EsepOnecBaseField
      if ($bb -and -not $robot.ContainsKey($bb)) { $robot[$bb] = $it }
    }
  }

  $written = @{}   # Ref_Key пользователя ИС ЭСФ → отпечаток пароля (две фирмы с одним руководителем — один пользователь ИС ЭСФ)
  foreach ($grp in @($list | Group-Object -Property base)) {
    $base = [string]$grp.Name; $h = '?'; try { $h = ([Uri]$base).Authority } catch { }
    $ri = $robot[$base]; $rLogin = ''; $rPass = ''
    if ($ri) { if ($ri.PSObject.Properties['login'] -and $ri.login -and $ri.login.PSObject.Properties['username']) { $rLogin = [string]$ri.login.username }; $rPass = Get-EsepItemPassword $ri }
    $robotKey = $null; $users = @(); $baseErr = $null
    try {
      if (-not $rPass) { Fail 'no_robot_pass' ('в хранилище нет пароля «Робота» этой базы (коллекция «' + $script:EsepVault.OnecCollection + '»)') }
      if (-not $rLogin) { $rLogin = $OnecLogin }
      # пользователь 1С «Робот» и его пользователи ИС ЭСФ (только владелец — «Робот»: чужих пользователей ИС ЭСФ не читаем)
      $ru = Invoke-EsepOdata $base $rLogin $rPass ('Catalog_Пользователи?$format=json&$select=Ref_Key&$filter=' + (& $q ("Description eq '" + $OnecLogin + "' and DeletionMark eq false")))
      if ($ru.Status -eq 401) { Fail 'no_robot_pass' '1С не приняла пароль «Робота» из хранилища' }
      if ($ru.Status -ne 200) { Fail 'error' ('справочник «Пользователи» в OData не открыт (ответ ' + $ru.Status + ')') }
      $robotKey = [string]((Get-OdataValue $ru) | Select-Object -First 1).Ref_Key
      if (-not $robotKey) { Fail 'no_user' 'в 1С нет пользователя «Робот» — «Подключить заново»' }
      $uu = Invoke-EsepOdata $base $rLogin $rPass ('Catalog_ПользователиИСЭСФ?$format=json&$select=Ref_Key,ИмяАутентификации&$filter=' + (& $q ("Owner_Key eq guid'" + $robotKey + "' and DeletionMark eq false")))
      if ($uu.Status -ne 200) { Fail 'error' ('справочник «Пользователи ИС ЭСФ» в OData не открыт (ответ ' + $uu.Status + ') — «Подключить заново» добавит его в состав OData') }
      $users = @(Get-OdataValue $uu)
    } catch {
      $ex = $_.Exception; $baseErr = @{ Code = $(if ($ex -is [EsfFail]) { $ex.Code } else { 'error' }); Text = $ex.Message }
    }
    foreach ($f in $grp.Group) {
      $bin = [string]$f.bin; $iin = [string]$f.iin; $pass = ''; $st = 'ok'; $txt = ''
      try {
        if ($baseErr) { Fail $baseErr.Code $baseErr.Text }
        $vi = $byBin[$bin]
        if ($vi) { $pass = Get-EsepItemField $vi $PassField }
        if (-not $pass) { Fail 'no_pass' 'в хранилище нет пароля ИС ЭСФ — внесите его в кабинете: «Карточка фирмы» → «Доступы к порталам» → «ИС ЭСФ»' }
        $u = $users | Where-Object { ([string]$_.'ИмяАутентификации').Trim() -eq $iin } | Select-Object -First 1
        if (-not $u) { Fail 'no_user' 'в 1С нет пользователя ИС ЭСФ «Робот» с ИИН из ключа ЭЦП — «Подключить заново»' }
        $ref = [string]$u.Ref_Key
        $fp = Get-EsfFp ($pass + '|' + $bin + '|' + $iin + '|' + $ref)
        $fpFile = Join-Path $FpDir ($bin + '.txt')
        $old = if (Test-Path -LiteralPath $fpFile) { ([IO.File]::ReadAllText($fpFile)).Trim() } else { '' }
        if ($written.ContainsKey($ref)) {
          # тот же пользователь ИС ЭСФ уже записан в этом запуске (другая фирма с тем же руководителем)
          if ($written[$ref] -ne (Get-EsfFp ($pass + '|' + $ref))) { Fail 'error' 'у фирм с одним руководителем в «Доступах к порталам» разные пароли ИС ЭСФ — оставьте один' }
          if (-not $DryRun) { [IO.File]::WriteAllText($fpFile, $fp) }
          Write-EsepVaultLog $log ("$bin ($h) — тот же пользователь ИС ЭСФ, пароль уже записан")
        } elseif ($old -eq $fp -and -not $Force) {
          $nSame++
          continue   # отпечаток совпал — пароль в 1С уже этот, кабинету сообщать нечего
        } else {
          if ($DryRun) { Write-EsepVaultLog $log ("проверка: $bin ($h) — пароль ИС ЭСФ был бы записан"); continue }
          $pr = Invoke-EsepOdata $base $rLogin $rPass ("Catalog_ПользователиИСЭСФ(guid'" + $ref + "')?`$format=json") 'PATCH' @{ 'ПарольАутентификации' = $pass }
          if ($pr.Status -lt 200 -or $pr.Status -ge 300) { Fail 'error' ('1С не записала пароль ИС ЭСФ (ответ ' + $pr.Status + ')') }
          # проверка: 1С отдаёт то, что записали (сравнение в памяти, с учётом регистра)
          $cr = Invoke-EsepOdata $base $rLogin $rPass ("Catalog_ПользователиИСЭСФ(guid'" + $ref + "')?`$format=json&`$select=ПарольАутентификации")
          $back = if ($cr.Json -and $cr.Json.PSObject.Properties['ПарольАутентификации']) { [string]$cr.Json.'ПарольАутентификации' } else { $null }
          $okBack = ($cr.Status -eq 200 -and $back -ceq $pass); $back = $null; $cr = $null
          if (-not $okBack) { Fail 'error' '1С сохранила не тот пароль ИС ЭСФ (проверка после записи не сошлась)' }
          $written[$ref] = Get-EsfFp ($pass + '|' + $ref)
          [IO.File]::WriteAllText($fpFile, $fp)
          Write-EsepVaultLog $log ("$bin ($h) — пароль ИС ЭСФ записан в 1С и проверен")
        }
        $nOk++
      } catch {
        $ex = $_.Exception; $st = if ($ex -is [EsfFail]) { $ex.Code } else { 'error' }; $txt = $ex.Message
        if ($txt.Length -gt 200) { $txt = $txt.Substring(0, 200) }
        $nBad++
        Write-EsepVaultLog $log ("$bin ($h) — не записан: $st — $txt")
      } finally { $pass = $null }
      if ($DryRun) { continue }
      try { Invoke-EsepRobotApi @{ action = 'esf_pass_report'; bin = $bin; st = $st; text = $txt } | Out-Null }
      catch { Write-EsepVaultLog $log ("$bin — итог в кабинет не отправлен: " + $_.Exception.Message) }
      if ($st -eq 'error') { Send-EsepVaultError ('пароль ИС ЭСФ в 1С: ' + $bin + ' — ' + $txt) $ErrorRobot }
    }
    $rPass = $null
  }
  if ($nOk -or $nBad) { Write-EsepVaultLog $log ("фирм {0}: записано {1}, без изменений {2}, не записано {3}" -f $list.Count, $nOk, $nSame, $nBad) }
} catch {
  $msg = $_.Exception.Message
  Write-EsepVaultLog $log ('ОШИБКА: ' + $msg)
  if (-not $DryRun) { Send-EsepVaultError ('пароль ИС ЭСФ в 1С: ' + $msg) $ErrorRobot }
  $code = 1
} finally {
  if ($vault) { Close-EsepVault $vault }
  Exit-EsepVaultLock $lock
  [GC]::Collect()
}
exit $code
