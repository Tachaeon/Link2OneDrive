<#
.SYNOPSIS
    Intune Win32 detection script: reports whether Link2OneDrive is installed and current.

.DESCRIPTION
    Intune treats "exit code 0 AND something written to STDOUT" as detected. This script
    reads the install marker that Install-Link2OneDrive.ps1 writes:

        HKLM:\SOFTWARE\Link2OneDrive
            Version      e.g. 2.1.0
            InstallPath  C:\ProgramData\Scripts
            InstallDate  ISO 8601 timestamp

    It writes a line and exits 0 when the key exists and Version is at least
    -MinimumVersion. Otherwise it writes nothing and exits 1, so Intune (re)runs the
    install command. Bump -MinimumVersion (default below) whenever you ship a new version
    in the package so existing machines get updated.

    The marker is written last by the installer and removed by Uninstall-Link2OneDrive.ps1.
    It does not verify that the scheduled task still exists.

    Alternatively use Intune's built-in "Registry" detection rule: key path
    HKLM\SOFTWARE\Link2OneDrive, value name Version, "String comparison", operator
    "Equals" (or "Greater than or equal to" for a version-style value), value 2.1.0.

.PARAMETER MinimumVersion
    Lowest acceptable installed version, e.g. 2.1.0.

.EXAMPLE
    .\Detect-Link2OneDrive.ps1
    Link2OneDrive 2.1.0 installed
#>
[CmdletBinding()]
param([version]$MinimumVersion = '2.1.0')

$key = 'HKLM:\SOFTWARE\Link2OneDrive'   # keep in sync with $script:L2ORegKey in Link2OneDrive.Common.ps1

try {
    $installed = [version](Get-ItemProperty -Path $key -Name 'Version' -ErrorAction Stop).Version
}
catch { exit 1 }

if ($installed -lt $MinimumVersion) { exit 1 }

Write-Output "Link2OneDrive $installed installed"
exit 0
