#Requires -Version 5.1
#Requires -RunAsAdministrator

<#
.SYNOPSIS
    Production-ready installer and fallback synchronizer for Windows Time (W32Time).
.DESCRIPTION
    1. Probes Russian and global NTP servers over UDP/123 before applying configuration.
    2. Backs up original TimeZone, W32Time service settings, and registry keys for rollback (-Uninstall).
    3. Removes phase correction limits (MaxPosPhaseCorrection, MaxNegPhaseCorrection, LargePhaseOffset).
    4. Configures ForceTimeSyncAtLogon scheduled task with multi-source plain-HTTP Date fallback
       (no HTTPS redirects) to recover from a dead CMOS battery before running w32tm /resync.
#>

[CmdletBinding(DefaultParameterSetName = 'Install')]
param(
    [Parameter(ParameterSetName = 'Install')]
    [switch]$Install,

    [Parameter(ParameterSetName = 'Uninstall', Mandatory)]
    [switch]$Uninstall,

    [Parameter(ParameterSetName = 'Sync', Mandatory)]
    [switch]$SyncOnly,

    [Parameter(ParameterSetName = 'Install')]
    [string]$TimeZone = 'Russian Standard Time',

    [Parameter(ParameterSetName = 'Install')]
    [string[]]$NtpServers = @(
        'ntp1.vniiftri.ru,0x8',
        'ntp2.vniiftri.ru,0x8',
        'time.yandex.ru,0x8',
        '0.ru.pool.ntp.org,0x8',
        '1.ru.pool.ntp.org,0x8',
        'time.google.com,0x8',
        'time.cloudflare.com,0x8',
        'time.windows.com,0x8'
    ),

    [Parameter(ParameterSetName = 'Install')]
    [Parameter(ParameterSetName = 'Sync')]
    [string[]]$HttpFallbackUrls = @(
        'http://ya.ru/',
        'http://vk.com/',
        'http://mail.ru/',
        'http://cp.cloudflare.com/generate_204'
    ),

    [Parameter(ParameterSetName = 'Install')]
    [ValidateRange(0, 1440)]
    [int]$SyncIntervalMinutes = 60,

    [string]$LogPath = (Join-Path $env:ProgramData 'TimeSync\time-sync.log')
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$StateDir         = Join-Path $env:ProgramData 'TimeSync'
$InstalledScript  = Join-Path $StateDir 'setup-time-sync.ps1'
$BackupFile       = Join-Path $StateDir 'registry-backup.json'
$ConfigFile       = Join-Path $StateDir 'config.json'
$TaskName         = 'ForceTimeSyncAtLogon'

$RegConfigPath    = 'HKLM:\SYSTEM\CurrentControlSet\Services\W32Time\Config'
$RegParamsPath    = 'HKLM:\SYSTEM\CurrentControlSet\Services\W32Time\Parameters'
$RegNtpClientPath = 'HKLM:\SYSTEM\CurrentControlSet\Services\W32Time\TimeProviders\NtpClient'

function Write-Log {
    param(
        [Parameter(Mandatory)][string]$Message,
        [ValidateSet('INFO', 'WARN', 'ERROR')][string]$Level = 'INFO'
    )

    $timestamp = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
    $line = "[$timestamp] [$Level] $Message"

    $logDir = Split-Path -Path $LogPath -Parent
    if ($logDir -and -not (Test-Path -LiteralPath $logDir)) {
        New-Item -Path $logDir -ItemType Directory -Force | Out-Null
    }

    if ((Test-Path -LiteralPath $LogPath) -and ((Get-Item -LiteralPath $LogPath).Length -gt 2MB)) {
        Move-Item -LiteralPath $LogPath -Destination "$LogPath.old" -Force -ErrorAction SilentlyContinue
    }

    Add-Content -LiteralPath $LogPath -Value $line -Encoding UTF8

    switch ($Level) {
        'WARN'  { Write-Warning $Message }
        'ERROR' { Write-Host $line -ForegroundColor Red }
        default { Write-Host $line }
    }
}

function Invoke-W32Tm {
    param([Parameter(Mandatory)][string[]]$Arguments)

    $output = & w32tm.exe @Arguments 2>&1
    $exitCode = $LASTEXITCODE
    $text = ($output | ForEach-Object { $_.ToString() }) -join ' '

    if ($exitCode -ne 0) {
        throw "w32tm.exe $($Arguments -join ' ') failed (exit code $exitCode): $text"
    }

    return $text.Trim()
}

function Test-NtpServer {
    param(
        [Parameter(Mandatory)][string]$HostName,
        [int]$TimeoutMs = 3000
    )

    try {
        $addresses = [System.Net.Dns]::GetHostAddresses($HostName)
        $ordered = @(
            $addresses | Where-Object { $_.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetwork }
            $addresses | Where-Object { $_.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetworkV6 }
        )

        foreach ($ip in $ordered) {
            $udp = $null
            try {
                $udp = New-Object System.Net.Sockets.UdpClient($ip.AddressFamily)
                $udp.Client.SendTimeout = $TimeoutMs
                $udp.Client.ReceiveTimeout = $TimeoutMs

                # 48-byte NTP v3 client packet: LI=0, VN=3, Mode=3 (0x1B)
                $packet = New-Object byte[] 48
                $packet[0] = 0x1B

                $remoteEp = New-Object System.Net.IPEndPoint($ip, 123)
                [void]$udp.Send($packet, $packet.Length, $remoteEp)

                $anyIp = if ($ip.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetworkV6) {
                    [System.Net.IPAddress]::IPv6Any
                } else {
                    [System.Net.IPAddress]::Any
                }
                $rxEp = New-Object System.Net.IPEndPoint($anyIp, 0)
                $response = $udp.Receive([ref]$rxEp)

                if ($null -ne $response -and $response.Length -ge 48) {
                    $mode = [int]($response[0] -band 0x07)
                    $stratum = [int]$response[1]
                    if ($mode -eq 4 -and $stratum -ge 1 -and $stratum -le 15) {
                        return $true
                    }
                }
            }
            catch {
                # Try next IP address for this host
            }
            finally {
                if ($null -ne $udp) {
                    $udp.Close()
                    $udp.Dispose()
                }
            }
        }
    }
    catch {
        Write-Log -Level WARN -Message "DNS/NTP probe error for '$HostName': $($_.Exception.Message)"
    }

    return $false
}

function Get-HttpUtcTime {
    param(
        [Parameter(Mandatory)][string]$Url,
        [int]$TimeoutMs = 5000
    )

    $request = [System.Net.HttpWebRequest]::Create($Url)
    $request.Method = 'HEAD'
    $request.AllowAutoRedirect = $false
    $request.Timeout = $TimeoutMs
    $request.ReadWriteTimeout = $TimeoutMs
    $request.UserAgent = 'Windows-TimeSync/1.0'

    $response = $null
    try {
        try {
            $response = $request.GetResponse()
        }
        catch [System.Net.WebException] {
            if ($null -ne $_.Exception.Response) {
                $response = $_.Exception.Response
            }
            else {
                throw
            }
        }

        $dateHeader = $response.Headers['Date']
        if ([string]::IsNullOrWhiteSpace($dateHeader)) {
            throw "Server '$Url' returned no Date header."
        }

        $dto = [DateTimeOffset]::Parse(
            $dateHeader,
            [System.Globalization.CultureInfo]::InvariantCulture,
            [System.Globalization.DateTimeStyles]::AssumeUniversal
        )
        return $dto.UtcDateTime
    }
    finally {
        if ($null -ne $response) {
            $response.Close()
        }
    }
}

function Sync-ClockViaHttp {
    param(
        [Parameter(Mandatory)][string[]]$Urls,
        [int]$MaxAttempts = 3,
        [int]$RetryDelaySec = 5,
        [int]$DriftThresholdSec = 30
    )

    for ($attempt = 1; $attempt -le $MaxAttempts; $attempt++) {
        foreach ($url in $Urls) {
            try {
                $httpUtc = Get-HttpUtcTime -Url $url
                $currentUtc = [DateTime]::UtcNow
                $drift = [Math]::Abs(($httpUtc - $currentUtc).TotalSeconds)

                Write-Log -Message ("HTTP Date from '$url': {0:yyyy-MM-dd HH:mm:ss} UTC (drift: {1:N1}s)" -f $httpUtc, $drift)

                if ($drift -gt $DriftThresholdSec) {
                    [System.TimeZoneInfo]::ClearCachedData()
                    $localTime = [System.TimeZoneInfo]::ConvertTimeFromUtc($httpUtc, [System.TimeZoneInfo]::Local)
                    Set-Date -Date $localTime | Out-Null
                    Write-Log -Message ("Applied HTTP clock correction -> {0:dd.MM.yyyy HH:mm:ss} (local)." -f $localTime)
                }
                else {
                    Write-Log -Message "Drift <= ${DriftThresholdSec}s; skipping coarse HTTP Set-Date."
                }
                return $true
            }
            catch {
                Write-Log -Level WARN -Message "HTTP fallback failed for '$url': $($_.Exception.Message)"
            }
        }

        if ($attempt -lt $MaxAttempts) {
            Write-Log -Level WARN -Message "All HTTP fallback sources failed (attempt $attempt/$MaxAttempts). Retrying in ${RetryDelaySec}s..."
            Start-Sleep -Seconds $RetryDelaySec
        }
    }

    return $false
}

function Get-RegValueBackup {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$Name
    )

    if (-not (Test-Path -LiteralPath $Path)) {
        return [ordered]@{ Path = $Path; Name = $Name; Exists = $false; Value = $null; Kind = $null }
    }

    $key = Get-Item -LiteralPath $Path
    $val = $key.GetValue($Name, $null, [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
    if ($null -eq $val) {
        return [ordered]@{ Path = $Path; Name = $Name; Exists = $false; Value = $null; Kind = $null }
    }

    return [ordered]@{
        Path   = $Path
        Name   = $Name
        Exists = $true
        Value  = $val
        Kind   = $key.GetValueKind($Name).ToString()
    }
}

function Set-RegValueTyped {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)]$Value,
        [Parameter(Mandatory)][ValidateSet('String', 'DWord', 'ExpandString')][string]$Kind
    )

    if (-not (Test-Path -LiteralPath $Path)) {
        New-Item -Path $Path -Force | Out-Null
    }

    if ($Kind -eq 'DWord') {
        $int32Val = [System.BitConverter]::ToInt32(
            [System.BitConverter]::GetBytes([uint32]([int64]$Value -band 0xFFFFFFFF)),
            0
        )
        Set-ItemProperty -LiteralPath $Path -Name $Name -Value $int32Val -Type DWord -Force
    }
    elseif ($Kind -eq 'ExpandString') {
        Set-ItemProperty -LiteralPath $Path -Name $Name -Value ([string]$Value) -Type ExpandString -Force
    }
    else {
        Set-ItemProperty -LiteralPath $Path -Name $Name -Value ([string]$Value) -Type String -Force
    }
}

