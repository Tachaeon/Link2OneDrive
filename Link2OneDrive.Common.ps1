<#
.SYNOPSIS
    Shared functions for the Link2OneDrive backup / restore scripts. Dot-source this file.

.DESCRIPTION
    Contains everything the backup and restore scripts have in common so the two
    cannot drift apart:

      * logging         (Write-L2OLog -> %LOCALAPPDATA%\Link2OneDrive\link2onedrive.log, rotated at 1 MB)
      * path helpers    (OneDrive root discovery with a wait/retry, ProgramData locations)
      * identity (.pc)  (Test-L2OIdentity / Set-L2OIdentity)
      * safe copy       (Copy-L2OFile opens sources with FileShare.ReadWrite so locked files still copy)
      * the item engine (Invoke-L2OBackup / Invoke-L2ORestore) - one block per backed-up item

    Backed-up items (names are what -Skip accepts):
      Signatures, StickyNotes, Chrome, Firefox, FirefoxStore, Edge,
      QuickAccess, MappedDrives, Printers

    Dry-run: the calling script is [CmdletBinding(SupportsShouldProcess)]; when run with
    -WhatIf every helper here only logs "WOULD ..." and changes nothing.

    Test hooks (used by Tests\Invoke-Tests.ps1 so tests never touch the real machine):
    $env:LINK2ONEDRIVE_PROGRAMDATA relocates C:\ProgramData; $env:LINK2ONEDRIVE_NO_PROCESS_CHECK
    disables the "browser is running" restore guard.

    Works on Windows PowerShell 5.1 and PowerShell 7+.

.EXAMPLE
    . "$PSScriptRoot\Link2OneDrive.Common.ps1"
    $root = Get-L2OOneDriveRoot -WaitSeconds 60

.NOTES
    Not meant to be run directly.
#>

$script:L2OVersion  = '2.1.0'
$script:L2OTaskName = 'Signature, Favorites, & Sticky Notes Backup'
# Install marker read by Detect-Link2OneDrive.ps1 (keep the sub-key in sync with that script).
# Always accessed through the 64-bit registry view: Intune runs install commands in 32-bit
# PowerShell, where HKLM:\SOFTWARE\... is silently redirected to WOW6432Node and the
# detection rule would never see the key.
$script:L2ORegSubKey = 'SOFTWARE\Link2OneDrive'

function Open-L2OHklm64 {
    [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine, [Microsoft.Win32.RegistryView]::Registry64)
}
$script:L2OErrors   = 0
$script:L2OBlocked  = 0
$script:L2OCopied   = 0
$script:L2OItems    = @()

# --------------------------------------------------------------------------------------
# Paths / logging
# --------------------------------------------------------------------------------------

function Get-L2OProgramData {
    if ($env:LINK2ONEDRIVE_PROGRAMDATA) { return $env:LINK2ONEDRIVE_PROGRAMDATA }
    if ($env:ProgramData) { return $env:ProgramData }
    return 'C:\ProgramData'
}

# Admin-writable only: holds the scripts the scheduled task runs.
function Get-L2OScriptDir   { Join-Path (Get-L2OProgramData) 'Scripts' }

# Writable by Authenticated Users: holds only the <COMPUTERNAME>.pc marker, no code.
function Get-L2OIdentityDir { Join-Path (Get-L2OProgramData) 'Link2OneDrive\Identity' }

function Reset-L2OCounters {
    $script:L2OErrors  = 0
    $script:L2OBlocked = 0
    $script:L2OCopied  = 0
    $script:L2OItems   = @()
}

