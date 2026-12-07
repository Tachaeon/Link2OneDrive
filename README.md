# Link2OneDrive

Backs up user application data to OneDrive for Business and restores it when a user moves to a new computer.

**Version 2.1.0** — works on Windows PowerShell 5.1 and PowerShell 7.

## What is backed up

| Item (`-Skip` name) | Data |
|---|---|
| `Signatures` | Outlook signatures, including per-signature image folders |
| `StickyNotes` | Sticky Notes database (+ SQLite `-wal`/`-shm` sidecars) |
| `Chrome` | Bookmarks — Default **and every `Profile N`** |
| `Edge` | Bookmarks — Default **and every `Profile N`** |
| `Firefox` / `FirefoxStore` | `places.sqlite` / `favicons.sqlite` (+ `-wal`) of the `*.default-release` profile (classic / Microsoft Store install) |
| `QuickAccess` | Explorer Quick Access pins |
| `MappedDrives` | Persistent mapped drives (letter + UNC path; **no passwords**) |
| `Printers` | Connected network printers (UNC names) |

Everything goes to `$env:OneDriveCommercial\.DONOTDELETE` (hidden), with a `manifest.json` describing the last run.

## Scripts

| Script | Purpose |
|---|---|
| `Install-Link2OneDrive.ps1` | **Install/update** (elevated, idempotent, SYSTEM-safe). Deploys scripts to `C:\ProgramData\Scripts`, prepares the identity folder, registers the logon task. |
| `Create-Backup_v2.ps1` | The backup. Runs at logon (1 min delay). Supports `-Skip`, `-WhatIf`, `-OneDriveWaitSeconds`. |
| `Restore-Backup_v2.ps1` | **Manual, as the user, not elevated** on a new PC. Supports `-WhatIf`, `-StopApps`, `-Skip`, `-Force`. |
| `Force-Backup_v2.ps1` | Starts the scheduled task now. |
| `Link2OneDrive.Common.ps1` | Shared engine (logging, safe copy, item definitions). Must sit next to the scripts. |
| `Uninstall-Link2OneDrive.ps1` | Removes task + deployed scripts (never touches the OneDrive backup). |
| `Detect-Link2OneDrive.ps1` | Intune Win32 detection rule. |
| `Tests\Invoke-Tests.ps1` | Sandboxed end-to-end tests on 5.1 and 7 (86 assertions). |
| `archive\` | The original v1 scripts, kept for reference only. |

## How the identity (`.pc`) file works

`C:\ProgramData\Link2OneDrive\Identity\<COMPUTERNAME>.pc` marks the computer that **owns** the backup.

* **Has `.pc`** → backs up at every logon.
* **No `.pc`, no backup in OneDrive yet** (first machine ever) → the first backup run creates it, then backs up — but only once the OneDrive folder is at least 30 minutes old (`-NewOneDriveGraceMinutes`, `0` disables). On a brand-new PC the old backup may still be syncing down; taking ownership too early would overwrite it with this PC's empty data. During the grace period the run logs a warning, backs up nothing, and retries at the next logon.
* **No `.pc`, backup already exists** (new/replacement PC) → backup is **refused** so the existing one is not overwritten ("restore pending" in the log). Run `Restore-Backup_v2.ps1`.
* After a **clean** restore the `.pc` is written and this PC backs up from then on. It is *not* written after a partial restore (see below).

Setup deliberately does **not** create the `.pc` any more — doing so made a new PC look like the original and blocked the restore. The folder is writable by Authenticated Users (so a standard user can complete a restore); the script folder is admin-only, because the task runs that code as whoever logs on.
A v2.0 `.pc` in `C:\ProgramData\Scripts` is still honoured and migrated by setup.

## Restoring on a new PC

1. Sign in to OneDrive for Business and let it sync.
2. Launch Firefox once (if it should be restored) so its profile exists.
3. As the user (not elevated): `.\Restore-Backup_v2.ps1 -WhatIf` to preview, then `.\Restore-Backup_v2.ps1` (add `-StopApps` to let it close browsers).

Safety rules: a running Chrome/Edge/Firefox/Sticky Notes would overwrite restored data on exit, so that item is not restored (exit code 3) — close it and re-run. If anything is blocked or fails the `.pc` is **not** written, so the next logon cannot overwrite the good backup with this PC's incomplete data; fix the cause (or `-Skip` the failing item) and re-run. Quick Access pins show after Explorer restarts; mapped drives reconnect at next sign-in (credentials are never backed up).

## Intune / SCCM (Win32 app)

Package this folder (excluding `Tests\` and `archive\`) with `IntuneWinAppUtil.exe`, then:

| Field | Value |
|---|---|
| Install | `powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Install-Link2OneDrive.ps1` |
| Uninstall | `powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Uninstall-Link2OneDrive.ps1` |
| Install behaviour | System |
| Detection | Registry rule: key `HKLM\SOFTWARE\Link2OneDrive`, value `Version`, version comparison ≥ `2.1.0`, **"Associated with a 32-bit app on 64-bit clients" = No** — or the custom script `Detect-Link2OneDrive.ps1` (same check; bump `-MinimumVersion` when you ship a new version) |

The installer writes the marker `HKLM:\SOFTWARE\Link2OneDrive` (`Version`, `InstallPath`, `InstallDate`) as its last step; uninstall deletes it.

Install runs as SYSTEM with no user/OneDrive context, which is why the identity decision is made by the first user backup rather than at install.

## Logs & exit codes

Log: `%LOCALAPPDATA%\Link2OneDrive\link2onedrive.log` (rotates at 1 MB).
Backup: `0` ok or restore pending, `1` some items failed, `2` OneDrive unavailable. Restore: `0` done, `1` errors, `2` no OneDrive/backup, `3` blocked by running apps.

## Not backed up (on purpose)

Wi-Fi profiles (contain keys, need admin), saved passwords, browser extensions/settings, anything else. Chrome/Edge bookmarks only — sign-in sync covers the rest.

## Testing

```powershell
.\Tests\Invoke-Tests.ps1            # both engines
.\Tests\Invoke-Tests.ps1 -Engine PS51
```

Runs entirely inside a temp sandbox (fake `APPDATA`, `LOCALAPPDATA`, OneDrive, ProgramData and two fake PC names); mapped drives/printers are skipped there because they use the real HKCU.

## Changelog

### 2.1.0
* **Fix:** if `$env:OneDriveCommercial` was unset at logon the backup wrote to `C:\.DONOTDELETE`. Now waits (up to 5 min), falls back to the OneDrive registry key, and exits 2 if unavailable.
* **Fix:** setup wrote the `.pc` unconditionally, so on a new PC it blocked the restore. The first backup run now decides.
* **Fix:** a standard user could not write the `.pc` after a restore (ProgramData ACL). Identity moved to its own user-writable folder; script folder stays admin-only.
* **Fix:** setup copied `.\Create-Backup_v2.ps1` relative to the current directory; now uses the script's own folder.
* **Fix:** Firefox / Sticky Notes SQLite copies missed `-wal` files and could leave stale ones → inconsistent DB. Sidecars are now synced and stale ones removed.
* **Fix:** restore no longer overwrites a running browser's data (it would be clobbered on exit); partial restores no longer flip the machine to "backup mode".
* Locked files are read with shared access.
* **New:** Chrome named profiles, Quick Access pins, mapped drives, network printers; `-Skip`, `-WhatIf`, `-StopApps`, `-Force`; logging; `manifest.json`; task now has a 1-minute logon delay, 30-minute limit and no overlapping runs.
* **Fix:** Intune runs install commands in 32-bit PowerShell, which silently redirected the detection key to `WOW6432Node`, so a successful install was reported as "not detected" (0x87D1041C). The marker is now written and read through the 64-bit registry view.
* Detection is now registry-based (`HKLM:\SOFTWARE\Link2OneDrive\Version`, written by the installer) instead of parsing a deployed file.
* **Fix:** a new PC whose OneDrive had not yet synced the old backup could take ownership and overwrite it. Ownership is now deferred until the OneDrive folder is 30 minutes old (`-NewOneDriveGraceMinutes`).
* Install now starts the backup task immediately (`-NoStart` to skip).
* **Renamed:** `Create-ScheduleTask_v2.ps1` is now `Install-Link2OneDrive.ps1` (re-run it to update existing installs; the task and deployed files are unchanged).
* **New:** Uninstall + Intune detection scripts, sandboxed test suite. v1 scripts moved to `archive\`.

### 2.0
Rewrite with Edge profiles, Firefox Store support and Outlook signature subfolders.
