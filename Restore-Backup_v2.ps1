<#
.SYNOPSIS
    Restores backed-up application data from OneDrive to a new or replacement computer.

.DESCRIPTION
    Copies Outlook signatures, Sticky Notes, Chrome / Edge / Firefox bookmarks, Quick
    Access pins, mapped drives and network printers from the .DONOTDELETE backup folder
    in OneDrive for Business back to their application locations.

    Run as the signed-in user (NOT elevated) after OneDrive for Business has finished
    syncing. Only runs when this computer has no identity (.pc) file, i.e. it is not the
    machine that has been producing the backup. Use -Force to restore anyway.

    Safety behaviour:
      * A running Chrome / Edge / Firefox / Sticky Notes would overwrite restored data on
        exit, so that item is NOT restored and the script ends with exit code 3. Close the
        app and re-run, or pass -StopApps to have the script close it.
      * The identity file is written ONLY when everything restored cleanly. If it were
        written after a partial restore, the next logon backup would overwrite the good
        OneDrive backup with this machine's incomplete data. If an item keeps failing,
        exclude it with -Skip and re-run.
      * Firefox: launch it once first so the *.default-release profile exists.
      * Edge/Chrome named profiles are only restored if the browser already created them.
      * Quick Access pins appear after Explorer restarts (sign out and back in).
      * Mapped drives are registered and reconnect at next sign-in (you may be asked for
        credentials - passwords are never backed up).

    Exit codes: 0 done, 1 errors, 2 OneDrive/backup not found, 3 blocked by running apps.

.PARAMETER Force
    Restore even if this computer already has an identity file.

.PARAMETER StopApps
    Close Chrome / Edge / Firefox / Sticky Notes automatically if they are running.

.PARAMETER Skip
    Item names to leave out: Signatures, StickyNotes, Chrome, Firefox, FirefoxStore,
    Edge, QuickAccess, MappedDrives, Printers.

.PARAMETER WhatIf
    Dry run - logs what WOULD be restored and changes nothing (identity file included).

.EXAMPLE
    .\Restore-Backup_v2.ps1 -WhatIf
    Preview what would be restored on this PC.

.EXAMPLE
    .\Restore-Backup_v2.ps1 -StopApps
    Restore everything, closing browsers if needed.

.EXAMPLE
    .\Restore-Backup_v2.ps1 -Skip Printers,FirefoxStore

.NOTES
    Must sit next to Link2OneDrive.Common.ps1. Log: %LOCALAPPDATA%\Link2OneDrive\link2onedrive.log
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [switch]$Force,
    [switch]$StopApps,
    [ValidateSet('Signatures', 'StickyNotes', 'Chrome', 'Firefox', 'FirefoxStore', 'Edge', 'QuickAccess', 'MappedDrives', 'Printers')]
    [string[]]$Skip = @()
)

. (Join-Path $PSScriptRoot 'Link2OneDrive.Common.ps1')
Reset-L2OCounters
Write-L2OLog "Restore starting (Link2OneDrive $script:L2OVersion) on $env:COMPUTERNAME"

if ((Test-L2OIdentity) -and -not $Force) {
    Write-L2OLog 'This computer already has an identity file (it is the backup source) - nothing to restore. Use -Force to override.'
    exit 0
}

$OneDrive = Get-L2OOneDriveRoot -WaitSeconds 60
if (-not $OneDrive) {
    Write-L2OLog 'OneDrive for Business is not available - sign in and let it sync, then re-run.' 'ERROR'
    exit 2
}
$BaseDirectory = Join-Path $OneDrive '.DONOTDELETE'
if (-not (Test-L2OBackupExists $BaseDirectory)) {
    Write-L2OLog "No backup found at '$BaseDirectory' - OneDrive may still be syncing." 'ERROR'
    exit 2
}

Invoke-L2ORestore -Base $BaseDirectory -Skip $Skip -StopApps:$StopApps

if ($script:L2OBlocked -gt 0) {
    Write-L2OLog "Restore incomplete: $($script:L2OBlocked) item(s) blocked by running apps. Identity NOT updated - close the apps and re-run (or use -StopApps)." 'WARN'
    exit 3
}
if ($script:L2OErrors -gt 0) {
    Write-L2OLog "Restore finished with $($script:L2OErrors) error(s). Identity NOT updated so the existing backup stays protected. Fix the cause, or use -Skip for the failing item, and re-run." 'ERROR'
    exit 1
}

Set-L2OIdentity
Write-L2OLog "Restore complete: $($script:L2OCopied) file(s), items: $(@($script:L2OItems) -join ', '). This computer will back up from the next logon."
exit 0
