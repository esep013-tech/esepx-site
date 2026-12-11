# ESEP, 11.12.2026: задания «ESEP …» в Планировщике (хранилище, почтовый ящик, выдача, копия, пароль ИС ЭСФ) запускали
# PowerShell с -WindowStyle Hidden — окно всё равно мелькает на долю секунды и забирает фокус (мешает вводить пароль в 1С).
# Скрипт переводит каждое такое задание на запуск через C:\ESEP\vault\run-hidden.vbs — без окна вообще.
# Перед изменением сохраняет задания в C:\ESEP\vault\old\tasks-1112\. Повторный запуск ничего не ломает.
# Запуск: Win+R → pwsh -NoProfile -ExecutionPolicy Bypass -File C:\ESEP\vault\fix-hidden-tasks.ps1
$ErrorActionPreference = 'Stop'
$vbs = 'C:\ESEP\vault\run-hidden.vbs'
if (-not (Test-Path $vbs)) { throw "нет $vbs" }
$bak = 'C:\ESEP\vault\old\tasks-1112'
New-Item -ItemType Directory -Force -Path $bak | Out-Null
$n = 0
foreach ($t in @(Get-ScheduledTask | Where-Object { ($_.Actions | ForEach-Object { [string]$_.Arguments }) -join ' ' -match 'ESEP' })) {
  $acts = @(); $changed = $false
  foreach ($a in $t.Actions) {
    $exe = [IO.Path]::GetFileName([string]$a.Execute).ToLowerInvariant()
    if ($exe -eq 'pwsh.exe' -or $exe -eq 'powershell.exe') {
      $args = (([string]$a.Arguments) -replace '-WindowStyle\s+Hidden', '' -replace '\s+', ' ').Trim()
      if ($args -match '"') { Write-Host "пропущено (кавычки в аргументах): $($t.TaskName)"; $acts += $a; continue }
      $acts += New-ScheduledTaskAction -Execute 'wscript.exe' -Argument ('//B //Nologo "' + $vbs + '" "' + $a.Execute + '" "' + $args + '"')
      $changed = $true
    } else { $acts += $a }
  }
  if ($changed) {
    $safe = ($t.TaskName -replace '[\\/:*?"<>|]', '_')
    Export-ScheduledTask -TaskName $t.TaskName -TaskPath $t.TaskPath | Out-File -Encoding utf8 (Join-Path $bak ($safe + '.xml'))
    Set-ScheduledTask -TaskName $t.TaskName -TaskPath $t.TaskPath -Action $acts | Out-Null
    Write-Host "без окна: $($t.TaskName)"; $n++
  }
}
Get-ScheduledTask | Where-Object { ($_.Actions | ForEach-Object { [string]$_.Execute }) -join ' ' -match 'pwsh|powershell' } | ForEach-Object { Write-Host "ещё с окном: $($_.TaskPath)$($_.TaskName) — $(($_.Actions | ForEach-Object { $_.Execute + ' ' + $_.Arguments }) -join '; ')" }
Write-Host "Готово, заданий переведено: $n. Копии прежних — $bak"
Read-Host 'Нажмите Enter, чтобы закрыть'
