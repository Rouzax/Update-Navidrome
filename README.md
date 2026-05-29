# Update-Navidrome

Automatic updater for [Navidrome](https://www.navidrome.org/) on Windows. Designed for unattended execution via Task Scheduler, the script downloads the latest portable ZIP from GitHub releases, verifies its integrity, backs up your current installation, and replaces the binaries with zero manual intervention. It also manages [FFmpeg](https://github.com/BtbN/FFmpeg-Builds) binaries alongside Navidrome, keeping both up to date in a single run.

## Features

- Automatic version detection via the GitHub releases API
- SHA256 checksum verification for Navidrome downloads
- FFmpeg and FFprobe binary management from BtbN/FFmpeg-Builds, updated alongside Navidrome
- Full installation backup before every update with automatic rollback on failure
- Database backup (`navidrome.db` and WAL files) as an additional safety net
- Graceful service management with escalation to forced process termination
- Post-update health check via the `/ping` endpoint
- Concurrent run protection via atomic lock file
- Pre-flight checks: service existence, install and data paths, disk space, and network connectivity
- Pushover notifications on success, failure, or rollback
- Comprehensive timestamped logging with automatic rotation

## Requirements

- Windows with PowerShell 5.1 or later
- Administrator privileges
- Navidrome installed as a Windows service using the portable ZIP (not the MSI installer -- see [Migration from MSI to ZIP](#migration-from-msi-to-zip))

## Migration from MSI to ZIP

If you installed Navidrome with the MSI installer, follow these steps to switch to the portable ZIP layout that the update script expects. Your music library and configuration are preserved throughout.

**Prerequisites:** [NSSM](https://nssm.cc/) (Non-Sucking Service Manager) installed and on your PATH or at a known location (e.g., `C:\Tools\nssm\nssm.exe`).

**1. Export your current config.**

Copy `C:\Program Files\Navidrome\navidrome.ini` to `C:\ProgramData\Navidrome\navidrome.ini`.

**2. Update the config.**

Edit `C:\ProgramData\Navidrome\navidrome.ini`:
- Verify `DataFolder` is set to `C:\ProgramData\Navidrome`
- Set `FFmpegPath` to `C:\Program Files\Navidrome\ffmpeg.exe`

**3. Stop the Navidrome service.**

```powershell
Stop-Service -Name Navidrome
```

**4. Uninstall the MSI.**

Use Add/Remove Programs, or run:

```powershell
msiexec /x {ProductCode} /quiet
```

This removes the service registration and the files in Program Files but preserves `C:\ProgramData\Navidrome` and your library data. Reboot after uninstalling to clear stale service entries.

**5. Recreate the install directory and place binaries.**

```powershell
New-Item -Path 'C:\Program Files\Navidrome' -ItemType Directory -Force
```

Download the latest Navidrome ZIP from [GitHub](https://github.com/navidrome/navidrome/releases) and extract `navidrome.exe` to `C:\Program Files\Navidrome\`.

Download the latest FFmpeg ZIP (`ffmpeg-master-latest-win64-gpl.zip`) from [BtbN/FFmpeg-Builds](https://github.com/BtbN/FFmpeg-Builds/releases/tag/latest) and extract `ffmpeg.exe` and `ffprobe.exe` from the `bin\` folder to `C:\Program Files\Navidrome\`.

**6. Register the service with NSSM.**

```powershell
nssm install Navidrome 'C:\Program Files\Navidrome\navidrome.exe'
nssm set Navidrome AppParameters '--configfile "C:\ProgramData\Navidrome\navidrome.ini"'
nssm set Navidrome AppDirectory 'C:\Program Files\Navidrome'
nssm set Navidrome Start SERVICE_AUTO_START
nssm set Navidrome Description 'Navidrome Music Server'
```

If Navidrome needs access to network shares (UNC paths), configure the service to run under a domain account that has access:

```powershell
nssm set Navidrome ObjectName 'DOMAIN\username' 'password'
```

**7. Start the service and verify.**

```powershell
Start-Service -Name Navidrome
Get-Service Navidrome
Invoke-WebRequest -Uri 'http://localhost:4533/ping' -UseBasicParsing
```

A `200 OK` response confirms Navidrome is running.

**8. Run the update script once to verify the setup.**

```powershell
.\Update-Navidrome.ps1 -Verbose
```

After migration, the update script handles all future updates.

## Quick Start

```powershell
.\Update-Navidrome.ps1
```

The script checks whether a newer Navidrome release is available on GitHub. If one is found, it downloads and verifies the ZIP, backs up the current installation, stops the service, installs the update, starts the service, and confirms the `/ping` endpoint responds. If anything goes wrong after the service is stopped, the script automatically restores the previous version from the backup.

The script automatically reads your `navidrome.ini` to discover settings like `DataFolder`, `Port`, and `FFmpegPath`. In most cases no parameters are needed at all.

## Automatic Settings Detection

The script looks for `navidrome.ini` in the data folder and install directory. When found, it reads the `[default]` section to auto-detect:

- **DataFolder** -- used for database backup location and lock file
- **Port** and **Address** -- used to construct the health check URL
- **FFmpegPath** -- validated during pre-flight checks

These values have the lowest priority. Command-line parameters and `Config\config.json` values always take precedence. If no `navidrome.ini` is found, the script falls back to its parameter defaults.

## Configuration File

Instead of passing parameters on every run, you can create a `Config\config.json` file next to the script. The script loads it automatically and uses the values as defaults. Command-line parameters always override config values.

Copy the included example to get started:

```powershell
Copy-Item .\Config\config.example.json .\Config\config.json
```

Then edit `Config\config.json` with your settings:

```json
{
    "Pushover": {
        "UserKey": "your-pushover-user-key",
        "ApiToken": "your-pushover-api-token",
        "Device": "",
        "Notifications": {
            "Success":  { "Priority": 0,  "Sound": "none", "Ttl": 0 },
            "Failed":   { "Priority": 1,  "Sound": "none", "Ttl": 0 },
            "Rollback": { "Priority": 1,  "Sound": "none", "Ttl": 0 },
            "Info":     { "Priority": -1, "Sound": "none", "Ttl": 0 }
        }
    },
    "MaxBackups": 3
}
```

Only include settings you want to change. The config file is ignored by git (via `.gitignore`) since it may contain secrets.

## Parameters

| Parameter | Default | Description |
|---|---|---|
| `-InstallPath` | `%ProgramFiles%\Navidrome` | Directory where `navidrome.exe` is installed. |
| `-DataFolder` | `%ProgramData%\Navidrome` | Directory where Navidrome stores data and configuration. |
| `-ServiceName` | `Navidrome` | Name of the Windows service that runs Navidrome. |
| `-LogDirectory` | `%ProgramData%\Navidrome\UpdateLogs` | Directory where update log files are written. |
| `-HealthCheckUrl` | `http://localhost:4533/ping` | HTTP endpoint used to verify Navidrome is healthy after an update. |
| `-HealthCheckTimeoutSeconds` | `120` | Maximum seconds to wait for the health check to succeed (30-600). |
| `-ServiceStopTimeoutSeconds` | `60` | Maximum seconds to wait for the service to stop cleanly (10-300). |
| `-MaxBackups` | `3` | Number of installation backups to retain; older ones are pruned automatically (1-20). |
| `-MaxLogFiles` | `30` | Number of log files to retain; older ones are pruned automatically (1-100). |
| `-Force` | _(switch)_ | Skip the version comparison and update even when the installed version matches the latest release. |
| `-ForceFFmpeg` | _(switch)_ | Skip the FFmpeg date comparison and re-download FFmpeg even when it appears current. |
| `-PushoverUserKey` | _(none)_ | Pushover user key for sending notifications. Requires `-PushoverApiToken`. |
| `-PushoverApiToken` | _(none)_ | Pushover API token for sending notifications. Requires `-PushoverUserKey`. |
| `-PushoverDevice` | _(none)_ | Optional Pushover device name. When omitted, notifications go to all devices on the account. |

## Examples

Check for updates and apply them:

```powershell
.\Update-Navidrome.ps1
```

Force a reinstall and print verbose progress:

```powershell
.\Update-Navidrome.ps1 -Force -Verbose
```

Use custom paths and send Pushover notifications:

```powershell
.\Update-Navidrome.ps1 `
    -InstallPath 'D:\Navidrome' `
    -PushoverUserKey 'uXXXXXXXXXXXXXXXXXXXX' `
    -PushoverApiToken 'aXXXXXXXXXXXXXXXXXXXX'
```

Force an FFmpeg update without touching Navidrome:

```powershell
.\Update-Navidrome.ps1 -ForceFFmpeg
```

## Task Scheduler Setup

Create a scheduled task to run the updater automatically. Use these settings:

- **Program/script:** `powershell.exe`
- **Arguments:** `-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "C:\Scripts\Update-Navidrome.ps1"`
- **Run with highest privileges:** yes
- **Trigger:** weekly, or at your preferred interval

The script exits with one of the following codes, which Task Scheduler can use for alerting or conditional logic:

| Code | Meaning |
|---|---|
| `0` | Success / already up to date |
| `1` | Another instance is already running |
| `2` | Pre-flight check failed |
| `3` | Download failed |
| `4` | Checksum verification failed |
| `5` | Service stop failed |
| `6` | Installation failed |
| `7` | Rollback was performed |
| `8` | Health check failed |
| `99` | Unhandled error |

## How It Works

```
Check for update (GitHub API)
        |
    Download Navidrome ZIP + verify SHA256
        |
    Download FFmpeg (if newer build available)
        |
    Backup database + installation
        |
    Stop Navidrome service (graceful -> forced kill)
        |
    Install updated binaries
        |
    Start service + health check (HTTP /ping)
        |
    Success -- or automatic rollback from backup
```

## File Locations

| What | Where |
|---|---|
| Installation backups | `C:\ProgramData\Navidrome\UpdateBackups\` |
| Update logs | `C:\ProgramData\Navidrome\UpdateLogs\` |
| Lock file | `C:\ProgramData\Navidrome\update.lock` |
| Database | `C:\ProgramData\Navidrome\navidrome.db` |
| Configuration | `C:\ProgramData\Navidrome\navidrome.ini` |

## License

[MIT](LICENSE)