function Backup-SystemState {
    if (Test-Path -LiteralPath $BackupFile) {
        Write-Log -Message "Existing backup found at '$BackupFile'; preserving original baseline."
        return
    }

    $svcCim = Get-CimInstance -ClassName Win32_Service -Filter "Name='w32time'"
    $startModeMap = @{ 'Auto' = 'Automatic'; 'Manual' = 'Manual'; 'Disabled' = 'Disabled' }
    $startType = if ($null -ne $svcCim -and $startModeMap.ContainsKey($svcCim.StartMode)) {
        $startModeMap[$svcCim.StartMode]
    } else {
        'Manual'
    }

    $backup = [ordered]@{
        CreatedAtUtc   = [DateTime]::UtcNow.ToString('o')
        TimeZoneId     = (Get-TimeZone).Id
        W32TimeStatus  = (Get-Service -Name 'w32time').Status.ToString()
        W32TimeStart   = $startType
        RegistryValues = @(
            (Get-RegValueBackup -Path $RegParamsPath    -Name 'NtpServer')
            (Get-RegValueBackup -Path $RegParamsPath    -Name 'Type')
            (Get-RegValueBackup -Path $RegConfigPath    -Name 'AnnounceFlags')
            (Get-RegValueBackup -Path $RegConfigPath    -Name 'MaxPosPhaseCorrection')
            (Get-RegValueBackup -Path $RegConfigPath    -Name 'MaxNegPhaseCorrection')
            (Get-RegValueBackup -Path $RegNtpClientPath -Name 'LargePhaseOffset')
            (Get-RegValueBackup -Path $RegNtpClientPath -Name 'Enabled')
        )
    }

    $backup | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $BackupFile -Encoding UTF8
    Write-Log -Message "Saved baseline backup to '$BackupFile'."
}

