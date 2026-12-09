@echo off
chcp 65001 >nul
rem Сборка обработки «Подключение ESEP» (.epf) из исходника ops\1c\esep-connect и вшивка в помощник cabinet\esep-open-1c.js.
rem Запуск: двойной щелчок или из командной строки в папке репозитория. Окно Конфигуратора не открывается.
rem Все шаги — в build.ps1 рядом (PowerShell понимает русские пути). Подробности — ops\1c\README.md.
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0build.ps1" %*
echo.
pause
