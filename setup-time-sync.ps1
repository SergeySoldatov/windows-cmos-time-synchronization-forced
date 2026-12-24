<#
.SYNOPSIS
    Настройка российских и мировых NTP-серверов и автосинхронизации времени в Windows.
.DESCRIPTION
    Реализует многоуровневую архитектуру обхода ограничений службы W32Time:
    1. Снимает лимиты сдвига фазы в реестре.
    2. Прописывает пул российских и мировых NTP-серверов.
    3. Создает задачу в Планировщике с HTTP-фоллбэком (получение даты из заголовка 
       веб-сервера перед запуском NTP) для стабильной работы при севшей батарейке CMOS.
.NOTES
    Vibe-coding solution. Запускать в PowerShell от имени администратора.
#>

$isAdmin = ([Security.Principal.WindowsPrincipal] [Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) {
    Write-Host "[ERROR] Run PowerShell as Administrator and try again!" -ForegroundColor Red
    Exit 1
}

Write-Host "=== Starting Windows Time Service configuration ===" -ForegroundColor Cyan

# 1. Set TimeZone (Moscow, UTC+3)
Write-Host "[1/5] Setting TimeZone (Russian Standard Time)..." -ForegroundColor Yellow
Set-TimeZone -Id "Russian Standard Time"

# 2. Disable phase correction limits in Registry
Write-Host "[2/5] Removing time jump limits in Registry..." -ForegroundColor Yellow
Set-ItemProperty -Path "HKLM:\SYSTEM\CurrentControlSet\Services\W32Time\Config" -Name "MaxPosPhaseCorrection" -Value 0xFFFFFFFF -Type DWord
Set-ItemProperty -Path "HKLM:\SYSTEM\CurrentControlSet\Services\W32Time\Config" -Name "MaxNegPhaseCorrection" -Value 0xFFFFFFFF -Type DWord
Set-ItemProperty -Path "HKLM:\SYSTEM\CurrentControlSet\Services\W32Time\TimeProviders\NtpClient" -Name "LargePhaseOffset" -Value 0xFFFFFFFF -Type DWord

# 3. Configure Russian and Global NTP servers (0x8 = client mode)
# Global domains are joined dynamically to prevent web-editor auto-linking corruption
Write-Host "[3/5] Configuring NTP servers list..." -ForegroundColor Yellow
$NtpServers = @(
    "ntp1.vniiftri.ru,0x8",
    "ntp2.vniiftri.ru,0x8",
    "time.yandex.ru,0x8",
    "0.ru.pool.ntp.org,0x8",
    "1.ru.pool.ntp.org,0x8",
    (@("time", "google", "com") -join ".") + ",0x8",
    (@("time", "cloudflare", "com") -join ".") + ",0x8",
    (@("time", "windows", "com") -join ".") + ",0x8"
) -join " "

w32tm /config /manualpeerlist:"$NtpServers" /syncfromflags:manual /reliable:YES /update | Out-Null

# 4. Enable and restart w32time service
Write-Host "[4/5] Restarting w32time service..." -ForegroundColor Yellow
Set-Service -Name w32time -StartupType Automatic
Restart-Service w32time

# 5. Create Scheduled Task to bypass dead CMOS battery on logon
Write-Host "[5/5] Creating ForceTimeSyncAtLogon scheduled task..." -ForegroundColor Yellow
$SyncScript = 'try { $d = (Invoke-WebRequest -Uri "http://ya.ru" -UseBasicParsing -Method Head -TimeoutSec 5).Headers.Date; if ($d) { Set-Date ([datetime]::Parse($d)) } } catch {}; w32tm /resync /force'

$Action    = New-ScheduledTaskAction -Execute "powershell.exe" -Argument "-NoProfile -WindowStyle Hidden -Command `"$SyncScript`""
$Trigger   = New-ScheduledTaskTrigger -AtLogOn
$Trigger.Delay = "PT15S"
$Principal = New-ScheduledTaskPrincipal -UserId "SYSTEM" -LogonType ServiceAccount -RunLevel Highest

Register-ScheduledTask -TaskName "ForceTimeSyncAtLogon" -Action $Action -Trigger $Trigger -Principal $Principal -Force | Out-Null

# Run task immediately and verify
Write-Host "Running initial time synchronization..." -ForegroundColor Cyan
Start-ScheduledTask -TaskName "ForceTimeSyncAtLogon"
Start-Sleep -Seconds 3

$Source = w32tm /query /source
Write-Host "`n[DONE] Configuration completed successfully!" -ForegroundColor Green
Write-Host "Current time source: $Source" -ForegroundColor White
Write-Host "Current system time: $(Get-Date -Format 'dd.MM.yyyy HH:mm:ss')" -ForegroundColor White
