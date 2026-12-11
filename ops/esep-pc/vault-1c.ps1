# Пароли «Робота» 1С из хранилища — для роботов UiPath (шаг ops/uipath/Пароль 1С.xaml, «Invoke Power Shell»), 11.12.2026.
# С 10.12.2026 у каждой базы 1С свой пароль пользователя «Робот» (задаёт сервер, копию кладёт vault-inbox.ps1 в коллекцию «1С Робот»,
# запись «1С Робот — <база>»). Зашитого пароля в роботах больше нет и запасного общего тоже (решения Жанны 11.12.2026):
# у баз, ещё не переведённых на свой пароль, — такие же записи «1С Робот — <база>», внесённые вручную (пароль — прежний общий).
# База записи: поле «База» (любого типа: скрытое — от vault-inbox.ps1, текстовое — из ручного импорта CSV), иначе первый адрес (URI),
# иначе имя записи после «1С Робот — ».
# Возвращает один System.Data.DataTable, столбцы:
#   «База»   — адрес базы, приведённый так же, как в роботе: без пробелов и «#» по краям, нижний регистр, без https:// / http://,
#              без завершающего «/» (например vc03.vci.kz/680406400261_vc03_bk)
#   «Пароль» — пароль «Робота» этой базы
# Записи без пароля, в корзине и без адреса не отдаются; несколько записей на одну базу — берётся изменённая последней (revisionDate). Коллекция — ESEP_VAULT_ONEC_COLLECTION
# (по умолчанию «1С Робот», тест — «1С Робот (тест)»), как в vault-inbox.ps1. Нет коллекции — ошибка (робот пишет предупреждение
# и по каждой фирме — «нет пароля «Робота» для базы …», без входа в 1С).
# Разблокирует хранилище один раз, читает, сразу блокирует. Пароли — только в памяти процесса робота: ничего не пишет на диск и в журнал.
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'vault-common.ps1')

$NamePrefix = '1С Робот — '

# тот же ключ, что считает робот (ops/uipath/patch_parol_1c.py): Trim, Trim('#'), нижний регистр, без https:// и http://, без «/» в конце
function Get-EsepOnecKey([string]$Url) {
  if (-not $Url) { return '' }
  $k = $Url.Trim().Trim('#').ToLowerInvariant().Replace('https://', '').Replace('http://', '')
  return $k.TrimEnd('/')
}

$dt = New-Object System.Data.DataTable 'Пароли 1С'
foreach ($c in @('База', 'Пароль')) { [void]$dt.Columns.Add($c, [string]) }

$lock = $null; $vault = $null
try {
  $lock = Enter-EsepVaultLock
  $vault = Open-EsepVault
  $col = Get-EsepVaultCollectionId $vault $script:EsepVault.OnecCollection
  if (-not $col) { throw "нет коллекции «$($script:EsepVault.OnecCollection)» или она не видна служебной учётке" }
  $items = @(ConvertFrom-EsepJson (Invoke-EsepBw @('list', 'items', '--collectionid', $col) -Session $vault.Session))
  $best = @{}   # база → @{ Pass; Rev }
  foreach ($it in $items) {
    if ($null -eq $it -or -not (Test-EsepItemActive $it)) { continue }
    $pass = Get-EsepItemPassword $it
    if (-not $pass) { continue }
    $key = Get-EsepOnecKey (Get-EsepItemField $it $script:EsepOnecBaseField)   # поле «База» любого типа
    if (-not $key -and $it.PSObject.Properties['login'] -and $it.login -and $it.login.PSObject.Properties['uris'] -and $it.login.uris) {
      $key = Get-EsepOnecKey ([string](@($it.login.uris)[0].uri))
    }
    $nm = [string]$it.name
    if (-not $key -and $nm.StartsWith($NamePrefix)) { $key = Get-EsepOnecKey $nm.Substring($NamePrefix.Length) }
    if (-not $key) { continue }
    $rev = [DateTime]::MinValue
    if ($it.PSObject.Properties['revisionDate'] -and $it.revisionDate) {
      if ($it.revisionDate -is [DateTime]) { $rev = $it.revisionDate.ToUniversalTime() }
      else { [void][DateTime]::TryParse([string]$it.revisionDate, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]'AdjustToUniversal,AssumeUniversal', [ref]$rev) }
    }
    if ($best.ContainsKey($key) -and $best[$key].Rev -ge $rev) { continue }
    $best[$key] = @{ Pass = $pass; Rev = $rev }
  }
  foreach ($k in @($best.Keys | Sort-Object)) {
    $r = $dt.NewRow()
    $r['База'] = $k
    $r['Пароль'] = $best[$k].Pass
    $dt.Rows.Add($r)
  }
} finally {
  if ($vault) { Close-EsepVault $vault }
  Exit-EsepVaultLock $lock
}
Write-Output -NoEnumerate $dt
