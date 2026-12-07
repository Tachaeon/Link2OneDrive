<#
.SYNOPSIS
    Installs (or updates) Link2OneDrive on this machine: scripts + scheduled task.

.DESCRIPTION
    Idempotent - safe to re-run to update an existing installation, and safe to run
    non-interactively as SYSTEM (Intune Win32 app / SCCM). Requires elevation.

      1. Copies Create-Backup_v2.ps1 and Link2OneDrive.Common.ps1 (from the folder this
         script lives in, not the current directory) to C:\ProgramData\Scripts.
      2. Creates C:\ProgramData\Link2OneDrive\Identity with Modify rights for
         Authenticated Users, so a standard user can create/update the <COMPUTERNAME>.pc
         identity file. The script folder itself stays admin-writable only - the task runs
         that code as every user who logs on, so users must not be able to edit it.
      3. Moves a v2.0-style .pc file from C:\ProgramData\Scripts into the identity folder.
      4. Registers the scheduled task "Signature, Favorites, & Sticky Notes Backup":
         at every logon (1 minute delay), hidden, 30 minute limit, no parallel runs.

      5. Writes the install marker HKLM:\SOFTWARE\Link2OneDrive (Version, InstallPath,
         InstallDate) used by Detect-Link2OneDrive.ps1.
      6. Starts the task immediately (skip with -NoStart) so the first backup happens now,
         not at the next logon.

    It deliberately does NOT create the .pc identity file. The first backup run decides:
    no backup in OneDrive yet -> this PC becomes the source; backup already exists -> this
    is a new PC and waits for Restore-Backup_v2.ps1. (Creating .pc here would make a new
    PC look like the original and block the restore.)

.EXAMPLE
    # Elevated PowerShell:
    .\Install-Link2OneDrive.ps1

.EXAMPLE
    # Intune Win32 app install command:
    powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Install-Link2OneDrive.ps1

.NOTES
    Remove with Uninstall-Link2OneDrive.ps1. Detection rule: Detect-Link2OneDrive.ps1.
    Trigger a backup immediately with Force-Backup_v2.ps1.
#>
[CmdletBinding()]
param(
    # Register only; don't start a backup right away.
    [switch]$NoStart
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'Link2OneDrive.Common.ps1')

try {
    $isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    if (-not $isAdmin) { throw 'This script must be run elevated (as administrator / SYSTEM).' }

    $Target      = Get-L2OScriptDir
    $IdentityDir = Get-L2OIdentityDir

    foreach ($dir in @($Target, $IdentityDir)) {
        if (-not (Test-Path -LiteralPath $dir)) { New-Item -Path $dir -ItemType Directory -Force | Out-Null }
    }

    foreach ($file in @('Create-Backup_v2.ps1', 'Link2OneDrive.Common.ps1')) {
        Copy-Item -LiteralPath (Join-Path $PSScriptRoot $file) -Destination $Target -Force
    }

    # Identity folder: Authenticated Users may create/modify the .pc marker (no code lives here).
    $authUsers = New-Object Security.Principal.SecurityIdentifier('S-1-5-11')
    $rule = New-Object Security.AccessControl.FileSystemAccessRule($authUsers, 'Modify', 'ContainerInherit,ObjectInherit', 'None', 'Allow')
    $acl = Get-Acl -LiteralPath $IdentityDir
    $acl.SetAccessRule($rule)
    Set-Acl -LiteralPath $IdentityDir -AclObject $acl

    # Migrate a v2.0 identity file.
    $legacy = Join-Path $Target "$env:COMPUTERNAME.pc"
    if (Test-Path -LiteralPath $legacy) {
        Move-Item -LiteralPath $legacy -Destination (Join-Path $IdentityDir "$env:COMPUTERNAME.pc") -Force
    }

    $Action    = New-ScheduledTaskAction -Execute 'powershell.exe' `
                   -Argument "-NoProfile -ExecutionPolicy Bypass -NonInteractive -WindowStyle Hidden -File `"$Target\Create-Backup_v2.ps1`""
    $Trigger   = New-ScheduledTaskTrigger -AtLogOn
    $Trigger.Delay = 'PT1M'   # give OneDrive a head start
    $Settings  = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -Hidden `
                   -StartWhenAvailable -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Minutes 30) -Compatibility Win8
    $Principal = New-ScheduledTaskPrincipal -GroupId 'NT AUTHORITY\Authenticated Users'
    $Task      = New-ScheduledTask -Action $Action -Trigger $Trigger -Settings $Settings -Principal $Principal

    Register-ScheduledTask -InputObject $Task -TaskName $script:L2OTaskName -Force | Out-Null

    # Install marker for Intune/SCCM detection (written last, so it only exists after a full install).
    # Written via the 64-bit registry view even from 32-bit PowerShell (Intune's default).
    $hklm = Open-L2OHklm64
    try {
        $key = $hklm.CreateSubKey($script:L2ORegSubKey)
        $key.SetValue('Version',     $script:L2OVersion,         [Microsoft.Win32.RegistryValueKind]::String)
        $key.SetValue('InstallPath', $Target,                    [Microsoft.Win32.RegistryValueKind]::String)
        $key.SetValue('InstallDate', (Get-Date).ToString('o'),   [Microsoft.Win32.RegistryValueKind]::String)
        $key.Dispose()
    }
    finally { $hklm.Dispose() }
    Write-Host "Link2OneDrive $script:L2OVersion installed: scripts in $Target, task '$($script:L2OTaskName)' registered."

    # Run the backup now instead of waiting for the next logon. The task's principal is the
    # Authenticated Users group, so it starts in the session(s) of whoever is signed in
    # (nobody signed in, e.g. an Intune install at the logon screen -> nothing runs now and
    # the next logon picks it up). A failure here must never fail the install.
    if (-not $NoStart) {
        try {
            Start-ScheduledTask -TaskName $script:L2OTaskName -ErrorAction Stop
            Write-Host 'Backup started now for signed-in user(s); see %LOCALAPPDATA%\Link2OneDrive\link2onedrive.log.'
        }
        catch { Write-Warning "Task registered but could not be started now: $($_.Exception.Message)" }
    }
    exit 0
}
catch {
    Write-Error "Install failed: $($_.Exception.Message)"
    exit 1
}