function Write-L2OLog {
    param(
        [Parameter(Mandatory)][string]$Message,
        [ValidateSet('INFO', 'WARN', 'ERROR')][string]$Level = 'INFO'
    )
    $line = '{0:yyyy-MM-dd HH:mm:ss} [{1}] {2}' -f (Get-Date), $Level, $Message
    try {
        $dir  = Join-Path $env:LOCALAPPDATA 'Link2OneDrive'
        $path = Join-Path $dir 'link2onedrive.log'
        [void][IO.Directory]::CreateDirectory($dir)
        if ((Test-Path -LiteralPath $path) -and ((Get-Item -LiteralPath $path).Length -gt 1MB)) {
            if (Test-Path -LiteralPath "$path.old") { [IO.File]::Delete("$path.old") }
            [IO.File]::Move($path, "$path.old")
        }
        [IO.File]::AppendAllText($path, $line + [Environment]::NewLine)
    }
    catch { }   # logging must never break a backup
    Write-Host $line
}

# Resolves the OneDrive for Business root. At logon OneDrive may not have published
# $env:OneDriveCommercial yet, so optionally wait; also falls back to the OneDrive
# account registry key (Business1).
function Get-L2OOneDriveRoot {
    param([int]$WaitSeconds = 0)
    $deadline = (Get-Date).AddSeconds($WaitSeconds)
    while ($true) {
        $path = $env:OneDriveCommercial
        if (-not $path) {
            try {
                $path = (Get-ItemProperty 'HKCU:\Software\Microsoft\OneDrive\Accounts\Business1' -ErrorAction Stop).UserFolder
            }
            catch { $path = $null }
        }
        if ($path -and (Test-Path -LiteralPath $path)) { return $path }
        if ((Get-Date) -ge $deadline) { return $null }
        Start-Sleep -Seconds 10
    }
}

# --------------------------------------------------------------------------------------
# Identity (.pc) handling
# --------------------------------------------------------------------------------------

# True when this computer already "owns" the backup. Checks the current identity folder
# and the v2.0 location (C:\ProgramData\Scripts) so existing deployments keep working.
function Test-L2OIdentity {
    $name = $env:COMPUTERNAME
    (Test-Path -LiteralPath (Join-Path (Get-L2OIdentityDir) "$name.pc")) -or
    (Test-Path -LiteralPath (Join-Path (Get-L2OScriptDir)   "$name.pc"))
}

function Set-L2OIdentity {
    if ($WhatIfPreference) { Write-L2OLog "WOULD write identity file for $env:COMPUTERNAME"; return }
    $dir = Get-L2OIdentityDir
    [void][IO.Directory]::CreateDirectory($dir)
    foreach ($d in @($dir, (Get-L2OScriptDir))) {
        Get-ChildItem -LiteralPath $d -Filter '*.pc' -File -ErrorAction SilentlyContinue |
            Remove-Item -Force -ErrorAction SilentlyContinue
    }
    [IO.File]::WriteAllText((Join-Path $dir "$env:COMPUTERNAME.pc"), $env:COMPUTERNAME)
    Write-L2OLog "Identity file written for $env:COMPUTERNAME"
}

function Test-L2OBackupExists {
    param([Parameter(Mandatory)][string]$Base)
    (Test-Path -LiteralPath $Base) -and
    [bool](Get-ChildItem -LiteralPath $Base -Recurse -File -Force -ErrorAction SilentlyContinue | Select-Object -First 1)
}

# --------------------------------------------------------------------------------------
# Safe file helpers (all honour -WhatIf via $WhatIfPreference)
# --------------------------------------------------------------------------------------

