<#
.SYNOPSIS
    End-to-end tests for Link2OneDrive backup / restore, run under 5.1 and/or 7.

.DESCRIPTION
    Builds a throw-away sandbox in %TEMP% with two fake PCs ("TESTPC1", "TESTPC2") that
    share one fake OneDrive folder. For each engine (powershell.exe = 5.1, pwsh.exe = 7)
    the real scripts run as child processes with APPDATA, LOCALAPPDATA, COMPUTERNAME,
    OneDriveCommercial and LINK2ONEDRIVE_PROGRAMDATA pointed into the sandbox, so nothing
    on the real machine (files, registry writes, scheduled tasks) is touched. The
    mapped-drive / printer items are skipped (-Skip) because they read the real HKCU.

    Scenarios: first backup creates identity + data; -WhatIf changes nothing; stale SQLite
    -wal is removed from the backup; a new PC does not overwrite the backup (restore
    pending); restore guard; restore blocked by a running-app check is not simulated (needs
    a real process) but restore content, SQLite sidecar handling, Chrome/Edge profile
    handling, identity handover and post-restore backup are all asserted.

.PARAMETER Engine
    Which engines to test: PS51, PS7 (default both; missing ones are skipped).

.EXAMPLE
    .\Tests\Invoke-Tests.ps1

.EXAMPLE
    .\Tests\Invoke-Tests.ps1 -Engine PS51
#>
[CmdletBinding()]
param([ValidateSet('PS51', 'PS7')][string[]]$Engine = @('PS51', 'PS7'))

$ErrorActionPreference = 'Stop'
$RepoRoot = Split-Path -Parent $PSScriptRoot
$script:Pass = 0
$script:Fail = 0

function Assert-That {
    param([bool]$Condition, [string]$Name)
    if ($Condition) { $script:Pass++; Write-Host "  PASS  $Name" -ForegroundColor Green }
    else            { $script:Fail++; Write-Host "  FAIL  $Name" -ForegroundColor Red }
}

function New-TestFile {
    param([string]$Path, [string]$Content = 'x')
    [void][IO.Directory]::CreateDirectory((Split-Path -Parent $Path))
    [IO.File]::WriteAllText($Path, $Content)
}

function Use-PC {
    param([string]$Name, [string]$Sandbox)
    $env:COMPUTERNAME                = $Name
    $env:APPDATA                     = "$Sandbox\$Name\Roaming"
    $env:LOCALAPPDATA                = "$Sandbox\$Name\Local"
    $env:LINK2ONEDRIVE_PROGRAMDATA   = "$Sandbox\$Name\ProgramData"
    $env:OneDriveCommercial          = "$Sandbox\OneDrive"
    $env:LINK2ONEDRIVE_NO_PROCESS_CHECK = '1'   # the dev machine may really be running Chrome/Edge/Firefox
}

function Invoke-Script {
    param([string]$Exe, [string]$Script, [string]$ArgString = '')
    $cmd = "& '$RepoRoot\$Script' $ArgString; exit `$LASTEXITCODE"
    $out = & $Exe -NoProfile -ExecutionPolicy Bypass -Command $cmd 2>&1
    $code = $LASTEXITCODE
    if ($env:L2O_TEST_VERBOSE) { Write-Host ("    [{0}] exit {1}`n{2}" -f $Script, $code, ($out | Out-String)) -ForegroundColor DarkGray }
    [pscustomobject]@{ Code = $code; Output = ($out | Out-String) }
}

