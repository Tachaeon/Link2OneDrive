<#
.SYNOPSIS
    Backs up user application data to OneDrive for Business.

.DESCRIPTION
    Copies the following to the hidden .DONOTDELETE folder inside OneDrive for Business:

      Signatures    Outlook signatures (including per-signature image folders)
      StickyNotes   Sticky Notes database (+ SQLite -wal/-shm sidecars)
      Chrome        Bookmarks, Default + every "Profile N"
      Edge          Bookmarks, Default + every "Profile N"
      Firefox       places.sqlite / favicons.sqlite (+ -wal) of the *.default-release profile
      FirefoxStore  same, for the Microsoft Store (MSIX) Firefox
      QuickAccess   Explorer Quick Access pins
      MappedDrives  Persistent mapped network drives (letter + UNC path, no passwords)
      Printers      Connected network printers (UNC names)

    Runs automatically at user logon via the scheduled task registered by
    Install-Link2OneDrive.ps1 (1 minute after logon). Applications that are not
    installed are skipped silently.

    Identity guard (.pc file):
      * This computer already has an identity file  -> back up.
      * No identity file AND no backup exists in OneDrive yet (first machine ever) ->
        create the identity file, then back up - but only once the OneDrive folder is at
        least -NewOneDriveGraceMinutes old, so a not-yet-synced older backup is not
        mistaken for "no backup".
      * No identity file AND a backup already exists (a new/replacement PC) -> do NOT
        back up, so the existing backup is not overwritten. Run Restore-Backup_v2.ps1.

    Logs to %LOCALAPPDATA%\Link2OneDrive\link2onedrive.log and writes a manifest.json
    into the backup folder. Exit codes: 0 ok / restore pending, 1 some items failed,
    2 OneDrive for Business not available.

.PARAMETER Skip
    Item names to leave out (see list above). Example: -Skip Printers,MappedDrives

.PARAMETER OneDriveWaitSeconds
    How long to wait for OneDrive for Business to appear (default 300; at logon OneDrive
    can start after the task does). Use 0 for an immediate check.

.PARAMETER NewOneDriveGraceMinutes
    Only matters when this PC has no identity and no backup is visible. If the OneDrive
    folder was created fewer than this many minutes ago (default 30) the script does NOT
    take ownership yet, because a backup from the user's previous PC may still be syncing
    down; it logs a warning, exits 0 and tries again at the next logon. Use 0 to disable.

.PARAMETER WhatIf
    Dry run - logs what WOULD be copied and changes nothing.

.EXAMPLE
    .\Create-Backup_v2.ps1
    Backs up everything. Safe to run manually at any time.

.EXAMPLE
    .\Create-Backup_v2.ps1 -WhatIf -OneDriveWaitSeconds 0
    Shows what would be backed up without touching OneDrive.

.EXAMPLE
    .\Create-Backup_v2.ps1 -Skip Printers,MappedDrives

.NOTES
    Requires OneDrive for Business signed in. Run Install-Link2OneDrive.ps1 once per
    machine (elevated) first. Must sit next to Link2OneDrive.Common.ps1.
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [ValidateSet('Signatures', 'StickyNotes', 'Chrome', 'Firefox', 'FirefoxStore', 'Edge', 'QuickAccess', 'MappedDrives', 'Printers')]
    [string[]]$Skip = @(),
    [int]$OneDriveWaitSeconds = 300,
    [int]$NewOneDriveGraceMinutes = 30
)

. (Join-Path $PSScriptRoot 'Link2OneDrive.Common.ps1')
Reset-L2OCounters
Write-L2OLog "Backup starting (Link2OneDrive $script:L2OVersion) on $env:COMPUTERNAME"

$OneDrive = Get-L2OOneDriveRoot -WaitSeconds $OneDriveWaitSeconds
if (-not $OneDrive) {
    Write-L2OLog 'OneDrive for Business is not available - nothing backed up.' 'ERROR'
    exit 2
}
$BaseDirectory = Join-Path $OneDrive '.DONOTDELETE'

if (-not (Test-L2OIdentity)) {
    if (Test-L2OBackupExists $BaseDirectory) {
        Write-L2OLog 'A backup from another computer exists and this PC has no identity: restore pending. Run Restore-Backup_v2.ps1; no backup made.' 'WARN'
        exit 0
    }
    # No backup visible - but on a brand-new PC OneDrive may simply not have synced it down
    # yet. Taking ownership now would overwrite the user's real backup with this PC's empty
    # data, so wait until the OneDrive folder is old enough to be fully synced.
    $ageMinutes = ((Get-Date) - (Get-Item -LiteralPath $OneDrive).CreationTime).TotalMinutes
    if ($ageMinutes -lt $NewOneDriveGraceMinutes) {
        Write-L2OLog ("OneDrive was set up {0:N0} min ago (< {1} min): waiting for it to finish syncing before this PC takes ownership of the backup. No backup made; the next logon tries again." -f $ageMinutes, $NewOneDriveGraceMinutes) 'WARN'
        exit 0
    }
    Write-L2OLog 'No existing backup found - this computer becomes the backup source.'
    Set-L2OIdentity
}

Invoke-L2OBackup -Base $BaseDirectory -Skip $Skip

if (-not $WhatIfPreference) {
    $manifest = [pscustomobject]@{
        Version      = $script:L2OVersion
        Computer     = $env:COMPUTERNAME
        User         = $env:USERNAME
        TimestampUtc = (Get-Date).ToUniversalTime().ToString('o')
        Items        = @($script:L2OItems)
        Errors       = $script:L2OErrors
    }
    if (Test-Path -LiteralPath $BaseDirectory) {
        [IO.File]::WriteAllText((Join-Path $BaseDirectory 'manifest.json'), (ConvertTo-Json -InputObject $manifest -Depth 3))
        # Keep the backup folder hidden from users
        $folder = Get-Item -LiteralPath $BaseDirectory -Force
        $folder.Attributes = $folder.Attributes -bor [IO.FileAttributes]::Hidden
    }
}

Write-L2OLog "Backup finished: $($script:L2OCopied) file(s), items: $(@($script:L2OItems) -join ', '), errors: $($script:L2OErrors)"
if ($script:L2OErrors -gt 0) { exit 1 }
exit 0