function Restore-SystemState {
    if (-not (Test-Path -LiteralPath $BackupFile)) {
        Write-Log -Level WARN -Message "Backup file '$BackupFile' not found. Restoring Windows defaults."
        $isDomain = (Get-CimInstance -ClassName Win32_ComputerSystem).PartOfDomain
        $defaultType = if ($isDomain) { 'NT5DS' } else { 'NTP' }

        Set-RegValueTyped -Path $RegParamsPath    -Name 'NtpServer'             -Value 'time.windows.com,0x9' -Kind 'String'
        Set-RegValueTyped -Path $RegParamsPath    -Name 'Type'                  -Value $defaultType          -Kind 'String'
        Set-RegValueTyped -Path $RegConfigPath    -Name 'AnnounceFlags'         -Value 10                    -Kind 'DWord'
        Set-RegValueTyped -Path $RegConfigPath    -Name 'MaxPosPhaseCorrection' -Value 54000                 -Kind 'DWord'
        Set-RegValueTyped -Path $RegConfigPath    -Name 'MaxNegPhaseCorrection' -Value 54000                 -Kind 'DWord'
        Set-RegValueTyped -Path $RegNtpClientPath -Name 'LargePhaseOffset'      -Value 50000000              -Kind 'DWord'

        if ((Get-Service -Name 'w32time').Status -eq 'Running') {
            [void](Invoke-W32Tm -Arguments @('/config', '/update'))
        }
        return
    }

    $backup = Get-Content -LiteralPath $BackupFile -Raw -Encoding UTF8 | ConvertFrom-Json

    if ($backup.TimeZoneId -and ((Get-TimeZone).Id -ne $backup.TimeZoneId)) {
        Set-TimeZone -Id $backup.TimeZoneId
        [System.TimeZoneInfo]::ClearCachedData()
        Write-Log -Message "Restored TimeZone to '$($backup.TimeZoneId)'."
    }

    foreach ($entry in $backup.RegistryValues) {
        if ($entry.Exists) {
            Set-RegValueTyped -Path $entry.Path -Name $entry.Name -Value $entry.Value -Kind $entry.Kind
        }
        else {
            if (Test-Path -LiteralPath $entry.Path) {
                Remove-ItemProperty -LiteralPath $entry.Path -Name $entry.Name -ErrorAction SilentlyContinue
            }
        }
    }
    Write-Log -Message 'Restored W32Time registry values.'

    if ($backup.W32TimeStart) {
        Set-Service -Name 'w32time' -StartupType $backup.W32TimeStart
    }

    $svc = Get-Service -Name 'w32time'
    if ($backup.W32TimeStatus -eq 'Running') {
        if ($svc.Status -ne 'Running') {
            Start-Service -Name 'w32time'
        }
        [void](Invoke-W32Tm -Arguments @('/config', '/update'))
        Restart-Service -Name 'w32time' -Force
    }
    elseif ($svc.Status -eq 'Running') {
        Stop-Service -Name 'w32time' -Force
    }

    Write-Log -Message 'Restored W32Time service state.'
}

