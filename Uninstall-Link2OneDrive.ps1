<#
.SYNOPSIS
    Removes the Link2OneDrive scheduled task and deployed scripts from this machine.

.DESCRIPTION
    Unregisters the "Signature, Favorites, & Sticky Notes Backup" task and deletes
    Create-Backup_v2.ps1 and Link2OneDrive.Common.ps1 from C:\ProgramData\Scripts, and
    deletes the detection marker HKLM:\SOFTWARE\Link2OneDrive.

    Never touches the backup in OneDrive. The identity (.pc) files are kept by default so a
    later reinstall does not mistake this machine for a new one; pass -RemoveIdentity to
    delete them too. Requires elevation. Suitable as an Intune Win32 uninstall command.

.PARAMETER RemoveIdentity
    Also delete C:\ProgramData\Link2OneDrive (identity files).

.EXAMPLE
    .\Uninstall-Link2OneDrive.ps1

.EXAMPLE
    # Intune uninstall command:
    powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Uninstall-Link2OneDrive.ps1 -RemoveIdentity
#>
[CmdletBinding()]
param([switch]$RemoveIdentity)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'Link2OneDrive.Common.ps1')

try {
    if (Get-ScheduledTask -TaskName $script:L2OTaskName -ErrorAction SilentlyContinue) {
        Unregister-ScheduledTask -TaskName $script:L2OTaskName -Confirm:$false
    }
    foreach ($file in @('Create-Backup_v2.ps1', 'Link2OneDrive.Common.ps1')) {
        Remove-Item -LiteralPath (Join-Path (Get-L2OScriptDir) $file) -Force -ErrorAction SilentlyContinue
    }
    # Detection marker (64-bit view), plus the WOW6432Node copy a pre-2.1.1 install from 32-bit PowerShell left behind.
    $hklm = Open-L2OHklm64
    try {
        foreach ($sub in @($script:L2ORegSubKey, 'SOFTWARE\WOW6432Node\Link2OneDrive')) { $hklm.DeleteSubKeyTree($sub, $false) }
    }
    finally { $hklm.Dispose() }
    if ($RemoveIdentity) {
        Remove-Item -LiteralPath (Join-Path (Get-L2OProgramData) 'Link2OneDrive') -Recurse -Force -ErrorAction SilentlyContinue
    }
    Write-Host 'Link2OneDrive removed (OneDrive backup untouched).'
    exit 0
}
catch {
    Write-Error "Uninstall failed: $($_.Exception.Message)"
    exit 1
}
