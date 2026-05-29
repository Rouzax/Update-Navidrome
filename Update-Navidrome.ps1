#Requires -RunAsAdministrator
#Requires -Version 5.1

[Diagnostics.CodeAnalysis.SuppressMessageAttribute(
    'PSReviewUnusedParameter', '',
    Justification = 'Parameters are used by nested functions via parent scope')]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute(
    'PSUseShouldProcessForStateChangingFunctions', '',
    Justification = 'Script is designed for unattended non-interactive execution')]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute(
    'PSUseSingularNouns', 'Test-PreFlightChecks',
    Justification = 'Name reflects that multiple checks are performed')]

<#
.SYNOPSIS
    Automatically updates Navidrome to the latest stable release.

.DESCRIPTION
    This script automates the process of updating Navidrome on Windows. It covers:

    - Downloading the latest portable ZIP release from GitHub (navidrome/navidrome)
    - Managing FFmpeg from BtbN/FFmpeg-Builds (download and update alongside Navidrome)
    - Creating backups before each update with configurable retention
    - Rolling back to the previous version automatically if the health check fails
    - Verifying service health after startup via a configurable HTTP endpoint
    - Sending Pushover notifications on success or failure
    - Writing structured log files with configurable retention

.PARAMETER InstallPath
    Directory where the Navidrome executable is installed.
    Default: ${env:ProgramFiles}\Navidrome

.PARAMETER DataFolder
    Directory where Navidrome stores its data and configuration.
    Default: ${env:ProgramData}\Navidrome

.PARAMETER ServiceName
    Name of the Windows service that runs Navidrome.
    Default: Navidrome

.PARAMETER LogDirectory
    Directory where update log files are written.
    Default: ${env:ProgramData}\Navidrome\UpdateLogs

.PARAMETER HealthCheckUrl
    HTTP endpoint used to verify Navidrome is running after an update.
    Default: http://localhost:4533/ping

.PARAMETER HealthCheckTimeoutSeconds
    Maximum number of seconds to wait for the health check to succeed.
    Must be between 30 and 600.
    Default: 120

.PARAMETER ServiceStopTimeoutSeconds
    Maximum number of seconds to wait for the service to stop cleanly.
    Must be between 10 and 300.
    Default: 60

.PARAMETER MaxBackups
    Maximum number of backups to retain. Older backups are pruned automatically.
    Must be between 1 and 20.
    Default: 3

.PARAMETER MaxLogFiles
    Maximum number of log files to retain. Older logs are pruned automatically.
    Must be between 1 and 100.
    Default: 30

.PARAMETER Force
    Skip the version comparison and perform the update even when the installed
    version matches the latest release.

.PARAMETER ForceFFmpeg
    Skip the FFmpeg version comparison and re-download FFmpeg even when it
    appears to be current.

.PARAMETER PushoverUserKey
    Pushover user key for sending notifications. Requires PushoverApiToken.

.PARAMETER PushoverApiToken
    Pushover API token (application token) for sending notifications.
    Requires PushoverUserKey.

.PARAMETER PushoverDevice
    Optional Pushover device name to target a specific device. When omitted,
    notifications are sent to all devices associated with the user key.

.EXAMPLE
    .\Update-Navidrome.ps1

    Runs the updater with all default settings. Updates Navidrome only if a
    newer version is available on GitHub.

.EXAMPLE
    .\Update-Navidrome.ps1 -Force -Verbose

    Forces an update regardless of the current version and prints verbose
    progress output to the console.

.NOTES
    Configuration File
    ------------------
    Create Config\config.json next to this script to set Pushover credentials
    and notification preferences. Command-line parameters override config values.
    See Config\config.example.json for the full format.

    Running as a Windows Service
    ----------------------------
    Use NSSM (Non-Sucking Service Manager) to register Navidrome as a service:

        nssm install Navidrome "C:\Program Files\Navidrome\navidrome.exe"
        nssm set Navidrome AppParameters '--configfile "C:\ProgramData\Navidrome\navidrome.ini"'
        nssm set Navidrome AppDirectory "C:\Program Files\Navidrome"
        nssm set Navidrome Start SERVICE_AUTO_START

    Task Scheduler
    --------------
    To run this script on a schedule via Task Scheduler, create a task with:
    - Program/script: pwsh.exe  (or powershell.exe for Windows PowerShell)
    - Arguments: -NonInteractive -ExecutionPolicy Bypass -File "C:\Scripts\Update-Navidrome.ps1"
    - Run with highest privileges: yes
    - Trigger: weekly or at your preferred interval
#>