function Invoke-SyncRoutine {
    param([Parameter(Mandatory)][string[]]$Urls)

    Write-Log -Message 'Starting time synchronization routine...'

    $httpOk = Sync-ClockViaHttp -Urls $Urls
    if (-not $httpOk) {
        Write-Log -Level WARN -Message 'All HTTP fallback endpoints failed; attempting direct NTP sync.'
    }

    $svc = Get-Service -Name 'w32time'
    if ($svc.Status -ne 'Running') {
        Start-Service -Name 'w32time'
        Start-Sleep -Seconds 2
        Write-Log -Message 'Started W32Time service.'
    }

    $resyncOut = $null
    try {
        $resyncOut = Invoke-W32Tm -Arguments @('/resync', '/force')
    }
    catch {
        Write-Log -Level WARN -Message "Initial w32tm /resync failed ($($_.Exception.Message)); retrying in 3s..."
        Start-Sleep -Seconds 3
        $resyncOut = Invoke-W32Tm -Arguments @('/resync', '/force')
    }

    $source = try { Invoke-W32Tm -Arguments @('/query', '/source') } catch { 'Unknown' }
    Write-Log -Message "Sync finished ($resyncOut). Source: $source. Time: $(Get-Date -Format 'dd.MM.yyyy HH:mm:ss')"
}