function Test-Engine {
    param([string]$Label, [string]$Exe)

    Write-Host "`n=== $Label ($Exe) ===" -ForegroundColor Cyan
    $sb = Join-Path ([IO.Path]::GetTempPath()) ("l2od-test-" + [guid]::NewGuid().ToString('N').Substring(0, 8))
    [void][IO.Directory]::CreateDirectory("$sb\OneDrive")
    $skip = '-Skip MappedDrives,Printers'
    $bk   = "$sb\OneDrive\.DONOTDELETE"

    try {
        # ---- seed PC1's application data --------------------------------------------
        Use-PC 'TESTPC1' $sb
        $Roam1 = $env:APPDATA; $Loc1 = $env:LOCALAPPDATA
        New-TestFile "$Roam1\Microsoft\Signatures\Work.htm" 'sig'
        New-TestFile "$Roam1\Microsoft\Signatures\Work_files\logo.png" 'img'
        New-TestFile "$Loc1\Google\Chrome\User Data\Default\Bookmarks" 'chrome-default'
        New-TestFile "$Loc1\Google\Chrome\User Data\Profile 1\Bookmarks" 'chrome-p1'
        New-TestFile "$Loc1\Google\Chrome\User Data\Guest Profile\Bookmarks" 'guest-should-be-ignored'
        New-TestFile "$Loc1\Microsoft\Edge\User Data\Default\Bookmarks" 'edge-default'
        New-TestFile "$Loc1\Microsoft\Edge\User Data\Profile 2\Bookmarks" 'edge-p2'
        New-TestFile "$Roam1\Mozilla\Firefox\Profiles\abc.default-release\places.sqlite" 'places-v1'
        New-TestFile "$Roam1\Mozilla\Firefox\Profiles\abc.default-release\places.sqlite-wal" 'wal-v1'
        New-TestFile "$Loc1\Packages\Microsoft.MicrosoftStickyNotes_8wekyb3d8bbwe\LocalState\plum.sqlite" 'sticky'
        New-TestFile "$Roam1\Microsoft\Windows\Recent\AutomaticDestinations\f01b4d95cf55d32a.automaticDestinations-ms" 'qa'

        # ---- 0. brand-new OneDrive folder: must not take ownership yet ---------------
        Write-Host ' fresh OneDrive grace period'
        $r = Invoke-Script $Exe 'Create-Backup_v2.ps1' "$skip -OneDriveWaitSeconds 0"
        Assert-That ($r.Code -eq 0) 'grace period exits 0'
        Assert-That (-not (Test-Path "$($env:LINK2ONEDRIVE_PROGRAMDATA)\Link2OneDrive\Identity\TESTPC1.pc")) 'no identity created while OneDrive is brand new'
        Assert-That (-not (Test-Path "$bk\Signatures")) 'nothing backed up during grace period'
        Assert-That ($r.Output -match 'finish syncing') 'grace period logged'
        # ---- 1. first backup ---------------------------------------------------------
        Write-Host ' first backup'
        $r = Invoke-Script $Exe 'Create-Backup_v2.ps1' "$skip -OneDriveWaitSeconds 0 -NewOneDriveGraceMinutes 0"
        Assert-That ($r.Code -eq 0) "exit code 0 (got $($r.Code))"
        Assert-That (Test-Path "$($env:LINK2ONEDRIVE_PROGRAMDATA)\Link2OneDrive\Identity\TESTPC1.pc") 'identity file created (first machine)'
        Assert-That ((Get-Content "$bk\Signatures\Work_files\logo.png" -Raw) -eq 'img') 'signature image subfolder backed up'
        Assert-That ((Get-Content "$bk\Chrome Favorites\Bookmarks" -Raw) -eq 'chrome-default') 'Chrome Default backed up'
        Assert-That ((Get-Content "$bk\Chrome Favorites\Profile 1\Bookmarks" -Raw) -eq 'chrome-p1') 'Chrome Profile 1 backed up (new in 2.1)'
        Assert-That (-not (Test-Path "$bk\Chrome Favorites\Guest Profile")) 'Chrome Guest Profile ignored'
        Assert-That ((Get-Content "$bk\Edge Favorites\Profile 2\Bookmarks" -Raw) -eq 'edge-p2') 'Edge Profile 2 backed up'
        Assert-That (Test-Path "$bk\Firefox Favorites\places.sqlite-wal") 'Firefox -wal backed up'
        Assert-That (Test-Path "$bk\Sticky Notes\plum.sqlite") 'Sticky Notes backed up'
        Assert-That (Test-Path "$bk\Quick Access\f01b4d95cf55d32a.automaticDestinations-ms") 'Quick Access backed up'
        Assert-That (Test-Path "$bk\manifest.json") 'manifest.json written'
        Assert-That (((Get-Item $bk -Force).Attributes -band [IO.FileAttributes]::Hidden) -ne 0) '.DONOTDELETE is hidden'
        Assert-That (Test-Path "$env:LOCALAPPDATA\Link2OneDrive\link2onedrive.log") 'log file written'

        # ---- 2. stale -wal must be removed from backup -------------------------------
        Write-Host ' stale sidecar handling'
        Remove-Item "$Roam1\Mozilla\Firefox\Profiles\abc.default-release\places.sqlite-wal"
        New-TestFile "$Roam1\Mozilla\Firefox\Profiles\abc.default-release\places.sqlite" 'places-v2'
        $r = Invoke-Script $Exe 'Create-Backup_v2.ps1' "$skip -OneDriveWaitSeconds 0 -NewOneDriveGraceMinutes 0"
        Assert-That ((Get-Content "$bk\Firefox Favorites\places.sqlite" -Raw) -eq 'places-v2') 'Firefox db updated in backup'
        Assert-That (-not (Test-Path "$bk\Firefox Favorites\places.sqlite-wal")) 'stale -wal removed from backup'

        # ---- 3. -WhatIf changes nothing ----------------------------------------------
        Write-Host ' WhatIf'
        New-TestFile "$Roam1\Microsoft\Signatures\New.htm" 'new'
        $r = Invoke-Script $Exe 'Create-Backup_v2.ps1' "$skip -OneDriveWaitSeconds 0 -NewOneDriveGraceMinutes 0 -WhatIf"
        Assert-That ($r.Code -eq 0) 'WhatIf exit code 0'
        Assert-That (-not (Test-Path "$bk\Signatures\New.htm")) 'WhatIf did not copy'
        Assert-That ($r.Output -match 'WOULD copy') 'WhatIf logged WOULD copy'

        # ---- 4. PC2: new machine must NOT overwrite the backup -----------------------
        Write-Host ' new PC (TESTPC2)'
        Use-PC 'TESTPC2' $sb
        $Roam2 = $env:APPDATA; $Loc2 = $env:LOCALAPPDATA
        New-TestFile "$Roam2\Microsoft\Signatures\Different.htm" 'pc2-default-signature'
        New-TestFile "$Loc2\Google\Chrome\User Data\Default\Bookmarks" 'pc2-empty'
        New-TestFile "$Loc2\Microsoft\Edge\User Data\Default\Bookmarks" 'pc2-empty'
        New-TestFile "$Loc2\Microsoft\Edge\User Data\Profile 2\Bookmarks" 'pc2-empty'
        New-TestFile "$Roam2\Mozilla\Firefox\Profiles\zzz.default-release\places.sqlite" 'pc2-empty'
        New-TestFile "$Roam2\Mozilla\Firefox\Profiles\zzz.default-release\places.sqlite-shm" 'stale-shm'
        New-TestFile "$Loc2\Packages\Microsoft.MicrosoftStickyNotes_8wekyb3d8bbwe\LocalState\plum.sqlite" 'pc2-empty'
        New-TestFile "$Roam2\Microsoft\Windows\Recent\AutomaticDestinations\placeholder" 'x'
        $r = Invoke-Script $Exe 'Create-Backup_v2.ps1' "$skip -OneDriveWaitSeconds 0 -NewOneDriveGraceMinutes 0"
        Assert-That ($r.Code -eq 0) 'PC2 backup attempt exits 0'
        Assert-That (-not (Test-Path "$($env:LINK2ONEDRIVE_PROGRAMDATA)\Link2OneDrive\Identity\TESTPC2.pc")) 'PC2 got NO identity (restore pending)'
        Assert-That (-not (Test-Path "$bk\Signatures\Different.htm")) 'PC2 did not overwrite the backup'
        Assert-That ($r.Output -match 'restore pending') 'PC2 logged "restore pending"'

        # ---- 5. restore dry run, then real -------------------------------------------
        Write-Host ' restore'
        $r = Invoke-Script $Exe 'Restore-Backup_v2.ps1' "$skip -WhatIf"
        Assert-That ($r.Code -eq 0) 'restore -WhatIf exit 0'
        Assert-That ((Get-Content "$Loc2\Google\Chrome\User Data\Default\Bookmarks" -Raw) -eq 'pc2-empty') 'restore -WhatIf changed nothing'
        Assert-That (-not (Test-Path "$($env:LINK2ONEDRIVE_PROGRAMDATA)\Link2OneDrive\Identity\TESTPC2.pc")) 'restore -WhatIf wrote no identity'

        $r = Invoke-Script $Exe 'Restore-Backup_v2.ps1' $skip
        Assert-That ($r.Code -eq 0) "restore exit 0 (got $($r.Code))"
        Assert-That ((Get-Content "$Roam2\Microsoft\Signatures\Work_files\logo.png" -Raw) -eq 'img') 'signatures restored'
        Assert-That ((Get-Content "$Loc2\Google\Chrome\User Data\Default\Bookmarks" -Raw) -eq 'chrome-default') 'Chrome Default restored'
        Assert-That ((Get-Content "$Loc2\Microsoft\Edge\User Data\Profile 2\Bookmarks" -Raw) -eq 'edge-p2') 'Edge Profile 2 restored (profile existed)'
        Assert-That (-not (Test-Path "$Loc2\Google\Chrome\User Data\Profile 1")) 'Chrome Profile 1 NOT created (browser has not made it)'
        Assert-That ((Get-Content "$Roam2\Mozilla\Firefox\Profiles\zzz.default-release\places.sqlite" -Raw) -eq 'places-v2') 'Firefox restored into different profile name'
        Assert-That (-not (Test-Path "$Roam2\Mozilla\Firefox\Profiles\zzz.default-release\places.sqlite-shm")) 'stale Firefox -shm removed'
        Assert-That ((Get-Content "$Loc2\Packages\Microsoft.MicrosoftStickyNotes_8wekyb3d8bbwe\LocalState\plum.sqlite" -Raw) -eq 'sticky') 'Sticky Notes restored'
        Assert-That ((Get-Content "$Roam2\Microsoft\Windows\Recent\AutomaticDestinations\f01b4d95cf55d32a.automaticDestinations-ms" -Raw) -eq 'qa') 'Quick Access restored'
        Assert-That (Test-Path "$($env:LINK2ONEDRIVE_PROGRAMDATA)\Link2OneDrive\Identity\TESTPC2.pc") 'PC2 identity written after clean restore'

        # ---- 6. guards after restore --------------------------------------------------
        Write-Host ' guards'
        $r = Invoke-Script $Exe 'Restore-Backup_v2.ps1' $skip
        Assert-That ($r.Output -match 'nothing to restore') 'second restore is a no-op (identity guard)'
        New-TestFile "$Roam2\Microsoft\Signatures\Different.htm" 'pc2'
        $r = Invoke-Script $Exe 'Create-Backup_v2.ps1' "$skip -OneDriveWaitSeconds 0 -NewOneDriveGraceMinutes 0"
        Assert-That (Test-Path "$bk\Signatures\Different.htm") 'PC2 now backs up after restore'

        # ---- 7. OneDrive missing ------------------------------------------------------
        Write-Host ' OneDrive missing'
        $env:OneDriveCommercial = "$sb\NoSuchOneDrive"
        $r = Invoke-Script $Exe 'Create-Backup_v2.ps1' "$skip -OneDriveWaitSeconds 0 -NewOneDriveGraceMinutes 0"
        Assert-That ($r.Code -eq 2) "exit 2 when OneDrive unavailable (got $($r.Code))"
        Assert-That (-not (Test-Path 'C:\.DONOTDELETE')) 'nothing written to C:\.DONOTDELETE'
    }
    finally {
        Remove-Item -LiteralPath $sb -Recurse -Force -ErrorAction SilentlyContinue
    }
}

$saved = @{}
foreach ($v in 'COMPUTERNAME', 'APPDATA', 'LOCALAPPDATA', 'OneDriveCommercial', 'LINK2ONEDRIVE_PROGRAMDATA') {
    $saved[$v] = [Environment]::GetEnvironmentVariable($v)
}
try {
    if ($Engine -contains 'PS51') {
        $exe = (Get-Command powershell.exe -ErrorAction SilentlyContinue).Source
        if ($exe) { Test-Engine 'Windows PowerShell 5.1' $exe } else { Write-Warning 'powershell.exe not found - skipped' }
    }
    if ($Engine -contains 'PS7') {
        $exe = (Get-Command pwsh.exe -ErrorAction SilentlyContinue).Source
        if ($exe) { Test-Engine 'PowerShell 7' $exe } else { Write-Warning 'pwsh.exe not found - skipped' }
    }
}
finally {
    foreach ($k in $saved.Keys) { [Environment]::SetEnvironmentVariable($k, $saved[$k]) }
}

Write-Host "`n$($script:Pass) passed, $($script:Fail) failed" -ForegroundColor $(if ($script:Fail) { 'Red' } else { 'Green' })
if ($script:Fail) { exit 1 }
