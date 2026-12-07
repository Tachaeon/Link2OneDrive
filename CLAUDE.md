# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Project Purpose

Link2OneDrive is a PowerShell utility (5.1 **and** 7 compatible) that backs up user application data to OneDrive for Business and restores it when a user moves to a new computer. See README.md for the item list, changelog and Intune packaging.

## Layout

| File | Role |
|---|---|
| `Link2OneDrive.Common.ps1` | **All logic**: logging, OneDrive discovery, identity, safe copy, and the item engine (`Invoke-L2OBackup` / `Invoke-L2ORestore`). Holds `$script:L2OVersion`. |
| `Create-Backup_v2.ps1` | Thin wrapper: guard → `Invoke-L2OBackup` → manifest. Deployed to `C:\ProgramData\Scripts` with Common. |
| `Restore-Backup_v2.ps1` | Thin wrapper: guard → `Invoke-L2ORestore` → write identity only on clean success. |
| `Install-Link2OneDrive.ps1` | Installer (idempotent, SYSTEM-safe). |
| `Uninstall-Link2OneDrive.ps1`, `Detect-Link2OneDrive.ps1` | Intune uninstall / detection. |
| `Force-Backup_v2.ps1` | Starts the scheduled task. |
| `Tests\Invoke-Tests.ps1` | Sandboxed e2e tests, both engines. |
| `archive\` | v1 scripts, reference only. |

## Workflow

* **Run the tests after any change:** `.\Tests\Invoke-Tests.ps1` (must be 0 failed on both engines). Tests use env overrides (`LINK2ONEDRIVE_PROGRAMDATA`, `LINK2ONEDRIVE_NO_PROCESS_CHECK`, fake `APPDATA`/`LOCALAPPDATA`/`OneDriveCommercial`/`COMPUTERNAME`) and never touch the real machine. Don't use `-StopApps` in tests (it would kill real browsers). Mapped drives/printers read the real HKCU, so tests `-Skip` them.
* **Releasing:** bump `$script:L2OVersion` in Common (the installer writes it to `HKLM:\SOFTWARE\Link2OneDrive\Version`, which detection reads), the default `-MinimumVersion` in `Detect-Link2OneDrive.ps1`, the README version + Intune registry rule + changelog. Re-run `Install-Link2OneDrive.ps1` on machines (or let Intune detection trigger it) to redeploy.
* Adding a backed-up item: add a block to **both** `Invoke-L2OBackup` and `Invoke-L2ORestore`, add the name to the `-Skip` `ValidateSet` in **both** scripts, document it in README, add test seeds/assertions.
* Never use `ForEach-Object Name` (property shorthand) — under `-WhatIf` it returns nothing. Use `ForEach-Object { $_.Name }`.
* **Intune runs install commands in 32-bit PowerShell** (the IME is x86): `HKLM:\SOFTWARE\...` is redirected to `WOW6432Node` there. Always use `Open-L2OHklm64` (Registry64 view) for the detection marker in install, uninstall and detect — never `HKLM:\` paths.
* PowerShell variables are case-insensitive: `$R` and `$r` are the same variable (bit the test script once).
* `-File` mode passes `-Skip A,B` as one string; use `-Command` (as the tests do) or an interactive shell for arrays.

## Architecture

### Identity (`.pc`) mechanism

`C:\ProgramData\Link2OneDrive\Identity\<COMPUTERNAME>.pc` (Authenticated Users: Modify) marks the machine that owns the backup. The legacy v2.0 location `C:\ProgramData\Scripts\<COMPUTERNAME>.pc` is still honoured by `Test-L2OIdentity`.

* **Backup**: has `.pc` → back up. No `.pc` and no existing backup → create `.pc` (first machine) **only if the OneDrive folder's CreationTime is ≥ `-NewOneDriveGraceMinutes` (30) old**; otherwise log and exit 0 (a backup from the previous PC may still be syncing, and claiming ownership would overwrite it). Tests pass `-NewOneDriveGraceMinutes 0` except the dedicated grace-period scenario. No `.pc` but a backup exists → "restore pending", exit 0, no writes. This is what protects the backup from a new PC.
* **Restore**: runs when there is no `.pc` (or `-Force`). Writes `.pc` **only if** nothing was blocked by running apps and no errors occurred — a partial restore followed by a backup would overwrite the good backup.
* **Installer must NOT create the `.pc`** — it runs as SYSTEM with no OneDrive context and would make a new PC look like the original, blocking restore.
* The script folder (`C:\ProgramData\Scripts`) must stay admin-write-only: the task runs it as every user who logs on, so user-writable code there is a cross-user privilege escalation. That is why the identity folder is separate.

### Backup storage

`$env:OneDriveCommercial\.DONOTDELETE\` (hidden) with `Signatures`, `Sticky Notes`, `Chrome Favorites`, `Edge Favorites` (`Bookmarks` = Default, `Profile N\Bookmarks`), `Firefox Favorites`, `Firefox Store Favorites`, `Quick Access`, `Network\MappedDrives.json`, `Network\Printers.json`, `manifest.json`. Layout of the v2.0 folders is unchanged, so old backups restore fine.

### Gotchas encoded in the engine

* SQLite: `places.sqlite`/`plum.sqlite` must be copied with their `-wal` and a source file that is missing **deletes** the destination copy (`Sync-L2OFileSet`) — a stale `-wal` beside a fresh DB corrupts it. Restore also removes a leftover `-shm`.
* Files are read with `FileShare.ReadWrite|Delete` so a running app does not break the copy.
* `Resolve-L2OApp` blocks restore of an app's data while it runs (Chrome rewrites bookmarks on exit).
* OneDrive may not have published `$env:OneDriveCommercial` at logon: `Get-L2OOneDriveRoot` waits and falls back to `HKCU:\Software\Microsoft\OneDrive\Accounts\Business1`. Never build the base path from an empty env var (it resolves to `C:\.DONOTDELETE`).
* All mutating helpers honour `$WhatIfPreference` via an explicit early return that logs `WOULD ...`.