function Install-TimeSync {
    if (-not (Test-Path -LiteralPath $StateDir)) {
        New-Item -Path $StateDir -ItemType Directory -Force | Out-Null
    }

    if (-not [string]::IsNullOrWhiteSpace($TimeZone)) {
        try {
            [void][System.TimeZoneInfo]::FindSystemTimeZoneById($TimeZone)
        }
        catch {
            throw "Invalid TimeZone ID '$TimeZone'. Run 'Get-TimeZone -ListAvailable' to see valid IDs."
        }
    }

    Write-Log -Message 'Probing NTP servers over UDP/123...'
    $reachablePeers = @()
    foreach ($entry in $NtpServers) {
        $parts = $entry -split ',', 2
        $hostName = $parts[0].Trim()
        $flag = if ($parts.Count -eq 2 -and -not [string]::IsNullOrWhiteSpace($parts[1])) {
            $parts[1].Trim()
        } else {
            '0x8'
        }

        if (Test-NtpServer -HostName $hostName) {
            Write-Log -Message "NTP reachable: $hostName ($flag)"
            $reachablePeers += "$hostName,$flag"
        }
        else {
            Write-Log -Level WARN -Message "NTP unreachable (excluded): $hostName"
        }
    }

    if ($reachablePeers.Count -eq 0) {
        throw 'No NTP servers responded on UDP/123. Installation aborted with no changes made.'
    }

    Backup-SystemState

    try {
        $currentPath = $PSCommandPath
        if (-not [string]::IsNullOrWhiteSpace($currentPath) -and ($currentPath -ne $InstalledScript)) {
            Copy-Item -LiteralPath $currentPath -Destination $InstalledScript -Force
            Unblock-File -LiteralPath $InstalledScript -ErrorAction SilentlyContinue
            Write-Log -Message "Installed script copy to '$InstalledScript'."
        }

        $config = [ordered]@{
            HttpFallbackUrls = $HttpFallbackUrls
            NtpServers       = $reachablePeers
        }
        $config | ConvertTo-Json -Depth 3 | Set-Content -LiteralPath $ConfigFile -Encoding UTF8

        if (-not [string]::IsNullOrWhiteSpace($TimeZone) -and ((Get-TimeZone).Id -ne $TimeZone)) {
            Set-TimeZone -Id $TimeZone
            [System.TimeZoneInfo]::ClearCachedData()
            Write-Log -Message "TimeZone set to '$TimeZone'."
        }

        Set-RegValueTyped -Path $RegConfigPath    -Name 'MaxPosPhaseCorrection' -Value 0xFFFFFFFF -Kind 'DWord'
        Set-RegValueTyped -Path $RegConfigPath    -Name 'MaxNegPhaseCorrection' -Value 0xFFFFFFFF -Kind 'DWord'
        Set-RegValueTyped -Path $RegNtpClientPath -Name 'LargePhaseOffset'      -Value 0xFFFFFFFF -Kind 'DWord'
        Set-RegValueTyped -Path $RegNtpClientPath -Name 'Enabled'               -Value 1          -Kind 'DWord'

        Set-Service -Name 'w32time' -StartupType Automatic
        if ((Get-Service -Name 'w32time').Status -ne 'Running') {
            Start-Service -Name 'w32time'
        }

        $peerList = $reachablePeers -join ' '
        [void](Invoke-W32Tm -Arguments @('/config', "/manualpeerlist:$peerList", '/syncfromflags:manual', '/reliable:YES', '/update'))
        Restart-Service -Name 'w32time' -Force
        Start-Sleep -Seconds 2
        Write-Log -Message "Configured W32Time peers: $peerList"

        # Run initial sync before registering periodic trigger so Get-Date reflects real time
        Invoke-SyncRoutine -Urls $HttpFallbackUrls

        $action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument (
            "-NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$InstalledScript`" -SyncOnly"
        )

        $startupTrigger = New-ScheduledTaskTrigger -AtStartup -RandomDelay (New-TimeSpan -Seconds 15)
        $logonTrigger   = New-ScheduledTaskTrigger -AtLogOn
        $logonTrigger.Delay = 'PT15S'

        $triggers = @($startupTrigger, $logonTrigger)
        if ($SyncIntervalMinutes -gt 0) {
            $interval = New-TimeSpan -Minutes $SyncIntervalMinutes
            try {
                $periodicTrigger = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes($SyncIntervalMinutes) -RepetitionInterval $interval
            }
            catch {
                $periodicTrigger = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes($SyncIntervalMinutes) -RepetitionInterval $interval -RepetitionDuration (New-TimeSpan -Days 9999)
            }
            $triggers += $periodicTrigger
        }

        $settings = New-ScheduledTaskSettingsSet `
            -AllowStartIfOnBatteries `
            -DontStopIfGoingOnBatteries `
            -StartWhenAvailable `
            -ExecutionTimeLimit (New-TimeSpan -Minutes 5) `
            -MultipleInstances IgnoreNew

        $principal = New-ScheduledTaskPrincipal -UserId 'NT AUTHORITY\SYSTEM' -LogonType ServiceAccount -RunLevel Highest

        Register-ScheduledTask `
            -TaskName $TaskName `
            -Action $action `
            -Trigger $triggers `
            -Settings $settings `
            -Principal $principal `
            -Description 'Synchronizes system clock via multi-source HTTP Date fallback (dead CMOS bypass) and W32Time NTP.' `
            -Force | Out-Null

        Write-Log -Message "Registered Scheduled Task '$TaskName'."
        Write-Log -Message 'Installation and initial sync completed successfully.'
    }
    catch {
        Write-Log -Level ERROR -Message "Installation failed: $($_.Exception.Message). Rolling back transaction..."
        try {
            Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction SilentlyContinue
            Restore-SystemState
            Remove-Item -LiteralPath $BackupFile, $ConfigFile -Force -ErrorAction SilentlyContinue
        }
        catch {
            Write-Log -Level ERROR -Message "Rollback failed: $($_.Exception.Message)"
        }
        throw
    }
}