# Copies one file. Opens the source with FileShare.ReadWrite|Delete so files held open
# by a running app (Chrome, Firefox, Explorer) can still be read.
function Copy-L2OFile {
    param(
        [Parameter(Mandatory)][string]$Source,
        [Parameter(Mandatory)][string]$Destination
    )
    if ($WhatIfPreference) { Write-L2OLog "WOULD copy '$Source' -> '$Destination'"; return }
    $in = $null; $out = $null
    try {
        $dir = Split-Path -Parent $Destination
        if (-not (Test-Path -LiteralPath $dir)) { [void][IO.Directory]::CreateDirectory($dir) }
        $share = [IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete
        $in  = New-Object IO.FileStream($Source, [IO.FileMode]::Open, [IO.FileAccess]::Read, $share)
        $out = New-Object IO.FileStream($Destination, [IO.FileMode]::Create, [IO.FileAccess]::Write, [IO.FileShare]::None)
        $in.CopyTo($out)
        $out.Dispose(); $out = $null
        $in.Dispose();  $in  = $null
        [IO.File]::SetLastWriteTimeUtc($Destination, [IO.File]::GetLastWriteTimeUtc($Source))
        $script:L2OCopied++
    }
    catch {
        Write-L2OLog "Failed to copy '$Source': $($_.Exception.Message)" 'WARN'
        $script:L2OErrors++
    }
    finally {
        if ($out) { $out.Dispose() }
        if ($in)  { $in.Dispose() }
    }
}

function Remove-L2OFile {
    param([Parameter(Mandatory)][string]$Path)
    if ($WhatIfPreference) { Write-L2OLog "WOULD delete '$Path'"; return }
    try { [IO.File]::Delete($Path) }
    catch {
        Write-L2OLog "Failed to delete '$Path': $($_.Exception.Message)" 'WARN'
        $script:L2OErrors++
    }
}

# Recursive additive copy of a folder's files (Signatures keep per-signature image folders).
function Copy-L2OTree {
    param(
        [Parameter(Mandatory)][string]$SourceDir,
        [Parameter(Mandatory)][string]$DestDir
    )
    if (-not (Test-Path -LiteralPath $SourceDir)) { return }
    $root = (Get-Item -LiteralPath $SourceDir).FullName.TrimEnd('\')
    foreach ($f in Get-ChildItem -LiteralPath $SourceDir -Recurse -File -Force -ErrorAction SilentlyContinue) {
        $rel = $f.FullName.Substring($root.Length + 1)
        Copy-L2OFile -Source $f.FullName -Destination (Join-Path $DestDir $rel)
    }
}

# Copies a named set of files; a name missing from the source is DELETED from the
# destination. This matters for SQLite: a stale -wal next to a fresh .sqlite corrupts it.
function Sync-L2OFileSet {
    param(
        [Parameter(Mandatory)][string]$SourceDir,
        [Parameter(Mandatory)][string]$DestDir,
        [Parameter(Mandatory)][string[]]$Names
    )
    foreach ($n in $Names) {
        $s = Join-Path $SourceDir $n
        $d = Join-Path $DestDir $n
        if (Test-Path -LiteralPath $s)     { Copy-L2OFile -Source $s -Destination $d }
        elseif (Test-Path -LiteralPath $d) { Remove-L2OFile -Path $d }
    }
}

function Write-L2OJson {
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)]$Object)
    if ($WhatIfPreference) { Write-L2OLog "WOULD write '$Path'"; return }
    try {
        [void][IO.Directory]::CreateDirectory((Split-Path -Parent $Path))
        $json = ConvertTo-Json -InputObject @($Object) -Depth 4
        [IO.File]::WriteAllText($Path, $json, (New-Object Text.UTF8Encoding($false)))
        $script:L2OCopied++
    }
    catch {
        Write-L2OLog "Failed to write '$Path': $($_.Exception.Message)" 'WARN'
        $script:L2OErrors++
    }
}

# Runs one item's scriptblock, isolating failures so one broken item cannot stop the rest.
function Invoke-L2OItem {
    param(
        [Parameter(Mandatory)][string]$Name,
        [string[]]$Skip,
        [Parameter(Mandatory)][scriptblock]$Action
    )
    if ($Skip -contains $Name) { Write-L2OLog "Skipping $Name (-Skip)"; return }
    $before = $script:L2OCopied
    try { & $Action }
    catch {
        Write-L2OLog "$Name failed: $($_.Exception.Message)" 'ERROR'
        $script:L2OErrors++
    }
    if ($script:L2OCopied -gt $before) { $script:L2OItems += $Name }
    elseif (-not $WhatIfPreference) { Write-L2OLog "${Name}: nothing to copy (application not installed, or no data found)" }
}

