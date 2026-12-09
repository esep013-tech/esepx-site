# Сборка обработки «Подключение ESEP» в пакетном режиме конфигуратора (без окон) — компьютер Жанны / компьютер ESEP с 1С.
#   1) пустая файловая база %LOCALAPPDATA%\ESEP\build-ib (один раз);
#   2) /LoadExternalDataProcessorOrReportFromFiles ops\1c\esep-connect\ПодключениеESEP.xml → cabinet\esep-connect.epf;
#   3) проверка: выгрузка собранного файла обратно (/DumpExternalDataProcessorOrReportToFiles) и сравнение модулей .bsl и Form.xml с исходником;
#   4) sha256 и вшивка в помощник cabinet\esep-open-1c.js (var EPF / var EPF_SHA256).
# Параметры: -V8 "C:\Program Files\1cv8\8.3.xx.xxxx\bin\1cv8.exe" — какой платформой собирать (по умолчанию самая старая 8.3 на компьютере:
#            файл, сохранённый новой платформой, старая может не открыть); -Canon — заменить исходник выгрузкой платформы (обязательно при первой сборке: XML написан вручную).
#            -IB "C:\…\папка файловой базы" — собирать в существующей файловой базе (пакетный режим на новой пустой базе падает
#            «Не найдена лицензия»: у базы должна быть лицензия; проверено 09.12.2026 на 8.3.23.2040); -IBUser "Имя" — пользователь этой базы,
#            пароль спрашивается при запуске (в файлы и журнал не пишется).
param([string]$V8 = '', [switch]$Canon, [string]$IB = '', [string]$IBUser = '')
$ErrorActionPreference = 'Stop'
$root = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
$src = Get-ChildItem (Join-Path $PSScriptRoot 'esep-connect') -Filter '*.xml' | Select-Object -First 1
$out = Join-Path $root 'cabinet\esep-connect.epf'
$ib = if ($IB) { $IB } else { Join-Path $env:LOCALAPPDATA 'ESEP\build-ib' }
$auth = @()
if ($IBUser) {
  $sec = Read-Host "Пароль пользователя $IBUser базы $ib (пусто — без пароля)" -AsSecureString
  $pw = [Runtime.InteropServices.Marshal]::PtrToStringBSTR([Runtime.InteropServices.Marshal]::SecureStringToBSTR($sec))
  $auth = @('/N', "`"$IBUser`"")
  if ($pw) { $auth += @('/P', "`"$pw`"") }
}
$dump = Join-Path $env:LOCALAPPDATA 'ESEP\connect-dump'   # не %TEMP%: там бывает короткое имя пути (ABC~1), а пути ниже сравниваются по строке
$log = Join-Path $env:TEMP 'esep-connect-build.log'

if (-not $V8) {
  $c = @()
  foreach ($pf in @($env:ProgramFiles, ${env:ProgramFiles(x86)})) { if ($pf -and (Test-Path "$pf\1cv8")) { $c += Get-ChildItem "$pf\1cv8" -Directory | Where-Object { $_.Name -match '^8\.3\.\d+\.\d+$' -and (Test-Path "$($_.FullName)\bin\1cv8.exe") } } }
  if (-not $c) { throw 'Не найдена платформа 1С 8.3 с конфигуратором (1cv8.exe). Укажите путь: build-epf.cmd -V8 "...\bin\1cv8.exe"' }
  $V8 = ($c | Sort-Object { [version]$_.Name } | Select-Object -First 1).FullName + '\bin\1cv8.exe'
}
Write-Host "Платформа: $V8"
function Run1C([string[]]$a) {
  if (Test-Path $log) { Remove-Item $log -Force }
  $p = Start-Process -FilePath $V8 -ArgumentList $a -Wait -PassThru -WindowStyle Hidden
  $t = if (Test-Path $log) { Get-Content $log -Raw -Encoding UTF8 } else { '' }
  if ($p.ExitCode -ne 0) { throw "1С вернула код $($p.ExitCode). Журнал:`n$t" }
  if ($t.Trim()) { Write-Host $t }
}
if (-not $IB -and -not (Test-Path (Join-Path $ib '1Cv8.1CD'))) {
  Write-Host 'Создаю пустую базу для сборки…'
  New-Item -ItemType Directory -Force -Path (Split-Path $ib) | Out-Null
  Run1C @('CREATEINFOBASE', "File=`"$ib`"", '/Out', "`"$log`"")
}
Write-Host 'Собираю .epf…'
Run1C (@('DESIGNER', '/F', "`"$ib`"") + $auth + @('/DisableStartupDialogs', '/DisableStartupMessages', '/LoadExternalDataProcessorOrReportFromFiles', "`"$($src.FullName)`"", "`"$out`"", '/Out', "`"$log`""))
if (-not (Test-Path $out)) { throw 'Файл .epf не появился — см. журнал выше' }

Write-Host 'Проверка: выгружаю собранный файл обратно…'
if (Test-Path $dump) { Remove-Item $dump -Recurse -Force }
New-Item -ItemType Directory -Force -Path $dump | Out-Null
Run1C (@('DESIGNER', '/F', "`"$ib`"") + $auth + @('/DisableStartupDialogs', '/DisableStartupMessages', '/DumpExternalDataProcessorOrReportToFiles', "`"$(Join-Path $dump $src.Name)`"", "`"$out`"", '/Out', "`"$log`""))
$srcDir = Join-Path $PSScriptRoot 'esep-connect'
function Same([string]$a, [string]$b) {
  $x = (Get-Content $a -Raw -Encoding UTF8).TrimStart([char]0xFEFF).Replace("`r`n", "`n").TrimEnd()
  $y = (Get-Content $b -Raw -Encoding UTF8).TrimStart([char]0xFEFF).Replace("`r`n", "`n").TrimEnd()
  return $x -eq $y
}
# модули .bsl сравниваются всегда и ДО -Canon: молча изменённый платформой код должен быть виден (круг 2, замечание 6)
$diff = 0
foreach ($f in Get-ChildItem $srcDir -Recurse -Filter '*.bsl') {
  $rel = $f.FullName.Substring($srcDir.Length); $d = Join-Path $dump $rel
  if (-not (Test-Path $d)) { Write-Host "  нет в выгрузке: $rel"; $diff++; continue }
  if (-not (Same $f.FullName $d)) { Write-Host "  отличается: $rel"; $diff++ }
}
if ($diff) { throw "Модули .bsl в выгрузке не совпали с исходником ($diff файлов) — .epf не вшит" }
Write-Host '  модули .bsl совпадают с исходником'
if ($Canon) {
  # -Canon канонизирует только XML (написанный вручную XML платформа переформатирует); .bsl уже сверены выше
  Get-ChildItem $dump -Recurse -File | Where-Object { $_.Extension -ne '.bsl' } | ForEach-Object {
    $t = Join-Path $srcDir $_.FullName.Substring($dump.Length); New-Item -ItemType Directory -Force -Path (Split-Path $t) | Out-Null; Copy-Item $_.FullName $t -Force }
  Write-Host "  XML исходника заменён выгрузкой платформы ($srcDir) — закоммитьте (git diff по .bsl должен быть пустым)"
} else {
  foreach ($f in Get-ChildItem $srcDir -Recurse -Filter 'Form.xml') {
    $rel = $f.FullName.Substring($srcDir.Length); $d = Join-Path $dump $rel
    if (-not (Test-Path $d) -or -not (Same $f.FullName $d)) { Write-Host "  отличается: $rel"; $diff++ }
  }
  if ($diff) { throw "Форма в выгрузке не совпала с исходником ($diff файлов) — .epf не вшит. Первая сборка — с ключом -Canon." }
  Write-Host '  формы (Form.xml) совпадают с исходником'
}

$sha = (Get-FileHash $out -Algorithm SHA256).Hash.ToLower()
$b64 = [Convert]::ToBase64String([IO.File]::ReadAllBytes($out))
$js = Join-Path $root 'cabinet\esep-open-1c.js'
$s = [IO.File]::ReadAllText($js)
$s = [regex]::Replace($s, "(?m)^var EPF_SHA256 = '[0-9a-f]*';", "var EPF_SHA256 = '$sha';")
$s = [regex]::Replace($s, "(?m)^var EPF = '[A-Za-z0-9+/=]*';", "var EPF = '$b64';")
[IO.File]::WriteAllText($js, $s, (New-Object Text.UTF8Encoding $false))
$ver = (Get-Item $V8).Directory.Parent.Name
Write-Host ''
Write-Host "Готово: $out"
Write-Host "  платформа сборки: $ver"
Write-Host "  sha256: $sha  (вшит в cabinet\esep-open-1c.js)"
Write-Host 'Запишите sha256 и версию платформы в карточку задачи.'