function Uninstall-TimeSync {
    Write-Log -Message "Starting uninstallation of '$TaskName'..."

    $existingTask = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    if ($null -ne $existingTask) {
        Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
        Write-Log -Message "Removed Scheduled Task '$TaskName'."
    }
    else {
        Write-Log -Message "Scheduled Task '$TaskName' was not found."
    }

    Restore-SystemState

    Remove-Item -LiteralPath $BackupFile, $ConfigFile -Force -ErrorAction SilentlyContinue
    if (Test-Path -LiteralPath $InstalledScript) {
        Remove-Item -LiteralPath $InstalledScript -Force -ErrorAction SilentlyContinue
    }

    Write-Log -Message 'Uninstallation complete. System time settings restored.'
}

try {
    if ($Uninstall) {
        Uninstall-TimeSync
    }
    elseif ($SyncOnly) {
        $urls = $HttpFallbackUrls
        if (-not $PSBoundParameters.ContainsKey('HttpFallbackUrls') -and (Test-Path -LiteralPath $ConfigFile)) {
            $savedConfig = Get-Content -LiteralPath $ConfigFile -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($savedConfig.HttpFallbackUrls) {
                $urls = @($savedConfig.HttpFallbackUrls)
            }
        }
        Invoke-SyncRoutine -Urls $urls
    }
    else {
        $null = $Install
        Install-TimeSync
    }
}
catch {
    Write-Log -Level ERROR -Message "Fatal error: $($_.Exception.Message)"
    exit 1
}
