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
    Running as a Windows Service
    ----------------------------
    To install Navidrome as a Windows service, use NSSM (Non-Sucking Service Manager)
    or the built-in sc.exe tool. Example with sc.exe:

        sc.exe create Navidrome binPath= "C:\Program Files\Navidrome\navidrome.exe"
        sc.exe config Navidrome start= auto
        sc.exe start Navidrome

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
#endregion Logging

#region Pushover Notifications
#endregion Pushover Notifications

#region Lock File
#endregion Lock File

#region Pre-Flight Checks
#endregion Pre-Flight Checks

#region Version Detection
#endregion Version Detection

#region Download & Verify
#endregion Download & Verify

#region Service Management
#endregion Service Management

#region Backup & Rollback
#endregion Backup & Rollback

#region Installation
#endregion Installation

#region Health Check
#endregion Health Check

#region Main
#endregion Main