# --------------------------------------------------------------------------------------
# Item definitions
# --------------------------------------------------------------------------------------

$script:L2OStickyDir     = { Join-Path $env:LOCALAPPDATA 'Packages\Microsoft.MicrosoftStickyNotes_8wekyb3d8bbwe\LocalState' }
$script:L2OStickySidecar = @('plum.sqlite', 'plum.sqlite-wal', 'plum.sqlite-shm')
$script:L2OFirefoxFiles  = @('places.sqlite', 'places.sqlite-wal', 'favicons.sqlite', 'favicons.sqlite-wal')
$script:L2OChromeData    = { Join-Path $env:LOCALAPPDATA 'Google\Chrome\User Data' }
$script:L2OEdgeData      = { Join-Path $env:LOCALAPPDATA 'Microsoft\Edge\User Data' }
$script:L2OFoxRoot       = { Join-Path $env:APPDATA 'Mozilla\Firefox\Profiles' }
$script:L2OFoxStoreRoot  = { Join-Path $env:LOCALAPPDATA 'Packages\Mozilla.Firefox_n80bbvh6b1yt2\LocalCache\Roaming\Mozilla\Firefox\Profiles' }
$script:L2OQuickAccess   = { Join-Path $env:APPDATA 'Microsoft\Windows\Recent\AutomaticDestinations' }
$script:L2OQuickFile     = 'f01b4d95cf55d32a.automaticDestinations-ms'

function Get-L2OFirefoxProfile {
    param([Parameter(Mandatory)][string]$Root)
    if (-not (Test-Path -LiteralPath $Root)) { return $null }
    Get-ChildItem -LiteralPath $Root -Directory -Filter '*.default-release' -ErrorAction SilentlyContinue | Select-Object -First 1
}

# Backup layout for Chromium browsers (kept identical to v2):
#   <Dest>\Bookmarks                 <- Default profile
#   <Dest>\Profile N\Bookmarks       <- named profiles
function Backup-L2OChromium {
    param([string]$UserData, [string]$Dest)
    if (-not (Test-Path -LiteralPath $UserData)) { return }
    foreach ($p in Get-ChildItem -LiteralPath $UserData -Directory -ErrorAction SilentlyContinue) {
        if ($p.Name -ne 'Default' -and $p.Name -notmatch '^Profile \d+$') { continue }
        $src = Join-Path $p.FullName 'Bookmarks'
        if (-not (Test-Path -LiteralPath $src)) { continue }
        $dst = if ($p.Name -eq 'Default') { Join-Path $Dest 'Bookmarks' } else { Join-Path $Dest "$($p.Name)\Bookmarks" }
        Copy-L2OFile -Source $src -Destination $dst
    }
}

# Only restores into profile folders the browser has already created.
function Restore-L2OChromium {
    param([string]$BackupDir, [string]$UserData)
    if (-not (Test-Path -LiteralPath $BackupDir) -or -not (Test-Path -LiteralPath $UserData)) { return }
    $default = Join-Path $BackupDir 'Bookmarks'
    if ((Test-Path -LiteralPath $default) -and (Test-Path -LiteralPath (Join-Path $UserData 'Default'))) {
        Copy-L2OFile -Source $default -Destination (Join-Path $UserData 'Default\Bookmarks')
    }
    foreach ($p in Get-ChildItem -LiteralPath $BackupDir -Directory -ErrorAction SilentlyContinue) {
        if ($p.Name -notmatch '^Profile \d+$') { continue }
        $src = Join-Path $p.FullName 'Bookmarks'
        $dstDir = Join-Path $UserData $p.Name
        if ((Test-Path -LiteralPath $src) -and (Test-Path -LiteralPath $dstDir)) {
            Copy-L2OFile -Source $src -Destination (Join-Path $dstDir 'Bookmarks')
        }
    }
}