[CmdletBinding()]
param (
    [ValidateNotNullOrEmpty()]
    [string]$InstallPath = "${env:ProgramFiles}\Navidrome",

    [ValidateNotNullOrEmpty()]
    [string]$DataFolder = "${env:ProgramData}\Navidrome",

    [ValidateNotNullOrEmpty()]
    [string]$ServiceName = 'Navidrome',

    [ValidateNotNullOrEmpty()]
    [string]$LogDirectory = "${env:ProgramData}\Navidrome\UpdateLogs",

    [ValidateNotNullOrEmpty()]
    [string]$HealthCheckUrl = 'http://localhost:4533/ping',

    [ValidateRange(30, 600)]
    [int]$HealthCheckTimeoutSeconds = 120,

    [ValidateRange(10, 300)]
    [int]$ServiceStopTimeoutSeconds = 60,

    [ValidateRange(1, 20)]
    [int]$MaxBackups = 3,

    [ValidateRange(1, 100)]
    [int]$MaxLogFiles = 30,

    [switch]$Force,

    [switch]$ForceFFmpeg,

    [string]$PushoverUserKey,

    [string]$PushoverApiToken,

    [string]$PushoverDevice
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

#region Configuration File

$Script:Notifications = @{
    'Success'  = @{ Priority = 0;  Sound = 'none'; Ttl = 0 }
    'Info'     = @{ Priority = -1; Sound = 'none'; Ttl = 0 }
    'Rollback' = @{ Priority = 1;  Sound = 'none'; Ttl = 0 }
    'Failed'   = @{ Priority = 1;  Sound = 'none'; Ttl = 0 }
}

$Script:OverriddenByConfig = [System.Collections.Generic.HashSet[string]]::new(
    [System.StringComparer]::OrdinalIgnoreCase)

$Script:ConfigPath = Join-Path $PSScriptRoot (Join-Path 'Config' 'config.json')

if (Test-Path $Script:ConfigPath) {
    try {
        $fileConfig = Get-Content $Script:ConfigPath -Raw | ConvertFrom-Json

        if ($fileConfig.Pushover) {
            if (-not $PSBoundParameters.ContainsKey('PushoverUserKey')  -and $fileConfig.Pushover.UserKey)  { $PushoverUserKey  = $fileConfig.Pushover.UserKey;  $null = $Script:OverriddenByConfig.Add('PushoverUserKey') }
            if (-not $PSBoundParameters.ContainsKey('PushoverApiToken') -and $fileConfig.Pushover.ApiToken) { $PushoverApiToken = $fileConfig.Pushover.ApiToken; $null = $Script:OverriddenByConfig.Add('PushoverApiToken') }
            if (-not $PSBoundParameters.ContainsKey('PushoverDevice')   -and $fileConfig.Pushover.Device)   { $PushoverDevice   = $fileConfig.Pushover.Device;   $null = $Script:OverriddenByConfig.Add('PushoverDevice') }

            if ($fileConfig.Pushover.Notifications) {
                foreach ($type in @('Success', 'Failed', 'Rollback', 'Info')) {
                    $notif = $fileConfig.Pushover.Notifications.$type
                    if ($notif) {
                        if ($null -ne $notif.Priority) { $Script:Notifications[$type].Priority = [int]$notif.Priority }
                        if ($notif.Sound)              { $Script:Notifications[$type].Sound    = $notif.Sound }
                        if ($null -ne $notif.Ttl)      { $Script:Notifications[$type].Ttl      = [int]$notif.Ttl }
                    }
                }
            }
        }

        if (-not $PSBoundParameters.ContainsKey('MaxBackups') -and $null -ne $fileConfig.MaxBackups) {
            $MaxBackups = [int]$fileConfig.MaxBackups
            $null = $Script:OverriddenByConfig.Add('MaxBackups')
        }
    }
    catch {
        Write-Warning "Failed to load config file $($Script:ConfigPath): $_"
    }
}

#endregion Configuration File

#region Navidrome INI Configuration

function Import-IniFile {
    param(
        [Parameter(Mandatory)]
        [string]$Path
    )

    if (-not (Test-Path $Path)) {
        return $null
    }

    $ini = @{}
    $currentSection = ''

    foreach ($line in (Get-Content $Path)) {
        $trimmed = $line.Trim()

        if (-not $trimmed -or $trimmed.StartsWith('#') -or $trimmed.StartsWith(';')) {
            continue
        }

        if ($trimmed -match '^\[(.+)\]$') {
            $currentSection = $Matches[1].Trim()
            if (-not $ini.ContainsKey($currentSection)) {
                $ini[$currentSection] = @{}
            }
            continue
        }

        if ($trimmed -match '^([^=]+?)\s*=\s*(.*)$') {
            $key   = $Matches[1].Trim()
            $value = $Matches[2].Trim()

            # Strip inline comments after the value (only outside quotes)
            if (-not (($value.StartsWith("'") -and $value.EndsWith("'")) -or
                      ($value.StartsWith('"') -and $value.EndsWith('"')))) {
                $value = ($value -split '\s+[;#]')[0].Trim()
            }

            # Strip surrounding quotes
            if (($value.StartsWith("'") -and $value.EndsWith("'")) -or
                ($value.StartsWith('"') -and $value.EndsWith('"'))) {
                $value = $value.Substring(1, $value.Length - 2)
            }

            if (-not $ini.ContainsKey($currentSection)) {
                $ini[$currentSection] = @{}
            }
            $ini[$currentSection][$key] = $value
        }
    }

    return $ini
}

$Script:NavidromeIniPath = $null
$Script:NavidromeIni     = $null
$Script:IniFFmpegPath    = $null

$iniCandidates = @(
    (Join-Path $DataFolder  'navidrome.ini')
    (Join-Path $InstallPath 'navidrome.ini')
)

foreach ($candidate in $iniCandidates) {
    if (Test-Path $candidate) {
        $Script:NavidromeIniPath = $candidate
        break
    }
}

if ($Script:NavidromeIniPath) {
    try {
        $Script:NavidromeIni = Import-IniFile -Path $Script:NavidromeIniPath
        if ($Script:NavidromeIni) {
            Write-Verbose "Loaded navidrome.ini from $($Script:NavidromeIniPath)"
        }
    }
    catch {
        Write-Warning "Failed to parse navidrome.ini at $($Script:NavidromeIniPath): $_"
    }
}

if ($Script:NavidromeIni -and $Script:NavidromeIni.ContainsKey('default')) {
    $iniDefault = $Script:NavidromeIni['default']

    # DataFolder
    if ($iniDefault.ContainsKey('DataFolder') -and
        -not $PSBoundParameters.ContainsKey('DataFolder') -and
        -not $Script:OverriddenByConfig.Contains('DataFolder')) {

        $iniDataFolder = $iniDefault['DataFolder']
        if ($iniDataFolder -and (Test-Path $iniDataFolder)) {
            Write-Verbose "Using DataFolder from navidrome.ini: $iniDataFolder"
            $DataFolder = $iniDataFolder
        }
        elseif ($iniDataFolder) {
            Write-Warning "DataFolder from navidrome.ini does not exist: $iniDataFolder"
        }
    }

    # HealthCheckUrl from Port + Address
    if (-not $PSBoundParameters.ContainsKey('HealthCheckUrl') -and
        -not $Script:OverriddenByConfig.Contains('HealthCheckUrl')) {

        $iniPort    = if ($iniDefault.ContainsKey('Port'))    { $iniDefault['Port'] }    else { $null }
        $iniAddress = if ($iniDefault.ContainsKey('Address')) { $iniDefault['Address'] } else { $null }

        if ($iniPort -or $iniAddress) {
            $healthHost = if ($iniAddress -and $iniAddress -ne '0.0.0.0') { $iniAddress } else { 'localhost' }
            $healthPort = if ($iniPort) { $iniPort } else { '4533' }
            $HealthCheckUrl = "http://${healthHost}:${healthPort}/ping"
            Write-Verbose "Constructed HealthCheckUrl from navidrome.ini: $HealthCheckUrl"
        }
    }

    # FFmpegPath (informational, used in pre-flight logging)
    if ($iniDefault.ContainsKey('FFmpegPath') -and $iniDefault['FFmpegPath']) {
        $Script:IniFFmpegPath = $iniDefault['FFmpegPath']
        Write-Verbose "FFmpegPath from navidrome.ini: $($Script:IniFFmpegPath)"
    }
}

#endregion Navidrome INI Configuration

#region Constants
$Script:GitHubApiUrl     = 'https://api.github.com/repos/navidrome/navidrome/releases/latest'
$Script:FFmpegReleasesUrl = 'https://api.github.com/repos/BtbN/FFmpeg-Builds/releases/tags/latest'
$Script:FFmpegZipName    = 'ffmpeg-master-latest-win64-gpl.zip'
$Script:FFmpegZipRootDir = 'ffmpeg-master-latest-win64-gpl'
$Script:BackupRoot       = Join-Path $DataFolder 'UpdateBackups'
$Script:LockFile         = Join-Path $DataFolder 'update.lock'
$Script:MinDiskSpaceGB   = 2
$Script:MinNavidromeSizeMB = 5
$Script:MinFFmpegSizeMB  = 50
$Script:UserAgent        = 'Navidrome-AutoUpdater/1.0 (PowerShell)'
#endregion Constants

enum ExitCode {
    Success           = 0
    AlreadyUpToDate   = 0
    ConcurrentRun     = 1
    PreFlightFailed   = 2
    DownloadFailed    = 3
    ChecksumFailed    = 4
    ServiceStopFailed = 5
    InstallFailed     = 6
    RollbackPerformed = 7
    HealthCheckFailed = 8
    UnhandledError    = 99
}

#region Logging
function Initialize-Logging {
    if (-not (Test-Path $LogDirectory)) {
        New-Item -Path $LogDirectory -ItemType Directory -Force | Out-Null
    }

    $timestamp = Get-Date -Format 'yyyyMMdd_HHmmss'
    $Script:LogFile = Join-Path $LogDirectory "NavidromeUpdate_$timestamp.log"

    Get-ChildItem -Path $LogDirectory -Filter '*.log' -File |
        Sort-Object LastWriteTime -Descending |
        Select-Object -Skip $MaxLogFiles |
        Remove-Item -Force -ErrorAction SilentlyContinue
}

function Write-UpdateLog {
    param(
        [Parameter(Mandatory)]
        [string]$Message,

        [ValidateSet('INFO', 'WARN', 'ERROR', 'SUCCESS')]
        [string]$Level = 'INFO'
    )

    $timestamp = Get-Date -Format 'yyyy-MM-dd HH:mm:ss.fff'
    $entry = "[$timestamp] [$Level] $Message"

    Add-Content -Path $Script:LogFile -Value $entry -Encoding UTF8

    switch ($Level) {
        'ERROR'   { Write-Error   $Message -ErrorAction Continue }
        'WARN'    { Write-Warning $Message }
        'SUCCESS' { Write-Information $entry -InformationAction Continue }
        default   { Write-Verbose $entry }
    }
}
#endregion Logging

#region Pushover Notifications
function Send-PushoverNotification {
    param(
        [Parameter(Mandatory)]
        [ValidateSet('Success', 'Rollback', 'Failed', 'Info')]
        [string]$Type,

        [Parameter(Mandatory)]
        [string]$Title,

        [Parameter(Mandatory)]
        [string]$Message,

        [string]$Url,
        [string]$UrlTitle
    )

    if (-not $PushoverUserKey -or -not $PushoverApiToken) {
        return
    }

    $notifSettings = $Script:Notifications[$Type]

    $body = @{
        token    = $PushoverApiToken
        user     = $PushoverUserKey
        title    = $Title
        message  = $Message
        html     = 1
        priority = $notifSettings.Priority
        sound    = $notifSettings.Sound
    }

    if ($notifSettings.Ttl -gt 0) {
        $body['ttl'] = $notifSettings.Ttl
    }

    if ($PushoverDevice) {
        $body['device'] = $PushoverDevice
    }

    if ($Url) {
        $body['url'] = $Url
        if ($UrlTitle) {
            $body['url_title'] = $UrlTitle
        }
    }

    try {
        $null = Invoke-RestMethod -Uri 'https://api.pushover.net/1/messages.json' `
            -Method Post -Body $body -TimeoutSec 15 -ErrorAction Stop
        Write-UpdateLog "Pushover notification sent: $Type" -Level INFO
    }
    catch {
        Write-UpdateLog "Pushover notification failed: $_" -Level WARN
    }
}
#endregion Pushover Notifications

#region Lock File
function Enter-UpdateLock {
    $lockDir = Split-Path $Script:LockFile -Parent
    if (-not (Test-Path $lockDir)) {
        New-Item -Path $lockDir -ItemType Directory -Force | Out-Null
    }

    if (Test-Path $Script:LockFile) {
        $lockContent = Get-Content $Script:LockFile -Raw -ErrorAction SilentlyContinue
        $lockAge = (Get-Date) - (Get-Item $Script:LockFile).LastWriteTime

        if ($lockAge.TotalMinutes -gt 30) {
            Write-UpdateLog "Removing stale lock file (age: $($lockAge.TotalMinutes.ToString('F0')) min, PID: $lockContent)" -Level WARN
            Remove-Item $Script:LockFile -Force
        }
        else {
            Write-UpdateLog "Another update is already running (lock age: $($lockAge.TotalMinutes.ToString('F1')) min, PID: $lockContent)" -Level ERROR
            return $false
        }
    }

    try {
        $stream = [System.IO.File]::Open($Script:LockFile, [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
        try {
            $writer = [System.IO.StreamWriter]::new($stream)
            $writer.Write($PID)
            $writer.Flush()
        }
        finally {
            if ($writer) { $writer.Dispose() }
            $stream.Dispose()
        }
        Write-UpdateLog "Acquired update lock (PID: $PID)"
        return $true
    }
    catch [System.IO.IOException] {
        Write-UpdateLog "Another update acquired the lock before us (race condition avoided)" -Level ERROR
        return $false
    }
}

function Exit-UpdateLock {
    if (Test-Path $Script:LockFile) {
        Remove-Item $Script:LockFile -Force -ErrorAction SilentlyContinue
        Write-UpdateLog 'Released update lock'
    }
}
#endregion Lock File

#region Pre-Flight Checks
function Test-PreFlightChecks {
    Write-UpdateLog '-- Pre-flight checks --'

    $service = Get-Service -Name $ServiceName -ErrorAction SilentlyContinue
    if (-not $service) {
        Write-UpdateLog "Service '$ServiceName' not found. Available Navidrome-like services: $(
            (Get-Service | Where-Object Name -like '*navidrome*').Name -join ', '
        )" -Level ERROR
        return $false
    }
    Write-UpdateLog "Service '$ServiceName' found (Status: $($service.Status))"

    if (-not (Test-Path $InstallPath)) {
        Write-UpdateLog "Install path not found: $InstallPath" -Level ERROR
        return $false
    }
    $navidromeExe = Join-Path $InstallPath 'navidrome.exe'
    if (-not (Test-Path $navidromeExe)) {
        Write-UpdateLog "navidrome.exe not found in $InstallPath" -Level ERROR
        return $false
    }
    Write-UpdateLog "Install path verified: $InstallPath"

    if (-not (Test-Path $DataFolder)) {
        Write-UpdateLog "Data folder not found: $DataFolder" -Level ERROR
        return $false
    }
    $dbPath = Join-Path $DataFolder 'navidrome.db'
    if (-not (Test-Path $dbPath)) {
        Write-UpdateLog "navidrome.db not found in $DataFolder" -Level ERROR
        return $false
    }
    Write-UpdateLog "Data folder verified: $DataFolder"

    if ($Script:NavidromeIniPath) {
        Write-UpdateLog "Navidrome configuration: $($Script:NavidromeIniPath)"
        if ($Script:IniFFmpegPath) {
            if (Test-Path $Script:IniFFmpegPath) {
                Write-UpdateLog "FFmpegPath from navidrome.ini: $($Script:IniFFmpegPath)"
            }
            else {
                Write-UpdateLog "FFmpegPath from navidrome.ini does not exist: $($Script:IniFFmpegPath)" -Level WARN
            }
        }
    }
    else {
        Write-UpdateLog 'No navidrome.ini found (checked DataFolder and InstallPath)'
    }

    $systemDrive = $env:SystemDrive
    $disk = Get-CimInstance -ClassName Win32_LogicalDisk -Filter "DeviceID='$systemDrive'" -ErrorAction SilentlyContinue
    if (-not $disk) {
        Write-UpdateLog "Could not query disk space for $systemDrive" -Level ERROR
        return $false
    }
    $freeSpaceGB = [math]::Round($disk.FreeSpace / 1GB, 2)
    if ($freeSpaceGB -lt $Script:MinDiskSpaceGB) {
        Write-UpdateLog "Insufficient disk space on ${systemDrive}: ${freeSpaceGB}GB free, need ${Script:MinDiskSpaceGB}GB" -Level ERROR
        return $false
    }
    Write-UpdateLog "Disk space OK: ${freeSpaceGB}GB free on $systemDrive"

    foreach ($hostname in @('api.github.com', 'github.com')) {
        try {
            $null = [System.Net.Dns]::GetHostAddresses($hostname)
            Write-UpdateLog "DNS resolution for $hostname OK"
        }
        catch {
            Write-UpdateLog "Cannot resolve $hostname -- no internet? Error: $_" -Level ERROR
            return $false
        }
    }

    return $true
}
#endregion Pre-Flight Checks

#region Version Detection
function Compare-SemanticVersion {
    param(
        [string]$Installed,
        [string]$Latest
    )

    $cleanPattern = '^v?(?<ver>\d+\.\d+\.\d+(\.\d+)?)'

    $instMatch   = [regex]::Match($Installed, $cleanPattern)
    $latestMatch = [regex]::Match($Latest, $cleanPattern)

    if (-not $instMatch.Success -or -not $latestMatch.Success) {
        Write-UpdateLog "Could not parse version numbers, falling back to string comparison (installed='$Installed', latest='$Latest')" -Level WARN
        return $Installed -ne $Latest
    }

    try {
        $instVer   = [version]$instMatch.Groups['ver'].Value
        $latestVer = [version]$latestMatch.Groups['ver'].Value
        return $latestVer -gt $instVer
    }
    catch {
        Write-UpdateLog "Version cast failed: $_ - falling back to string comparison" -Level WARN
        return $Installed -ne $Latest
    }
}

function Get-InstalledVersion {
    $exePath = Join-Path $InstallPath 'navidrome.exe'
    if (-not (Test-Path $exePath)) {
        Write-UpdateLog 'navidrome.exe not found, cannot determine installed version' -Level WARN
        return $null
    }

    try {
        $output = & $exePath --version 2>&1
        $versionLine = ($output | Out-String).Trim()
        Write-UpdateLog "navidrome --version output: $versionLine"

        if ($versionLine -match 'v?(\d+\.\d+\.\d+)') {
            $version = $Matches[1]
            Write-UpdateLog "Installed Navidrome version: $version"
            return $version
        }

        Write-UpdateLog "Could not parse version from output: $versionLine" -Level WARN
        return $null
    }
    catch {
        Write-UpdateLog "Failed to run navidrome.exe --version: $_" -Level WARN
        return $null
    }
}

function Get-LatestRelease {
    Write-UpdateLog 'Querying GitHub releases API (navidrome/navidrome)...'

    $headers = @{
        'Accept'     = 'application/vnd.github+json'
        'User-Agent' = $Script:UserAgent
    }

    $maxRetries = 3
    $release = $null

    for ($attempt = 1; $attempt -le $maxRetries; $attempt++) {
        try {
            $release = Invoke-RestMethod -Uri $Script:GitHubApiUrl -Headers $headers -TimeoutSec 30
            break
        }
        catch {
            $statusCode = if ($_.Exception.Response) { $_.Exception.Response.StatusCode.value__ } else { 'N/A' }
            Write-UpdateLog "GitHub API attempt $attempt/$maxRetries failed (HTTP $statusCode): $_" -Level WARN

            if ($attempt -lt $maxRetries) {
                $backoff = $attempt * 5
                Write-UpdateLog "Retrying in ${backoff}s..."
                Start-Sleep -Seconds $backoff
            }
        }
    }

    if (-not $release) {
        Write-UpdateLog 'Failed to query GitHub releases API after all retries' -Level ERROR
        return $null
    }

    $latestVersion = $release.tag_name -replace '^v', ''

    $zipAsset = $release.assets | Where-Object { $_.name -like '*windows_amd64.zip' } | Select-Object -First 1
    if (-not $zipAsset) {
        Write-UpdateLog "No windows_amd64.zip asset found in release $($release.tag_name)" -Level ERROR
        return $null
    }

    $checksumsAsset = $release.assets | Where-Object { $_.name -like '*checksums*' } | Select-Object -First 1
    $checksumsUrl = if ($checksumsAsset) { $checksumsAsset.browser_download_url } else { $null }

    if (-not $checksumsUrl) {
        Write-UpdateLog 'No checksums file found in release assets' -Level WARN
    }

    $result = [PSCustomObject]@{
        Version      = $latestVersion
        Tag          = $release.tag_name
        DownloadUrl  = $zipAsset.browser_download_url
        ZipName      = $zipAsset.name
        ChecksumsUrl = $checksumsUrl
        PublishedAt  = $release.published_at
    }

    Write-UpdateLog "Latest release: v$($result.Version) published $($result.PublishedAt)"
    Write-UpdateLog "Download URL: $($result.DownloadUrl)"

    return $result
}

function Get-InstalledFFmpegDate {
    $exePath = Join-Path $InstallPath 'ffmpeg.exe'
    if (-not (Test-Path $exePath)) {
        Write-UpdateLog 'ffmpeg.exe not found, cannot determine installed version' -Level WARN
        return $null
    }

    try {
        $output = & $exePath -version 2>&1 | Out-String

        if ($output -match '--extra-version=(\d{8})') {
            $buildDate = $Matches[1]
            Write-UpdateLog "Installed FFmpeg build date (from --extra-version): $buildDate"
            return $buildDate
        }

        if ($output -match 'ffmpeg version\s+\S+-(\d{8})') {
            $buildDate = $Matches[1]
            Write-UpdateLog "Installed FFmpeg build date (from version string): $buildDate"
            return $buildDate
        }

        Write-UpdateLog "Could not parse FFmpeg build date from output" -Level WARN
        return $null
    }
    catch {
        Write-UpdateLog "Failed to run ffmpeg.exe -version: $_" -Level WARN
        return $null
    }
}

function Get-LatestFFmpegRelease {
    Write-UpdateLog 'Querying GitHub releases API (BtbN/FFmpeg-Builds)...'

    $headers = @{
        'Accept'     = 'application/vnd.github+json'
        'User-Agent' = $Script:UserAgent
    }

    try {
        $release = Invoke-RestMethod -Uri $Script:FFmpegReleasesUrl -Headers $headers -TimeoutSec 30
    }
    catch {
        $statusCode = if ($_.Exception.Response) { $_.Exception.Response.StatusCode.value__ } else { 'N/A' }
        Write-UpdateLog "FFmpeg GitHub API failed (HTTP $statusCode): $_" -Level WARN
        return $null
    }

    $publishedDate = ([datetime]$release.published_at).ToString('yyyyMMdd')

    $downloadUrl = "https://github.com/BtbN/FFmpeg-Builds/releases/download/latest/$($Script:FFmpegZipName)"

    $result = [PSCustomObject]@{
        PublishedDate = $publishedDate
        DownloadUrl   = $downloadUrl
        ZipName       = $Script:FFmpegZipName
    }

    Write-UpdateLog "Latest FFmpeg build date: $publishedDate"
    Write-UpdateLog "Download URL: $($result.DownloadUrl)"

    return $result
}
#endregion Version Detection

#region Download & Verify
function Test-ZipHeader {
    param(
        [Parameter(Mandatory)]
        [string]$Path,

        [double]$MinSizeMB = 1
    )

    if (-not (Test-Path $Path)) {
        Write-UpdateLog "File not found: $Path" -Level ERROR
        return $false
    }

    $sizeMB = [math]::Round((Get-Item $Path).Length / 1MB, 1)
    if ($sizeMB -lt $MinSizeMB) {
        Write-UpdateLog "File is suspiciously small: ${sizeMB}MB (expected >${MinSizeMB}MB)" -Level ERROR
        return $false
    }

    try {
        $stream = [System.IO.File]::OpenRead($Path)
        try {
            $header = New-Object byte[] 4
            $bytesRead = $stream.Read($header, 0, 4)
            if ($bytesRead -lt 4 -or $header[0] -ne 0x50 -or $header[1] -ne 0x4B) {
                Write-UpdateLog 'File does not have a valid ZIP header (PK signature missing)' -Level ERROR
                return $false
            }
        }
        finally {
            $stream.Close()
            $stream.Dispose()
        }
    }
    catch {
        Write-UpdateLog "Could not validate ZIP header: $_" -Level WARN
        return $false
    }

    Write-UpdateLog "ZIP header validated, size: ${sizeMB}MB"
    return $true
}

function Invoke-DownloadWithRetry {
    param(
        [Parameter(Mandatory)]
        [string]$Url,

        [Parameter(Mandatory)]
        [string]$OutFile,

        [int]$MaxRetries = 3
    )

    for ($attempt = 1; $attempt -le $MaxRetries; $attempt++) {
        try {
            Write-UpdateLog "Download attempt $attempt/${MaxRetries}: $Url"
            $webRequestParams = @{
                Uri             = $Url
                OutFile         = $OutFile
                UseBasicParsing = $true
                TimeoutSec      = 300
                Headers         = @{ 'User-Agent' = $Script:UserAgent }
                ErrorAction     = 'Stop'
            }
            Invoke-WebRequest @webRequestParams
            return $true
        }
        catch {
            Write-UpdateLog "Download attempt $attempt/$MaxRetries failed: $_" -Level WARN

            if ($attempt -eq $MaxRetries) {
                Write-UpdateLog 'Falling back to BITS transfer...' -Level WARN
                try {
                    Start-BitsTransfer -Source $Url -Destination $OutFile -ErrorAction Stop
                    return $true
                }
                catch {
                    Write-UpdateLog "BITS transfer also failed: $_" -Level ERROR
                }
            }
            else {
                Start-Sleep -Seconds ($attempt * 5)
            }
        }
    }

    return $false
}

function Get-NavidromeZip {
    param(
        [Parameter(Mandatory)]
        [PSCustomObject]$Release
    )

    $tempDir = Join-Path $env:TEMP "NavidromeUpdate_$(Get-Date -Format 'yyyyMMddHHmmss')"
    New-Item -Path $tempDir -ItemType Directory -Force | Out-Null

    $zipPath = Join-Path $tempDir $Release.ZipName

    Write-UpdateLog "Downloading $($Release.ZipName) to $tempDir..."

    if (-not (Invoke-DownloadWithRetry -Url $Release.DownloadUrl -OutFile $zipPath)) {
        Write-UpdateLog 'All download attempts failed for Navidrome ZIP' -Level ERROR
        Remove-Item $tempDir -Recurse -Force -ErrorAction SilentlyContinue
        return $null
    }

    if (-not (Test-ZipHeader -Path $zipPath -MinSizeMB $Script:MinNavidromeSizeMB)) {
        Remove-Item $tempDir -Recurse -Force -ErrorAction SilentlyContinue
        return $null
    }

    if ($Release.ChecksumsUrl) {
        $checksumsPath = Join-Path $tempDir 'checksums.txt'
        Write-UpdateLog 'Downloading checksums file...'

        if (Invoke-DownloadWithRetry -Url $Release.ChecksumsUrl -OutFile $checksumsPath) {
            $checksumLines = Get-Content $checksumsPath
            $expectedLine = $checksumLines | Where-Object { $_ -like "*$($Release.ZipName)*" } | Select-Object -First 1

            if ($expectedLine) {
                $expectedHash = ($expectedLine -split '\s+')[0]
                $actualHash = (Get-FileHash -Path $zipPath -Algorithm SHA256).Hash

                if ($actualHash -ne $expectedHash) {
                    Write-UpdateLog "SHA256 MISMATCH: expected=$expectedHash actual=$actualHash" -Level ERROR
                    Remove-Item $tempDir -Recurse -Force -ErrorAction SilentlyContinue
                    return $null
                }
                Write-UpdateLog "SHA256 checksum verified: $actualHash"
            }
            else {
                Write-UpdateLog "Could not find checksum entry for $($Release.ZipName) in checksums file" -Level WARN
            }
        }
        else {
            Write-UpdateLog 'Could not download checksums file, skipping verification' -Level WARN
        }
    }
    else {
        Write-UpdateLog 'No checksums URL available, skipping SHA256 verification' -Level WARN
    }

    return [PSCustomObject]@{
        ZipPath = $zipPath
        TempDir = $tempDir
    }
}

function Get-FFmpegZip {
    param(
        [Parameter(Mandatory)]
        [PSCustomObject]$Release
    )

    $tempDir = Join-Path $env:TEMP "FFmpegUpdate_$(Get-Date -Format 'yyyyMMddHHmmss')"
    New-Item -Path $tempDir -ItemType Directory -Force | Out-Null

    $zipPath = Join-Path $tempDir $Release.ZipName

    Write-UpdateLog "Downloading $($Release.ZipName) to $tempDir..."

    if (-not (Invoke-DownloadWithRetry -Url $Release.DownloadUrl -OutFile $zipPath)) {
        Write-UpdateLog 'All download attempts failed for FFmpeg ZIP' -Level ERROR
        Remove-Item $tempDir -Recurse -Force -ErrorAction SilentlyContinue
        return $null
    }

    if (-not (Test-ZipHeader -Path $zipPath -MinSizeMB $Script:MinFFmpegSizeMB)) {
        Remove-Item $tempDir -Recurse -Force -ErrorAction SilentlyContinue
        return $null
    }

    return [PSCustomObject]@{
        ZipPath = $zipPath
        TempDir = $tempDir
    }
}
#endregion Download & Verify

#region Service Management
function Stop-NavidromeService {
    $service = Get-Service -Name $ServiceName -ErrorAction SilentlyContinue
    if (-not $service -or $service.Status -eq 'Stopped') {
        Write-UpdateLog 'Service is already stopped'
        return $true
    }

    Write-UpdateLog "Stopping service '$ServiceName' (current status: $($service.Status))..."

    try {
        Stop-Service -Name $ServiceName -Force -ErrorAction Stop
        $service.WaitForStatus('Stopped', [TimeSpan]::FromSeconds($ServiceStopTimeoutSeconds))
        Write-UpdateLog 'Service stopped gracefully' -Level SUCCESS
        return $true
    }
    catch {
        Write-UpdateLog "Graceful stop failed: $_" -Level WARN
    }

    Write-UpdateLog 'Attempting forceful process termination...' -Level WARN

    try {
        $escapedName = $ServiceName.Replace("'", "''")
        $serviceWmi = Get-CimInstance -ClassName Win32_Service -Filter "Name='$escapedName'" -ErrorAction Stop
        if ($serviceWmi.ProcessId -and $serviceWmi.ProcessId -ne 0) {
            $proc = Get-Process -Id $serviceWmi.ProcessId -ErrorAction SilentlyContinue
            if ($proc) {
                Write-UpdateLog "Killing process $($proc.Id) ($($proc.ProcessName))"
                $proc | Stop-Process -Force
                Start-Sleep -Seconds 3
            }
        }
    }
    catch {
        Write-UpdateLog "Could not kill via WMI PID lookup: $_" -Level WARN
    }

    Get-Process -Name 'navidrome*' -ErrorAction SilentlyContinue | ForEach-Object {
        Write-UpdateLog "Killing lingering process: $($_.ProcessName) (PID: $($_.Id))" -Level WARN
        $_ | Stop-Process -Force -ErrorAction SilentlyContinue
    }

    Start-Sleep -Seconds 2

    $service = Get-Service -Name $ServiceName -ErrorAction SilentlyContinue
    if ($service.Status -eq 'Stopped') {
        Write-UpdateLog 'Service stopped after forced termination' -Level SUCCESS
        return $true
    }

    Write-UpdateLog "CRITICAL: Service is still in state '$($service.Status)' after all stop attempts" -Level ERROR
    return $false
}

function Start-NavidromeService {
    Write-UpdateLog "Starting service '$ServiceName'..."

    $maxRetries = 3
    for ($attempt = 1; $attempt -le $maxRetries; $attempt++) {
        try {
            Start-Service -Name $ServiceName -ErrorAction Stop
            $svc = Get-Service -Name $ServiceName
            $svc.WaitForStatus('Running', [TimeSpan]::FromSeconds(30))
            Write-UpdateLog 'Service started successfully' -Level SUCCESS
            return $true
        }
        catch {
            Write-UpdateLog "Start attempt $attempt/$maxRetries failed: $_" -Level WARN
            if ($attempt -lt $maxRetries) {
                Start-Sleep -Seconds 5
            }
        }
    }

    Write-UpdateLog 'Failed to start service after all attempts' -Level ERROR
    return $false
}
#endregion Service Management

#region Backup & Rollback
function New-DatabaseBackup {
    param(
        [Parameter(Mandatory)]
        [string]$BackupDir
    )

    $dbBackupDir = Join-Path $BackupDir 'db'
    New-Item -Path $dbBackupDir -ItemType Directory -Force | Out-Null

    Write-UpdateLog "Backing up database to $dbBackupDir..."

    $dbFiles = @('navidrome.db', 'navidrome.db-wal', 'navidrome.db-shm')
    $copiedCount = 0

    foreach ($file in $dbFiles) {
        $sourcePath = Join-Path $DataFolder $file
        if (Test-Path $sourcePath) {
            try {
                Copy-Item -Path $sourcePath -Destination $dbBackupDir -Force -ErrorAction Stop
                $sizeMB = [math]::Round((Get-Item $sourcePath).Length / 1MB, 1)
                Write-UpdateLog "Backed up $file (${sizeMB}MB)"
                $copiedCount++
            }
            catch {
                Write-UpdateLog "Failed to backup ${file}: $_" -Level ERROR
                return $false
            }
        }
    }

    if ($copiedCount -eq 0) {
        Write-UpdateLog 'No database files found to backup' -Level ERROR
        return $false
    }

    Write-UpdateLog "Database backup complete ($copiedCount files)" -Level SUCCESS
    return $true
}

function New-InstallationBackup {
    if (-not (Test-Path $Script:BackupRoot)) {
        New-Item -Path $Script:BackupRoot -ItemType Directory -Force | Out-Null
    }

    $installedVersion = Get-InstalledVersion
    $versionLabel = if ($installedVersion) { $installedVersion } else { 'unknown' }
    $timestamp = Get-Date -Format 'yyyyMMdd_HHmmss'
    $backupDir = Join-Path $Script:BackupRoot "${versionLabel}_${timestamp}"

    Write-UpdateLog "Creating backup to $backupDir..."

    if (-not (New-DatabaseBackup -BackupDir $backupDir)) {
        Write-UpdateLog 'Database backup failed, aborting' -Level ERROR
        return $null
    }

    $installBackupDir = Join-Path $backupDir 'install'

    try {
        $robocopyLog = Join-Path $LogDirectory "robocopy_backup_$timestamp.log"
        $robocopyArgs = @(
            $InstallPath
            $installBackupDir
            '/MIR'
            '/R:2'
            '/W:1'
            '/NP'
            '/NDL'
            '/NFL'
            "/LOG+:$robocopyLog"
        )

        $null = & robocopy @robocopyArgs
        $robocopyExit = $LASTEXITCODE

        if ($robocopyExit -ge 8) {
            Write-UpdateLog "Robocopy backup failed with exit code $robocopyExit" -Level ERROR
            return $null
        }

        $backupSize = (Get-ChildItem $backupDir -Recurse -File | Measure-Object -Property Length -Sum).Sum
        Write-UpdateLog "Backup complete: $backupDir ($([math]::Round($backupSize / 1MB, 1)) MB)" -Level SUCCESS

        Get-ChildItem -Path $Script:BackupRoot -Directory |
            Sort-Object CreationTime -Descending |
            Select-Object -Skip $MaxBackups |
            ForEach-Object {
                Write-UpdateLog "Pruning old backup: $($_.Name)"
                Remove-Item $_.FullName -Recurse -Force -ErrorAction SilentlyContinue
            }

        return $backupDir
    }
    catch {
        Write-UpdateLog "Backup failed: $_" -Level ERROR
        return $null
    }
}

function Restore-FromBackup {
    param(
        [Parameter(Mandatory)]
        [string]$BackupDir
    )

    Write-UpdateLog "ROLLING BACK from backup: $BackupDir" -Level WARN

    $installBackupDir = Join-Path $BackupDir 'install'

    if (-not (Test-Path $installBackupDir)) {
        Write-UpdateLog "Install backup directory not found: $installBackupDir" -Level ERROR
        return $false
    }

    $null = Stop-NavidromeService

    try {
        $timestamp = Get-Date -Format 'yyyyMMdd_HHmmss'
        $robocopyLog = Join-Path $LogDirectory "robocopy_rollback_$timestamp.log"
        $robocopyArgs = @(
            $installBackupDir
            $InstallPath
            '/MIR'
            '/R:2'
            '/W:1'
            '/NP'
            '/NDL'
            '/NFL'
            "/LOG+:$robocopyLog"
        )

        $null = & robocopy @robocopyArgs
        $robocopyExit = $LASTEXITCODE

        if ($robocopyExit -ge 8) {
            Write-UpdateLog "Robocopy rollback failed with exit code $robocopyExit -- MANUAL INTERVENTION REQUIRED" -Level ERROR
            return $false
        }

        Write-UpdateLog 'Files restored from backup' -Level SUCCESS

        if (Start-NavidromeService) {
            Write-UpdateLog 'Rollback complete, service is running on previous version' -Level SUCCESS
            return $true
        }
        else {
            Write-UpdateLog 'Rollback restored files but service failed to start -- MANUAL INTERVENTION REQUIRED' -Level ERROR
            return $false
        }
    }
    catch {
        Write-UpdateLog "Rollback failed: $_ -- MANUAL INTERVENTION REQUIRED" -Level ERROR
        return $false
    }
}
#endregion Backup & Rollback

#region Installation
function Install-NavidromeUpdate {
    param(
        [Parameter(Mandatory)]
        [string]$ZipPath
    )

    Write-UpdateLog "Installing Navidrome update from $ZipPath..."

    $stagingDir = $null

    try {
        $stagingDir = Join-Path (Split-Path $ZipPath -Parent) 'navidrome_staging'
        New-Item -Path $stagingDir -ItemType Directory -Force | Out-Null

        Write-UpdateLog 'Extracting Navidrome ZIP to staging directory...'
        Expand-Archive -Path $ZipPath -DestinationPath $stagingDir -Force

        $navidromeExe = Get-ChildItem -Path $stagingDir -Filter 'navidrome.exe' -Recurse | Select-Object -First 1
        if (-not $navidromeExe) {
            Write-UpdateLog 'Extracted content does not contain navidrome.exe -- ZIP may be corrupt' -Level ERROR
            return $false
        }

        Write-UpdateLog "Found navidrome.exe at: $($navidromeExe.FullName)"
        Copy-Item -Path $navidromeExe.FullName -Destination $InstallPath -Force -ErrorAction Stop

        $installedExe = Join-Path $InstallPath 'navidrome.exe'
        if (-not (Test-Path $installedExe)) {
            Write-UpdateLog "Post-install verification failed: navidrome.exe not found in $InstallPath" -Level ERROR
            return $false
        }

        Write-UpdateLog 'Navidrome installation completed successfully' -Level SUCCESS
        return $true
    }
    catch {
        Write-UpdateLog "Navidrome installation failed: $_" -Level ERROR
        return $false
    }
    finally {
        if ($stagingDir -and (Test-Path $stagingDir)) {
            Remove-Item $stagingDir -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}

function Install-FFmpegUpdate {
    param(
        [Parameter(Mandatory)]
        [string]$ZipPath
    )

    Write-UpdateLog "Installing FFmpeg update from $ZipPath..."

    $stagingDir = $null

    try {
        $stagingDir = Join-Path (Split-Path $ZipPath -Parent) 'ffmpeg_staging'
        New-Item -Path $stagingDir -ItemType Directory -Force | Out-Null

        Write-UpdateLog 'Extracting FFmpeg ZIP to staging directory...'
        Expand-Archive -Path $ZipPath -DestinationPath $stagingDir -Force

        $binDir = Join-Path $stagingDir "$($Script:FFmpegZipRootDir)\bin"
        if (-not (Test-Path $binDir)) {
            $binDir = Get-ChildItem -Path $stagingDir -Filter 'bin' -Directory -Recurse | Select-Object -First 1
            if ($binDir) {
                $binDir = $binDir.FullName
            }
        }

        if (-not $binDir -or -not (Test-Path $binDir)) {
            Write-UpdateLog 'Could not find bin/ directory in extracted FFmpeg archive' -Level ERROR
            return $false
        }

        Write-UpdateLog "Found FFmpeg bin directory: $binDir"

        foreach ($binary in @('ffmpeg.exe', 'ffprobe.exe')) {
            $sourcePath = Join-Path $binDir $binary
            if (-not (Test-Path $sourcePath)) {
                Write-UpdateLog "$binary not found in $binDir" -Level ERROR
                return $false
            }
            Copy-Item -Path $sourcePath -Destination $InstallPath -Force -ErrorAction Stop
            Write-UpdateLog "Copied $binary to $InstallPath"
        }

        $ffmpegInstalled = (Test-Path (Join-Path $InstallPath 'ffmpeg.exe')) -and
                           (Test-Path (Join-Path $InstallPath 'ffprobe.exe'))
        if (-not $ffmpegInstalled) {
            Write-UpdateLog "Post-install verification failed: FFmpeg binaries not found in $InstallPath" -Level ERROR
            return $false
        }

        Write-UpdateLog 'FFmpeg installation completed successfully' -Level SUCCESS
        return $true
    }
    catch {
        Write-UpdateLog "FFmpeg installation failed: $_" -Level ERROR
        return $false
    }
    finally {
        if ($stagingDir -and (Test-Path $stagingDir)) {
            Remove-Item $stagingDir -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}
#endregion Installation

#region Health Check
function Test-NavidromeHealth {
    Write-UpdateLog "Performing health check against $HealthCheckUrl (timeout: ${HealthCheckTimeoutSeconds}s)..."

    $stopwatch = [System.Diagnostics.Stopwatch]::StartNew()
    $pollInterval = 5

    while ($stopwatch.Elapsed.TotalSeconds -lt $HealthCheckTimeoutSeconds) {
        try {
            $response = Invoke-WebRequest -Uri $HealthCheckUrl -UseBasicParsing -TimeoutSec 10 -ErrorAction Stop
            if ($response.StatusCode -eq 200) {
                Write-UpdateLog "Health check passed (HTTP 200) after $([math]::Round($stopwatch.Elapsed.TotalSeconds))s" -Level SUCCESS
                return $true
            }
            Write-UpdateLog "Health check returned HTTP $($response.StatusCode), retrying..." -Level WARN
        }
        catch {
            $elapsed = [math]::Round($stopwatch.Elapsed.TotalSeconds)
            Write-UpdateLog "Health check not ready (${elapsed}s elapsed): $($_.Exception.Message)" -Level WARN
        }

        Start-Sleep -Seconds $pollInterval
    }

    $service = Get-Service -Name $ServiceName -ErrorAction SilentlyContinue
    Write-UpdateLog "Health check FAILED after ${HealthCheckTimeoutSeconds}s. Service status: $($service.Status)" -Level ERROR
    return $false
}
#endregion Health Check

#region Main
function Invoke-NavidromeUpdate {
    Initialize-Logging

    $startTime = Get-Date
    Write-UpdateLog '======================================================'
    Write-UpdateLog "Navidrome Auto-Updater starting"
    Write-UpdateLog "Host: $env:COMPUTERNAME  User: $env:USERNAME  PID: $PID"
    Write-UpdateLog '======================================================'

    $exitCode      = [ExitCode]::Success
    $backupDir     = $null
    $navTempDir    = $null
    $ffmpegTempDir = $null

    try {
        # Step 1: Acquire lock
        if (-not (Enter-UpdateLock)) {
            $exitCode = [ExitCode]::ConcurrentRun
            return [int]$exitCode
        }

        # Step 2: Pre-flight checks
        if (-not (Test-PreFlightChecks)) {
            $exitCode = [ExitCode]::PreFlightFailed
            return [int]$exitCode
        }

        # Step 3: Navidrome version check
        Write-UpdateLog '-- Navidrome version check --'
        $installedVersion = Get-InstalledVersion
        $latestRelease    = Get-LatestRelease
        if (-not $latestRelease) {
            Write-UpdateLog 'Could not determine latest Navidrome release' -Level ERROR
            $exitCode = [ExitCode]::PreFlightFailed
            return [int]$exitCode
        }

        $updateNavidrome = $false
        if ($Force) {
            Write-UpdateLog "-Force specified, skipping version comparison"
            $updateNavidrome = $true
        }
        elseif (-not $installedVersion) {
            Write-UpdateLog 'No installed version detected, will update'
            $updateNavidrome = $true
        }
        elseif (Compare-SemanticVersion -Installed $installedVersion -Latest $latestRelease.Version) {
            Write-UpdateLog "Update available: $installedVersion -> $($latestRelease.Version)"
            $updateNavidrome = $true
        }
        else {
            Write-UpdateLog "Navidrome is already up to date (installed: $installedVersion, latest: $($latestRelease.Version))"
        }

        # Step 4: FFmpeg version check (only relevant when Navidrome is being updated, or -Force/-ForceFFmpeg)
        Write-UpdateLog '-- FFmpeg version check --'
        $updateFFmpeg = $false
        if ($updateNavidrome -or $Force -or $ForceFFmpeg) {
            $installedFFmpegDate = Get-InstalledFFmpegDate
            $latestFFmpegRelease = Get-LatestFFmpegRelease

            if ($latestFFmpegRelease) {
                if ($ForceFFmpeg) {
                    Write-UpdateLog "-ForceFFmpeg specified, skipping FFmpeg date comparison"
                    $updateFFmpeg = $true
                }
                elseif (-not $installedFFmpegDate) {
                    Write-UpdateLog 'No installed FFmpeg date detected, will update FFmpeg'
                    $updateFFmpeg = $true
                }
                elseif ([int]$latestFFmpegRelease.PublishedDate -gt [int]$installedFFmpegDate) {
                    Write-UpdateLog "FFmpeg update available: $installedFFmpegDate -> $($latestFFmpegRelease.PublishedDate)"
                    $updateFFmpeg = $true
                }
                else {
                    Write-UpdateLog "FFmpeg is already up to date (installed: $installedFFmpegDate, latest: $($latestFFmpegRelease.PublishedDate))"
                }
            }
            else {
                Write-UpdateLog 'Could not determine latest FFmpeg release, skipping FFmpeg update' -Level WARN
            }
        }

        # Step 5: Early exit if nothing to do
        if (-not $updateNavidrome -and -not $updateFFmpeg) {
            Write-UpdateLog 'Nothing to update. Exiting.'
            $exitCode = [ExitCode]::AlreadyUpToDate
            return [int]$exitCode
        }

        # Step 6: Download Navidrome ZIP
        $navDownload = $null
        if ($updateNavidrome) {
            Write-UpdateLog '-- Downloading Navidrome --'
            $navDownload = Get-NavidromeZip -Release $latestRelease
            if (-not $navDownload) {
                $exitCode = [ExitCode]::DownloadFailed
                return [int]$exitCode
            }
            $navTempDir = $navDownload.TempDir
        }

        # Step 7: Download FFmpeg ZIP (failure is non-fatal)
        $ffmpegDownload = $null
        if ($updateFFmpeg) {
            Write-UpdateLog '-- Downloading FFmpeg --'
            $ffmpegDownload = Get-FFmpegZip -Release $latestFFmpegRelease
            if (-not $ffmpegDownload) {
                Write-UpdateLog 'FFmpeg download failed, continuing without FFmpeg update' -Level WARN
                $updateFFmpeg = $false
            }
            else {
                $ffmpegTempDir = $ffmpegDownload.TempDir
            }
        }

        # Step 8: Stop service (before backup so the database is quiescent)
        Write-UpdateLog '-- Stopping Navidrome service --'
        if (-not (Stop-NavidromeService)) {
            $exitCode = [ExitCode]::ServiceStopFailed
            return [int]$exitCode
        }

        # Step 9: Wait for file handle release
        Write-UpdateLog 'Waiting 3 seconds for file handle release...'
        Start-Sleep -Seconds 3

        # Step 10: Backup (service is stopped, safe to copy database files)
        Write-UpdateLog '-- Creating backup --'
        $backupDir = New-InstallationBackup
        if (-not $backupDir) {
            Write-UpdateLog 'Backup failed, restarting service and aborting update' -Level ERROR
            $null = Start-NavidromeService
            $exitCode = [ExitCode]::PreFlightFailed
            return [int]$exitCode
        }

        # Step 11: Install Navidrome
        if ($updateNavidrome) {
            Write-UpdateLog '-- Installing Navidrome --'
            if (-not (Install-NavidromeUpdate -ZipPath $navDownload.ZipPath)) {
                Write-UpdateLog 'Navidrome installation failed, initiating rollback' -Level ERROR
                $null = Restore-FromBackup -BackupDir $backupDir
                $exitCode = [ExitCode]::RollbackPerformed
                return [int]$exitCode
            }
        }

        # Step 12: Install FFmpeg (non-fatal: warn and continue if it fails)
        if ($updateFFmpeg) {
            Write-UpdateLog '-- Installing FFmpeg --'
            if (-not (Install-FFmpegUpdate -ZipPath $ffmpegDownload.ZipPath)) {
                Write-UpdateLog 'FFmpeg installation failed, continuing with Navidrome update only' -Level WARN
                $updateFFmpeg = $false
            }
        }

        # Step 13: Start service
        Write-UpdateLog '-- Starting Navidrome service --'
        if (-not (Start-NavidromeService)) {
            Write-UpdateLog 'Service failed to start, initiating rollback' -Level ERROR
            $null = Restore-FromBackup -BackupDir $backupDir
            $exitCode = [ExitCode]::RollbackPerformed
            return [int]$exitCode
        }

        # Step 14: Health check
        Write-UpdateLog '-- Health check --'
        if (-not (Test-NavidromeHealth)) {
            Write-UpdateLog 'Health check failed, initiating rollback' -Level ERROR
            $null = Restore-FromBackup -BackupDir $backupDir
            $exitCode = [ExitCode]::RollbackPerformed
            return [int]$exitCode
        }

        # Step 15: Verify new version and build summary
        $newVersion = Get-InstalledVersion
        $duration   = [math]::Round(((Get-Date) - $startTime).TotalSeconds)

        $summaryParts = @()
        if ($updateNavidrome) {
            $from = if ($installedVersion) { $installedVersion } else { 'unknown' }
            $to = if ($newVersion) { $newVersion } else { $latestRelease.Version }
            $summaryParts += "Navidrome: $from -> $to"
        }
        if ($updateFFmpeg) {
            $fromDate = if ($installedFFmpegDate) { $installedFFmpegDate } else { 'unknown' }
            $summaryParts += "FFmpeg: $fromDate -> $($latestFFmpegRelease.PublishedDate)"
        }
        $summary = $summaryParts -join '; '

        Write-UpdateLog "Update complete. $summary. Duration: ${duration}s" -Level SUCCESS

        # Step 16: Success notification
        $notifMessage = $summary
        if ($duration) {
            $notifMessage += " (completed in ${duration}s)"
        }
        $releaseNotesUrl = "https://github.com/navidrome/navidrome/releases/tag/$($latestRelease.Tag)"

        Send-PushoverNotification `
            -Type    'Success' `
            -Title   "Navidrome updated on $env:COMPUTERNAME" `
            -Message $notifMessage `
            -Url     $releaseNotesUrl `
            -UrlTitle 'Release notes'

        $exitCode = [ExitCode]::Success
        return [int]$exitCode
    }
    catch {
        Write-UpdateLog "Unhandled exception: $_" -Level ERROR
        Write-UpdateLog "Stack trace: $($_.ScriptStackTrace)" -Level ERROR

        $exitCode = [ExitCode]::UnhandledError

        if ($backupDir -and (Test-Path $backupDir)) {
            Write-UpdateLog 'Attempting emergency rollback...' -Level WARN
            if (Restore-FromBackup -BackupDir $backupDir) {
                $exitCode = [ExitCode]::RollbackPerformed
            }
        }

        return [int]$exitCode
    }
    finally {
        # Clean up temp directories
        foreach ($tempDir in @($navTempDir, $ffmpegTempDir)) {
            if ($tempDir -and (Test-Path $tempDir)) {
                Remove-Item $tempDir -Recurse -Force -ErrorAction SilentlyContinue
                Write-UpdateLog "Removed temp directory: $tempDir"
            }
        }

        # Release lock
        Exit-UpdateLock

        # Send failure/rollback notification
        $codeInt = [int]$exitCode
        if ($codeInt -eq [int][ExitCode]::RollbackPerformed) {
            Send-PushoverNotification `
                -Type    'Rollback' `
                -Title   "Navidrome rollback performed on $env:COMPUTERNAME" `
                -Message "Update failed and was rolled back. Check logs for details."
        }
        elseif ($codeInt -ne [int][ExitCode]::Success -and $codeInt -ne [int][ExitCode]::AlreadyUpToDate) {
            Send-PushoverNotification `
                -Type    'Failed' `
                -Title   "Navidrome update failed on $env:COMPUTERNAME" `
                -Message "Update failed with exit code $codeInt. Check logs for details."
        }

        $duration = [math]::Round(((Get-Date) - $startTime).TotalSeconds)
        Write-UpdateLog "Exit code: $exitCode ($codeInt)"
        Write-UpdateLog '======================================================'
        Write-UpdateLog "Navidrome Auto-Updater finished (duration: ${duration}s)"
        Write-UpdateLog '======================================================'
    }
}
#endregion Main

$result = Invoke-NavidromeUpdate | Select-Object -Last 1
exit $result