function Get-L2OMappedDrives {
    $net = 'HKCU:\Network'
    if (-not (Test-Path $net)) { return @() }
    foreach ($k in Get-ChildItem $net -ErrorAction SilentlyContinue) {
        $p = Get-ItemProperty -LiteralPath $k.PSPath
        [pscustomobject]@{
            Letter         = $k.PSChildName
            RemotePath     = $p.RemotePath
            UserName       = $p.UserName
            ProviderName   = $p.ProviderName
            ProviderType   = $p.ProviderType
            ConnectionType = $p.ConnectionType
            DeferFlags     = $p.DeferFlags
        }
    }
}

# Printer connections live as HKCU:\Printers\Connections\,,server,printer
function Get-L2OPrinterConnections {
    $key = 'HKCU:\Printers\Connections'
    if (-not (Test-Path $key)) { return @() }
    foreach ($k in Get-ChildItem $key -ErrorAction SilentlyContinue) {
        $unc = $k.PSChildName.Replace(',', '\')
        if ($unc -match '^\\\\[^\\]+\\[^\\]+$') { [pscustomobject]@{ ConnectionName = $unc } }
    }
}

# Returns $true if it is safe to overwrite the app's data. A running browser would
# overwrite restored bookmarks on exit, so by default we refuse and count it as "blocked".
function Resolve-L2OApp {
    param(
        [Parameter(Mandatory)][string]$Item,
        [Parameter(Mandatory)][string[]]$Processes,
        [switch]$StopApps
    )
    if ($env:LINK2ONEDRIVE_NO_PROCESS_CHECK) { return $true }   # test hook only
    $running = @(Get-Process -Name $Processes -ErrorAction SilentlyContinue)
    if ($running.Count -eq 0) { return $true }
    if ($StopApps) {
        if ($WhatIfPreference) { Write-L2OLog "WOULD stop $($Processes -join ', ') to restore $Item"; return $true }
        Write-L2OLog "Stopping $($Processes -join ', ') to restore $Item"
        $running | Stop-Process -Force -ErrorAction SilentlyContinue
        Start-Sleep -Seconds 2
        return $true
    }
    Write-L2OLog "$Item NOT restored: $($Processes -join ', ') is running. Close it and re-run, or use -StopApps." 'WARN'
    $script:L2OBlocked++
    return $false
}

# --------------------------------------------------------------------------------------
# Backup / restore engines
# --------------------------------------------------------------------------------------

function Invoke-L2OBackup {
    param([Parameter(Mandatory)][string]$Base, [string[]]$Skip = @())

    Invoke-L2OItem 'Signatures' $Skip {
        $src = Join-Path $env:APPDATA 'Microsoft\Signatures'
        if (-not (Test-Path -LiteralPath $src)) {
            Write-L2OLog 'Signatures: no local signature folder. The new Outlook keeps signatures in the mailbox (they roam with the account), so there is nothing to back up; only classic Outlook uses local files.'
            return
        }
        Copy-L2OTree $src (Join-Path $Base 'Signatures')
    }

    Invoke-L2OItem 'StickyNotes' $Skip {
        $src = & $script:L2OStickyDir
        if (-not (Test-Path -LiteralPath $src)) {
            Write-L2OLog 'StickyNotes: no local Sticky Notes data folder (the app is not installed or its notes live in the cloud) - nothing to back up.'
            return
        }
        $names = @(Get-ChildItem -LiteralPath $src -File -Force -ErrorAction SilentlyContinue | ForEach-Object { $_.Name }) + $script:L2OStickySidecar |
            Select-Object -Unique
        Sync-L2OFileSet $src (Join-Path $Base 'Sticky Notes') $names
    }

    Invoke-L2OItem 'Chrome' $Skip {
        Backup-L2OChromium (& $script:L2OChromeData) (Join-Path $Base 'Chrome Favorites')
    }

    Invoke-L2OItem 'Firefox' $Skip {
        $p = Get-L2OFirefoxProfile (& $script:L2OFoxRoot)
        if ($p) { Sync-L2OFileSet $p.FullName (Join-Path $Base 'Firefox Favorites') $script:L2OFirefoxFiles }
    }

    Invoke-L2OItem 'FirefoxStore' $Skip {
        $p = Get-L2OFirefoxProfile (& $script:L2OFoxStoreRoot)
        if ($p) { Sync-L2OFileSet $p.FullName (Join-Path $Base 'Firefox Store Favorites') $script:L2OFirefoxFiles }
    }

    Invoke-L2OItem 'Edge' $Skip {
        Backup-L2OChromium (& $script:L2OEdgeData) (Join-Path $Base 'Edge Favorites')
    }

    Invoke-L2OItem 'QuickAccess' $Skip {
        $src = & $script:L2OQuickAccess
        Sync-L2OFileSet $src (Join-Path $Base 'Quick Access') @($script:L2OQuickFile)
    }

    Invoke-L2OItem 'MappedDrives' $Skip {
        $drives = @(Get-L2OMappedDrives)
        if ($drives.Count -gt 0) { Write-L2OJson (Join-Path $Base 'Network\MappedDrives.json') $drives }
    }

    Invoke-L2OItem 'Printers' $Skip {
        $printers = @(Get-L2OPrinterConnections)
        if ($printers.Count -gt 0) { Write-L2OJson (Join-Path $Base 'Network\Printers.json') $printers }
    }
}

function Invoke-L2ORestore {
    param([Parameter(Mandatory)][string]$Base, [string[]]$Skip = @(), [switch]$StopApps)

    Invoke-L2OItem 'Signatures' $Skip {
        Copy-L2OTree (Join-Path $Base 'Signatures') (Join-Path $env:APPDATA 'Microsoft\Signatures')
    }

    Invoke-L2OItem 'StickyNotes' $Skip {
        $dst = & $script:L2OStickyDir
        $src = Join-Path $Base 'Sticky Notes'
        if (-not (Test-Path -LiteralPath $src) -or -not (Test-Path -LiteralPath $dst)) { return }
        if (-not (Resolve-L2OApp 'Sticky Notes' @('Microsoft.Notes') -StopApps:$StopApps)) { return }
        $names = @(Get-ChildItem -LiteralPath $src -File -ErrorAction SilentlyContinue | ForEach-Object { $_.Name }) + $script:L2OStickySidecar |
            Select-Object -Unique
        Sync-L2OFileSet $src $dst $names
    }

    Invoke-L2OItem 'Chrome' $Skip {
        $src = Join-Path $Base 'Chrome Favorites'
        if (-not (Test-Path -LiteralPath $src)) { return }
        if (-not (Resolve-L2OApp 'Chrome' @('chrome') -StopApps:$StopApps)) { return }
        Restore-L2OChromium $src (& $script:L2OChromeData)
    }

    foreach ($ff in @(
        @{ Name = 'Firefox';      Folder = 'Firefox Favorites';       Root = $script:L2OFoxRoot },
        @{ Name = 'FirefoxStore'; Folder = 'Firefox Store Favorites'; Root = $script:L2OFoxStoreRoot }
    )) {
        $cfg = $ff
        Invoke-L2OItem $cfg.Name $Skip {
            $src = Join-Path $Base $cfg.Folder
            if (-not (Test-Path -LiteralPath $src)) { return }
            $p = Get-L2OFirefoxProfile (& $cfg.Root)
            if (-not $p) {
                Write-L2OLog "$($cfg.Name): no *.default-release profile yet - launch Firefox once, then re-run Restore." 'WARN'
                return
            }
            if (-not (Resolve-L2OApp $cfg.Name @('firefox') -StopApps:$StopApps)) { return }
            Sync-L2OFileSet $src $p.FullName $script:L2OFirefoxFiles
            # A leftover -shm from the old DB would be inconsistent with the restored one.
            foreach ($shm in @('places.sqlite-shm', 'favicons.sqlite-shm')) {
                $shmPath = Join-Path $p.FullName $shm
                if (Test-Path -LiteralPath $shmPath) { Remove-L2OFile $shmPath }
            }
        }
    }

    Invoke-L2OItem 'Edge' $Skip {
        $src = Join-Path $Base 'Edge Favorites'
        if (-not (Test-Path -LiteralPath $src)) { return }
        if (-not (Resolve-L2OApp 'Edge' @('msedge') -StopApps:$StopApps)) { return }
        Restore-L2OChromium $src (& $script:L2OEdgeData)
    }

    Invoke-L2OItem 'QuickAccess' $Skip {
        $src = Join-Path $Base 'Quick Access'
        $dst = & $script:L2OQuickAccess
        if ((Test-Path -LiteralPath (Join-Path $src $script:L2OQuickFile)) -and (Test-Path -LiteralPath $dst)) {
            Copy-L2OFile (Join-Path $src $script:L2OQuickFile) (Join-Path $dst $script:L2OQuickFile)
            Write-L2OLog 'Quick Access restored - it appears after Explorer restarts (sign out/in).'
        }
    }

    Invoke-L2OItem 'MappedDrives' $Skip {
        $file = Join-Path $Base 'Network\MappedDrives.json'
        if (-not (Test-Path -LiteralPath $file)) { return }
        foreach ($d in @(Get-Content -LiteralPath $file -Raw -Encoding UTF8 | ConvertFrom-Json)) {
            if ($d.Letter -notmatch '^[A-Za-z]$' -or $d.RemotePath -notmatch '^\\\\') {
                Write-L2OLog "Mapped drive entry ignored (invalid): $($d.Letter) $($d.RemotePath)" 'WARN'
                continue
            }
            $key = "HKCU:\Network\$($d.Letter)"
            if (Test-Path $key) { Write-L2OLog "Drive $($d.Letter): already mapped - left alone"; continue }
            if ($WhatIfPreference) { Write-L2OLog "WOULD map $($d.Letter): -> $($d.RemotePath)"; continue }
            New-Item -Path $key -Force | Out-Null
            foreach ($prop in 'RemotePath', 'UserName', 'ProviderName') {
                if ($d.$prop) { New-ItemProperty -Path $key -Name $prop -Value $d.$prop -PropertyType String -Force | Out-Null }
            }
            foreach ($prop in 'ConnectionType', 'ProviderType', 'DeferFlags') {
                if ($null -ne $d.$prop) { New-ItemProperty -Path $key -Name $prop -Value ([int]$d.$prop) -PropertyType DWord -Force | Out-Null }
            }
            Write-L2OLog "Drive $($d.Letter): -> $($d.RemotePath) registered (reconnects at next sign-in)"
            $script:L2OCopied++
        }
    }

    Invoke-L2OItem 'Printers' $Skip {
        $file = Join-Path $Base 'Network\Printers.json'
        if (-not (Test-Path -LiteralPath $file)) { return }
        foreach ($p in @(Get-Content -LiteralPath $file -Raw -Encoding UTF8 | ConvertFrom-Json)) {
            if ($p.ConnectionName -notmatch '^\\\\[^\\]+\\[^\\]+$') { continue }
            if ($WhatIfPreference) { Write-L2OLog "WOULD add printer $($p.ConnectionName)"; continue }
            try {
                Add-Printer -ConnectionName $p.ConnectionName -ErrorAction Stop
                Write-L2OLog "Printer $($p.ConnectionName) added"
                $script:L2OCopied++
            }
            catch { Write-L2OLog "Printer $($p.ConnectionName) not added: $($_.Exception.Message)" 'WARN' }
        }
    }
}
