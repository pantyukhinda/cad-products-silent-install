# NanoSuite.Deploy.psm1
# Deployment module for Nanosoft nanoCAD and ModelStudioCS automation.
# All code, comments and log messages in English.
# Russian characters appear only in data values (paths, ISO names) loaded from JSON.

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Add-Result {
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [System.Collections.Generic.List[object]]$Results,
        [string]$Product = '',
        [Parameter(Mandatory)] [ValidateNotNullOrEmpty()] [string]$Stage,
        [Parameter(Mandatory)] [ValidateSet('Success','Skipped','Warning','Failed')] [string]$Status,
        [Nullable[int]]$ExitCode = $null,
        [string]$Message = '',
        [bool]$RebootRequired = $false
    )
    $Results.Add([PSCustomObject]@{
        Timestamp      = (Get-Date).ToString('s')
        Product        = $Product
        Stage          = $Stage
        Status         = $Status
        ExitCode       = $ExitCode
        RebootRequired = $RebootRequired
        Message        = $Message
    })

    switch ($Status) {
        'Success' {
            Write-Host ("  [OK]       {0}" -f $Stage) -ForegroundColor Green
        }
        'Skipped' {
            Write-Host ("  [DRY-RUN]  {0}" -f $Stage) -ForegroundColor DarkGray
            if ($Message) { Write-Host ("             {0}" -f $Message) -ForegroundColor DarkGray }
        }
        'Warning' {
            Write-Host ("  [WARN]     {0}: {1}" -f $Stage, $Message) -ForegroundColor Yellow
        }
        'Failed' {
            Write-Host ("  [FAILED]   {0}: {1}" -f $Stage, $Message) -ForegroundColor Red
        }
    }
}

function Add-DefaultProperty {
    param(
        [Parameter(Mandatory)] $Object,
        [Parameter(Mandatory)] [string]$Name,
        $Value = $null
    )
    if ($null -eq $Object.PSObject.Properties[$Name]) {
        $Object | Add-Member -NotePropertyName $Name -NotePropertyValue $Value -Force
    }
}

function Read-DeployConfig {
    param([Parameter(Mandatory)] [ValidateNotNullOrEmpty()] [string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) {
        throw "Config file not found: $Path"
    }
    $raw = Get-Content -LiteralPath $Path -Raw -Encoding UTF8
    $cfg = $raw | ConvertFrom-Json
    if (-not $cfg.paths)    { throw 'Config: missing "paths" section.' }
    if (-not $cfg.products) { throw 'Config: missing "products" section.' }

    Add-DefaultProperty -Object $cfg -Name 'mode' -Value 'DryRun'
    Add-DefaultProperty -Object $cfg.paths -Name 'nanoCadSetup'        -Value $null
    Add-DefaultProperty -Object $cfg.paths -Name 'nanoCadInstallDir'   -Value $null
    Add-DefaultProperty -Object $cfg.paths -Name 'nanoCadSettingsFile' -Value $null

    $i = 0
    foreach ($p in $cfg.products) {
        $i++
        foreach ($required in @('key','isoPattern','spIsoPattern','serialKey','subscriptionKey','installDir','displayName')) {
            if ($null -eq $p.PSObject.Properties[$required]) {
                throw ("Config: product #{0} is missing required field '{1}'." -f $i, $required)
            }
        }
        Add-DefaultProperty -Object $p -Name 'isoInstallSubdir'      -Value $null
        Add-DefaultProperty -Object $p -Name 'spFolderBase'          -Value $null
        Add-DefaultProperty -Object $p -Name 'msiName'               -Value $null
        Add-DefaultProperty -Object $p -Name 'msiRelativePath'       -Value $null
        Add-DefaultProperty -Object $p -Name 'mspFileName'           -Value $null
        Add-DefaultProperty -Object $p -Name 'settingsFileName'      -Value $null
        Add-DefaultProperty -Object $p -Name 'installEnablerLibrary' -Value $false
    }

    return $cfg
}

function Test-Prerequisites {
    param([Parameter(Mandatory)] [ValidateNotNull()] [object]$Config)

    $isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    if (-not $isAdmin) { throw 'Script must be run with administrator rights.' }

    if ($PSVersionTable.PSVersion.Major -lt 5) {
        throw 'PowerShell 5.1 or later is required.'
    }

    if (-not (Test-Path -LiteralPath $Config.paths.isoShare)) {
        throw "ISO share is not accessible: $($Config.paths.isoShare)"
    }

    if (-not (Test-Path -LiteralPath $Config.paths.logDir)) {
        New-Item -ItemType Directory -Path $Config.paths.logDir -Force | Out-Null
    }
}

function Mount-IsoAndGetPath {
    param([Parameter(Mandatory)] [ValidateNotNullOrEmpty()] [string]$IsoPath)

    if (-not (Test-Path -LiteralPath $IsoPath -PathType Leaf)) {
        throw "ISO file not found or unavailable: $IsoPath"
    }

    $mountResult = $null
    try {
        # In Windows PowerShell 5.1 Mount-DiskImage has no -DriveLetter parameter.
        # Do not pass -NoDriveLetter: Windows will assign a free drive letter automatically.
        $mountResult = Mount-DiskImage -ImagePath $IsoPath -PassThru -ErrorAction Stop
        $volume = $mountResult | Get-Volume -ErrorAction Stop
        if (-not $volume) { throw "Failed to retrieve volume for $IsoPath" }

        $letter = $volume.DriveLetter
        if ([string]::IsNullOrWhiteSpace($letter)) {
            throw "Mounted ISO did not receive a drive letter. Free a drive letter and retry: $IsoPath"
        }
        $volumePath = "${letter}:\"
        return [PSCustomObject]@{
            MountResult = $mountResult
            VolumePath  = $volumePath
            IsoPath     = $IsoPath
            DriveLetter = $letter
        }
    }
    catch {
        if ($mountResult) {
            Dismount-DiskImage -ImagePath $IsoPath -ErrorAction SilentlyContinue | Out-Null
        }
        throw
    }
}

function Dismount-IsoSafe {
    param([Parameter(Mandatory)] [ValidateNotNullOrEmpty()] [string]$IsoPath)
    Dismount-DiskImage -ImagePath $IsoPath -ErrorAction Stop | Out-Null
}

function Find-SpFolder {
    param(
        [Parameter(Mandatory)] [ValidateNotNullOrEmpty()] [string]$VolumePath,
        [Parameter(Mandatory)] [ValidateNotNullOrEmpty()] [string]$FolderBase
    )
    $installDir = Join-Path $VolumePath 'Install'
    if (-not (Test-Path -LiteralPath $installDir)) {
        throw "Install folder not found in ISO: $installDir"
    }
    $pattern = "$FolderBase Service Pack *"
    $folders = @(Get-ChildItem -LiteralPath $installDir -Directory -Filter $pattern -ErrorAction SilentlyContinue)
    if ($folders.Count -eq 0) { throw "Service Pack folder not found (pattern: '$pattern') in $installDir" }
    if ($folders.Count -gt 1) { throw "Multiple Service Pack folders match '$pattern' in $installDir" }
    return $folders[0].FullName
}

function Invoke-MsiExec {
    param(
        [Parameter(Mandatory)] [ValidateSet('Install','Update')] [string]$Operation,
        [Parameter(Mandatory)] [ValidateNotNullOrEmpty()] [string]$MsiPath,
        [hashtable]$Properties = @{},
        [Parameter(Mandatory)] [ValidateNotNullOrEmpty()] [string]$LogPath,
        [Parameter(Mandatory)] [ValidateNotNullOrEmpty()] [string]$Stage,
        [string]$Product = '',
        [Parameter(Mandatory)] [ValidateSet('DryRun','Execute')] [string]$Mode,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [System.Collections.Generic.List[object]]$Results
    )

    if (-not (Test-Path -LiteralPath $MsiPath)) {
        Add-Result -Results $Results -Product $Product -Stage $Stage -Status 'Failed' -Message "MSI/MSP not found: $MsiPath"
        return
    }

    $argList = @()
    if ($Operation -eq 'Install') {
        $argList += '/i'
        $argList += "`"$MsiPath`""
        foreach ($k in $Properties.Keys) {
            $argList += "$k=`"$($Properties[$k])`""
        }
    } else {
        $argList += '/update'
        $argList += "`"$MsiPath`""
    }
    $argList += '/quiet'
    $argList += '/norestart'
    $argList += '/l*v'
    $argList += "`"$LogPath`""

    if ($Mode -eq 'DryRun') {
        Add-Result -Results $Results -Product $Product -Stage $Stage -Status 'Skipped' -Message ("WOULD RUN: msiexec {0}" -f ($argList -join ' '))
        return
    }

    $logDir = Split-Path -Parent $LogPath
    if ($logDir -and -not (Test-Path -LiteralPath $logDir)) {
        New-Item -ItemType Directory -Path $logDir -Force | Out-Null
    }

    Write-Host ("  Executing: msiexec {0}" -f ($argList -join ' ')) -ForegroundColor Cyan
    $proc = Start-Process -FilePath 'msiexec.exe' -ArgumentList $argList -Wait -PassThru -NoNewWindow
    $code = $proc.ExitCode

    switch ($code) {
        0    { Add-Result -Results $Results -Product $Product -Stage $Stage -Status 'Success' -ExitCode 0    -Message "Completed: $MsiPath" }
        3010 { Add-Result -Results $Results -Product $Product -Stage $Stage -Status 'Warning' -ExitCode 3010 -RebootRequired $true -Message 'Completed, reboot required' }
        1641 { Add-Result -Results $Results -Product $Product -Stage $Stage -Status 'Warning' -ExitCode 1641 -RebootRequired $true -Message 'Completed, reboot initiated' }
        default {
            Add-Result -Results $Results -Product $Product -Stage $Stage -Status 'Failed' -ExitCode $code -Message "msiexec exit code $code"
        }
    }
}

function Get-ServicePackIsos {
    param(
        [Parameter(Mandatory)] [ValidateNotNullOrEmpty()] [string]$ShareRoot,
        [Parameter(Mandatory)] [ValidateNotNullOrEmpty()] [string]$Pattern
    )
    $isos = @(Get-ChildItem -LiteralPath $ShareRoot -Filter $Pattern -File -ErrorAction SilentlyContinue)
    if ($isos.Count -eq 0) { return @() }

    $parsed = @()
    foreach ($iso in $isos) {
        if ($iso.BaseName -match '_(\d{8})_(\d{4})$') {
            try {
                $dt = [datetime]::ParseExact(($Matches[1] + $Matches[2]), 'yyyyMMddHHmm', $null)
                $parsed += [PSCustomObject]@{ Iso = $iso; Timestamp = $dt }
            }
            catch {
                Write-Warning "Cannot parse timestamp from ISO name: $($iso.Name)"
            }
        }
        else {
            Write-Warning "ISO name does not match yyyyMMdd_HHmm pattern: $($iso.Name)"
        }
    }
    return @($parsed | Sort-Object Timestamp)
}

function Copy-FileSafe {
    param(
        [Parameter(Mandatory)] [ValidateNotNullOrEmpty()] [string]$Source,
        [Parameter(Mandatory)] [ValidateNotNullOrEmpty()] [string]$DestinationDir,
        [Parameter(Mandatory)] [ValidateNotNullOrEmpty()] [string]$Stage,
        [string]$Product = '',
        [Parameter(Mandatory)] [ValidateSet('DryRun','Execute')] [string]$Mode,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [System.Collections.Generic.List[object]]$Results
    )
    if (-not (Test-Path -LiteralPath $Source)) {
        Add-Result -Results $Results -Product $Product -Stage $Stage -Status 'Failed' -Message "Source file not found: $Source"
        return
    }

    if ($Mode -eq 'DryRun') {
        $destExists = Test-Path -LiteralPath $DestinationDir
        $msg = "WOULD COPY: $Source -> $DestinationDir"
        if (-not $destExists) { $msg += ' (destination does not exist yet; will be created by installer)' }
        Add-Result -Results $Results -Product $Product -Stage $Stage -Status 'Skipped' -Message $msg
        return
    }

    if (-not (Test-Path -LiteralPath $DestinationDir)) {
        New-Item -ItemType Directory -Path $DestinationDir -Force | Out-Null
    }
    $destFile = Join-Path $DestinationDir (Split-Path -Leaf $Source)
    Copy-Item -LiteralPath $Source -Destination $destFile -Force
    Add-Result -Results $Results -Product $Product -Stage $Stage -Status 'Success' -Message "Copied: $Source -> $destFile"
}

function Invoke-NanoCadSetup {
    param(
        [Parameter(Mandatory)] [ValidateNotNullOrEmpty()] [string]$SetupPath,
        [Parameter(Mandatory)] [ValidateSet('DryRun','Execute')] [string]$Mode,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [System.Collections.Generic.List[object]]$Results
    )

    if (-not (Test-Path -LiteralPath $SetupPath -PathType Leaf)) {
        Add-Result -Results $Results -Product 'nanoCAD' -Stage 'Locate setup.exe' -Status 'Failed' -Message "setup.exe not found: $SetupPath"
        return
    }
    Add-Result -Results $Results -Product 'nanoCAD' -Stage 'Locate setup.exe' -Status 'Success' -Message $SetupPath

    # /i is required for nanoCAD setup.exe to perform installation silently.
    $argList = @('/i', '/quiet', '/norestart')

    if ($Mode -eq 'DryRun') {
        Add-Result -Results $Results -Product 'nanoCAD' -Stage 'Install nanoCAD' -Status 'Skipped' -Message ("WOULD RUN: {0} {1}" -f $SetupPath, ($argList -join ' '))
        return
    }

    Write-Host ("  Executing: {0} {1}" -f $SetupPath, ($argList -join ' ')) -ForegroundColor Cyan
    $proc = Start-Process -FilePath $SetupPath -ArgumentList $argList -Wait -PassThru -NoNewWindow
    $code = $proc.ExitCode

    switch ($code) {
        0    { Add-Result -Results $Results -Product 'nanoCAD' -Stage 'Install nanoCAD' -Status 'Success' -ExitCode 0    -Message 'Completed' }
        3010 { Add-Result -Results $Results -Product 'nanoCAD' -Stage 'Install nanoCAD' -Status 'Warning' -ExitCode 3010 -RebootRequired $true -Message 'Completed, reboot required' }
        1641 { Add-Result -Results $Results -Product 'nanoCAD' -Stage 'Install nanoCAD' -Status 'Warning' -ExitCode 1641 -RebootRequired $true -Message 'Completed, reboot initiated' }
        default {
            Add-Result -Results $Results -Product 'nanoCAD' -Stage 'Install nanoCAD' -Status 'Warning' -ExitCode $code -Message ("setup.exe exit code {0}; possibly already installed or install failed (non-fatal by design, check vendor logs)" -f $code)
        }
    }
}

function Install-NanoCad {
    param(
        [Parameter(Mandatory)] [ValidateNotNull()] [object]$Config,
        [Parameter(Mandatory)] [ValidateSet('DryRun','Execute')] [string]$Mode,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [System.Collections.Generic.List[object]]$Results
    )

    Write-Host ''
    Write-Host '=========================================='
    Write-Host 'Product: nanoCAD'
    Write-Host ("Mode:    {0}" -f $Mode)
    Write-Host '=========================================='

    $setupPath    = $Config.paths.nanoCadSetup
    $installDir   = $Config.paths.nanoCadInstallDir
    $settingsFile = $Config.paths.nanoCadSettingsFile

    if (-not $setupPath -or -not $installDir -or -not $settingsFile) {
        Add-Result -Results $Results -Product 'nanoCAD' -Stage 'Config validation' -Status 'Failed' -Message 'nanoCadSetup / nanoCadInstallDir / nanoCadSettingsFile must be set in config when nanoCAD deployment is enabled.'
        return
    }

    Invoke-NanoCadSetup -SetupPath $setupPath -Mode $Mode -Results $Results

    Copy-FileSafe `
        -Source         $settingsFile `
        -DestinationDir $installDir `
        -Stage          'Copy ProfUser.ini' `
        -Product        'nanoCAD' `
        -Mode           $Mode `
        -Results        $Results
}

function Get-InstalledModelStudioProducts {
    param([Parameter(Mandatory)] [ValidateNotNull()] [object]$Config)

    $root = $Config.paths.modelStudioRoot
    if (-not (Test-Path -LiteralPath $root)) { return @() }

    $installed = @()
    foreach ($p in $Config.products) {
        $dir = Join-Path $root $p.installDir
        if (Test-Path -LiteralPath $dir) { $installed += $p.key }
    }
    return $installed
}

function Get-AvailableModelStudioProducts {
    param([Parameter(Mandatory)] [ValidateNotNull()] [object]$Config)

    $available = @()
    foreach ($p in $Config.products) {
        $iso = @(Get-ChildItem -LiteralPath $Config.paths.isoShare -Filter $p.isoPattern -File -ErrorAction SilentlyContinue)
        if ($iso.Count -gt 0) { $available += $p.key }
    }
    return $available
}

function Select-DeployProducts {
    param(
        [Parameter(Mandatory)] [ValidateNotNull()] [object]$Config,
        [bool]$IncludeNanoCadOption = $true
    )

    $installed = @(Get-InstalledModelStudioProducts -Config $Config)
    $available = @(Get-AvailableModelStudioProducts -Config $Config)

    $rows = @()

    if ($IncludeNanoCadOption) {
        $nanoCadConfigured = [bool]($Config.paths.nanoCadSetup -and $Config.paths.nanoCadInstallDir -and $Config.paths.nanoCadSettingsFile)
        $nanoCadInstalled  = $false
        if ($Config.paths.nanoCadInstallDir -and (Test-Path -LiteralPath $Config.paths.nanoCadInstallDir)) {
            $nanoCadInstalled = $true
        }
        $rows += [PSCustomObject]@{
            Key         = 'NANOCAD'
            Product     = 'nanoCAD'
            Installed   = $nanoCadInstalled
            Available   = $nanoCadConfigured
            PreSelected = $nanoCadInstalled
            IsNanoCad   = $true
        }
    }

    foreach ($p in $Config.products) {
        $rows += [PSCustomObject]@{
            Key         = $p.key
            Product     = $p.displayName
            Installed   = ($p.key -in $installed)
            Available   = ($p.key -in $available)
            PreSelected = ($p.key -in $installed)
            IsNanoCad   = $false
        }
    }

    Write-Host ''
    Write-Host '=========================================='
    Write-Host 'PRODUCT SELECTION'
    Write-Host '=========================================='
    $rows | Select-Object Product, Key, Installed, Available | Format-Table -AutoSize | Out-String | Write-Host

    Write-Host ''
    Write-Host 'Preselected: only products already installed on this machine.' -ForegroundColor Cyan
    Write-Host 'Commands:' -ForegroundColor Cyan
    Write-Host '  N,M,K      - add products by number (e.g. 3,5)' -ForegroundColor Cyan
    Write-Host '  -N         - exclude product by number (e.g. -6)' -ForegroundColor Cyan
    Write-Host '  all / none - select all / clear all' -ForegroundColor Cyan
    Write-Host '  install    - confirm selection and start installation' -ForegroundColor Cyan

    $selectedKeys = @($rows | Where-Object { $_.PreSelected } | ForEach-Object { $_.Key })
    $confirmed = $false

    for ($attempt = 1; $attempt -le 50; $attempt++) {
        Write-Host ''
        if ($selectedKeys.Count -eq 0) {
            Write-Host '  (nothing selected)' -ForegroundColor Yellow
        }
        for ($i = 0; $i -lt $rows.Count; $i++) {
            $marker = if ($rows[$i].Key -in $selectedKeys) { '[x]' } else { '[ ]' }
            $tag = if ($rows[$i].Installed) { 'installed' } elseif ($rows[$i].Available) { 'available' } else { 'not configured' }
            Write-Host ("  {0,2}. {1} {2} ({3}) - {4}" -f ($i + 1), $marker, $rows[$i].Product, $rows[$i].Key, $tag)
        }

        $userInput = Read-Host 'Your selection (type "install" to confirm)'
        if ([string]::IsNullOrWhiteSpace($userInput)) {
            Write-Host 'Type "install" to confirm, or enter numbers/-numbers to change selection.' -ForegroundColor Yellow
            continue
        }

        $userInput = $userInput.Trim().ToLower()
        if ($userInput -eq 'install') { $confirmed = $true; break }
        if ($userInput -eq 'all')  { $selectedKeys = @($rows | ForEach-Object { $_.Key }); Write-Host 'Selection updated: all.' -ForegroundColor Green; continue }
        if ($userInput -eq 'none') { $selectedKeys = @(); Write-Host 'Selection updated: none.' -ForegroundColor Green; continue }

        $tokens = $userInput -split '[,\s]+' | Where-Object { $_ }
        $newSet = [System.Collections.Generic.List[string]]::new()
        foreach ($k in $selectedKeys) { $newSet.Add($k) }

        $parsedOk = $true
        foreach ($t in $tokens) {
            $exclude = $t.StartsWith('-')
            $numStr = $t.TrimStart('-')
            if (-not ($numStr -match '^\d+$')) {
                Write-Host ("Invalid token: {0}" -f $t) -ForegroundColor Red
                $parsedOk = $false
                break
            }
            $idx = [int]$numStr - 1
            if ($idx -lt 0 -or $idx -ge $rows.Count) {
                Write-Host ("Out of range: {0}" -f $numStr) -ForegroundColor Red
                $parsedOk = $false
                break
            }
            $key = $rows[$idx].Key
            if ($exclude) {
                if ($newSet.Contains($key)) { $newSet.Remove($key) | Out-Null }
            }
            else {
                if (-not $newSet.Contains($key)) { $newSet.Add($key) }
            }
        }

        if ($parsedOk) {
            $selectedKeys = @($newSet)
            Write-Host 'Selection updated.' -ForegroundColor Green
        }
        else {
            Write-Host 'Please try again.' -ForegroundColor Yellow
        }
    }

    if (-not $confirmed) {
        throw 'Product selection was not confirmed (no "install" typed within 50 attempts).'
    }

    $installNanoCad    = ('NANOCAD' -in $selectedKeys)
    $selectedProdKeys  = @($selectedKeys | Where-Object { $_ -ne 'NANOCAD' })

    return [PSCustomObject]@{
        Products       = @($Config.products | Where-Object { $_.key -in $selectedProdKeys })
        InstallNanoCad = $installNanoCad
    }
}

function Install-ModelStudioProduct {
    param(
        [Parameter(Mandatory)] [ValidateNotNull()] [object]$Product,
        [Parameter(Mandatory)] [ValidateNotNull()] [object]$Config,
        [Parameter(Mandatory)] [ValidateSet('DryRun','Execute')] [string]$Mode,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [System.Collections.Generic.List[object]]$Results
    )

    $prodName = $Product.displayName
    Write-Host ''
    Write-Host '=========================================='
    Write-Host ("Product: {0} ({1})" -f $prodName, $Product.key)
    Write-Host ("Mode:    {0}" -f $Mode)
    Write-Host '=========================================='

    # --- 1. Locate main ISO ---
    $mainIsos = @(Get-ChildItem -LiteralPath $Config.paths.isoShare -Filter $Product.isoPattern -File -ErrorAction SilentlyContinue)
    if ($mainIsos.Count -eq 0) {
        Add-Result -Results $Results -Product $prodName -Stage 'Locate main ISO' -Status 'Failed' -Message ("No ISO matching '{0}' in {1}" -f $Product.isoPattern, $Config.paths.isoShare)
        return
    }
    if ($mainIsos.Count -gt 1) {
        Write-Warning ("Multiple main ISOs found for {0}: {1}" -f $Product.key, ($mainIsos.Name -join ', '))
    }
    $mainIso = $mainIsos | Sort-Object LastWriteTime -Descending | Select-Object -First 1
    Add-Result -Results $Results -Product $prodName -Stage 'Locate main ISO' -Status 'Success' -Message $mainIso.FullName

    # --- 2. Mount main ISO, install main MSI + Enabler + Library ---
    $mainInstallFailed = $false
    $isoInfo = $null
    try {
        $isoInfo = Mount-IsoAndGetPath -IsoPath $mainIso.FullName
        Add-Result -Results $Results -Product $prodName -Stage 'Mount main ISO' -Status 'Success' -Message $isoInfo.VolumePath

        if ($Product.msiRelativePath) {
            $mainMsi = Join-Path $isoInfo.VolumePath $Product.msiRelativePath
        }
        else {
            $mainMsi = Join-Path (Join-Path $isoInfo.VolumePath 'Install') (Join-Path $Product.isoInstallSubdir $Product.msiName)
        }

        $props = @{
            USERNAME        = $Config.license.userName
            COMPANYNAME     = $Config.license.companyName
            SERIALKEY       = $Product.serialKey
            SERIALNUMBER    = $Product.serialKey
            SUBSCRIPTIONKEY = $Product.subscriptionKey
        }

        $logTs = Get-Date -Format 'yyyyMMdd_HHmmss'
        $mainLog = Join-Path $Config.paths.logDir ("msi_{0}_main_{1}.log" -f $Product.key, $logTs)

        $countBefore = $Results.Count
        Invoke-MsiExec -Operation 'Install' -MsiPath $mainMsi -Properties $props -LogPath $mainLog -Stage 'Install main MSI' -Product $prodName -Mode $Mode -Results $Results

        if ($Results.Count -gt $countBefore -and $Results[$Results.Count - 1].Status -eq 'Failed') {
            $mainInstallFailed = $true
        }

        if (-not $mainInstallFailed -and $Product.installEnablerLibrary) {
            $enablerMsi = Join-Path $isoInfo.VolumePath $Config.common.enablerMsiRelative
            $enablerLog = Join-Path $Config.paths.logDir ("msi_{0}_enabler_{1}.log" -f $Product.key, $logTs)
            Invoke-MsiExec -Operation 'Install' -MsiPath $enablerMsi -LogPath $enablerLog -Stage 'Install Enabler' -Product $prodName -Mode $Mode -Results $Results

            $libraryMsi = Join-Path $isoInfo.VolumePath $Config.common.libraryMsiRelative
            $libraryLog = Join-Path $Config.paths.logDir ("msi_{0}_library_{1}.log" -f $Product.key, $logTs)
            Invoke-MsiExec -Operation 'Install' -MsiPath $libraryMsi -LogPath $libraryLog -Stage 'Install Library' -Product $prodName -Mode $Mode -Results $Results
        }
    }
    catch {
        Add-Result -Results $Results -Product $prodName -Stage 'Main ISO processing' -Status 'Failed' -Message $_.Exception.Message
        $mainInstallFailed = $true
    }
    finally {
        if ($isoInfo) {
            try {
                Dismount-IsoSafe -IsoPath $isoInfo.IsoPath
                Add-Result -Results $Results -Product $prodName -Stage 'Dismount main ISO' -Status 'Success' -Message $isoInfo.IsoPath
            }
            catch {
                Add-Result -Results $Results -Product $prodName -Stage 'Dismount main ISO' -Status 'Failed' -Message $_.Exception.Message
            }
        }
    }

    if ($mainInstallFailed) {
        Add-Result -Results $Results -Product $prodName -Stage 'Skip remaining steps' -Status 'Warning' -Message 'Main MSI step failed; skipping Enabler/Library, Service Packs and product settings for this product.'
        return
    }

    # --- 3. Service Packs in date order ---
    $spList = @(Get-ServicePackIsos -ShareRoot $Config.paths.isoShare -Pattern $Product.spIsoPattern)
    if ($spList.Count -eq 0) {
        Add-Result -Results $Results -Product $prodName -Stage 'Locate Service Packs' -Status 'Warning' -Message ("No Service Pack ISOs (pattern: {0})" -f $Product.spIsoPattern)
    }
    else {
        Add-Result -Results $Results -Product $prodName -Stage 'Locate Service Packs' -Status 'Success' -Message ("Found {0} SP ISO(s): {1}" -f $spList.Count, (($spList | ForEach-Object { $_.Iso.Name }) -join ', '))

        $spIndex = 0
        foreach ($sp in $spList) {
            $spIndex++
            $spIsoInfo = $null
            try {
                $spIsoInfo = Mount-IsoAndGetPath -IsoPath $sp.Iso.FullName
                Add-Result -Results $Results -Product $prodName -Stage ("Mount SP{0} ISO" -f $spIndex) -Status 'Success' -Message $spIsoInfo.VolumePath

                $spFolder = Find-SpFolder -VolumePath $spIsoInfo.VolumePath -FolderBase $Product.spFolderBase
                $mspName = if ($Product.mspFileName) { $Product.mspFileName } else { [IO.Path]::ChangeExtension($Product.msiName, '.msp') }
                $productMsp = Join-Path $spFolder $mspName

                $logTs = Get-Date -Format 'yyyyMMdd_HHmmss'
                $mspLog = Join-Path $Config.paths.logDir ("msi_{0}_sp{1}_product_{2}.log" -f $Product.key, $spIndex, $logTs)
                Invoke-MsiExec -Operation 'Update' -MsiPath $productMsp -LogPath $mspLog -Stage ("Apply SP{0} product" -f $spIndex) -Product $prodName -Mode $Mode -Results $Results

                if ($Product.installEnablerLibrary) {
                    $libSpFolder = Find-SpFolder -VolumePath $spIsoInfo.VolumePath -FolderBase $Config.common.librarySpFolderBase
                    $libMsp = Join-Path $libSpFolder 'Library32.msp'
                    $libLog = Join-Path $Config.paths.logDir ("msi_{0}_sp{1}_library_{2}.log" -f $Product.key, $spIndex, $logTs)
                    Invoke-MsiExec -Operation 'Update' -MsiPath $libMsp -LogPath $libLog -Stage ("Apply SP{0} library" -f $spIndex) -Product $prodName -Mode $Mode -Results $Results
                }
            }
            catch {
                Add-Result -Results $Results -Product $prodName -Stage ("SP{0}" -f $spIndex) -Status 'Failed' -Message $_.Exception.Message
            }
            finally {
                if ($spIsoInfo) {
                    try {
                        Dismount-IsoSafe -IsoPath $spIsoInfo.IsoPath
                        Add-Result -Results $Results -Product $prodName -Stage ("Dismount SP{0} ISO" -f $spIndex) -Status 'Success' -Message $spIsoInfo.IsoPath
                    }
                    catch {
                        Add-Result -Results $Results -Product $prodName -Stage ("Dismount SP{0} ISO" -f $spIndex) -Status 'Failed' -Message $_.Exception.Message
                    }
                }
            }
        }
    }

    # --- 4. Product settings file ---
    if ($Product.settingsFileName) {
        $source = Join-Path $Config.paths.settingsDir $Product.settingsFileName
        $destDir = Join-Path $Config.paths.modelStudioRoot $Product.installDir

        if (Test-Path -LiteralPath $source) {
            Remove-OtherDirFiles -Directory $destDir -KeepFileName $Product.settingsFileName -Stage 'Remove obsolete .dir files' -Product $prodName -Mode $Mode -Results $Results
        }
        # Copy-FileSafe records Failed if source is missing — do not duplicate that check.
        Copy-FileSafe -Source $source -DestinationDir $destDir -Stage 'Copy product settings' -Product $prodName -Mode $Mode -Results $Results
    }
}


function Remove-OtherDirFiles {
    param(
        [Parameter(Mandatory)] [ValidateNotNullOrEmpty()] [string]$Directory,
        [Parameter(Mandatory)] [ValidateNotNullOrEmpty()] [string]$KeepFileName,
        [Parameter(Mandatory)] [ValidateNotNullOrEmpty()] [string]$Stage,
        [string]$Product = '',
        [Parameter(Mandatory)] [ValidateSet('DryRun','Execute')] [string]$Mode,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [System.Collections.Generic.List[object]]$Results
    )

    if (-not (Test-Path -LiteralPath $Directory)) {
        # Destination directory does not exist yet — nothing to clean up.
        return
    }

    $others = @(Get-ChildItem -LiteralPath $Directory -Filter '*.dir' -File -ErrorAction SilentlyContinue |
                Where-Object { $_.Name -ne $KeepFileName })

    if ($others.Count -eq 0) {
        Add-Result -Results $Results -Product $Product -Stage $Stage -Status 'Success' -Message 'No obsolete .dir files to remove.'
        return
    }

    $names = ($others | ForEach-Object { $_.Name }) -join ', '

    if ($Mode -eq 'DryRun') {
        Add-Result -Results $Results -Product $Product -Stage $Stage -Status 'Skipped' -Message ("WOULD DELETE: {0} in {1}" -f $names, $Directory)
        return
    }

    $deleted = 0
    foreach ($f in $others) {
        try {
            Remove-Item -LiteralPath $f.FullName -Force -ErrorAction Stop
            $deleted++
        }
        catch {
            Add-Result -Results $Results -Product $Product -Stage $Stage -Status 'Failed' -Message ("Failed to delete {0}: {1}" -f $f.FullName, $_.Exception.Message)
            return
        }
    }
    Add-Result -Results $Results -Product $Product -Stage $Stage -Status 'Success' -Message ("Deleted {0} obsolete .dir file(s): {1}" -f $deleted, $names)
}

function Write-DeploySummary {
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [System.Collections.Generic.List[object]]$Results,
        [Parameter(Mandatory)] [ValidateSet('DryRun','Execute')] [string]$Mode,
        [Parameter(Mandatory)] [ValidateNotNullOrEmpty()] [string]$LogDir
    )

    Write-Host ''
    Write-Host '=========================================='
    Write-Host ("SUMMARY ({0})" -f $Mode)
    Write-Host '=========================================='

    if ($Results.Count -eq 0) {
        Write-Host 'No results recorded.'
        return
    }

    foreach ($g in ($Results | Group-Object Status | Sort-Object Name)) {
        Write-Host ("{0,-8}: {1}" -f $g.Name, $g.Count)
    }

    $rebootNeeded = @($Results | Where-Object { $_.RebootRequired })
    if ($rebootNeeded.Count -gt 0) {
        Write-Host ''
        Write-Host 'Reboot required for:' -ForegroundColor Yellow
        $rebootNeeded | ForEach-Object { Write-Host ("  - {0} / {1}" -f $_.Product, $_.Stage) -ForegroundColor Yellow }
    }

    $failed = @($Results | Where-Object { $_.Status -eq 'Failed' })
    if ($failed.Count -gt 0) {
        Write-Host ''
        Write-Host 'Failed stages:' -ForegroundColor Red
        $failed | ForEach-Object { Write-Host ("  - {0} / {1}: {2}" -f $_.Product, $_.Stage, $_.Message) -ForegroundColor Red }
    }

    $ts = Get-Date -Format 'yyyyMMdd_HHmmss'
    $csvPath = Join-Path $LogDir ("summary_{0}_{1}_{2}.csv" -f $env:COMPUTERNAME, $ts, $Mode.ToLower())
    $Results | Export-Csv -Path $csvPath -NoTypeInformation -Encoding UTF8
    Write-Host ''
    Write-Host ("CSV written to: {0}" -f $csvPath)
}

Export-ModuleMember -Function `
    Read-DeployConfig, Test-Prerequisites, `
    Mount-IsoAndGetPath, Dismount-IsoSafe, Find-SpFolder, `
    Invoke-MsiExec, Get-ServicePackIsos, Copy-FileSafe, Remove-OtherDirFiles, `
    Invoke-NanoCadSetup, Install-NanoCad, `
    Get-InstalledModelStudioProducts, Get-AvailableModelStudioProducts, Select-DeployProducts, `
    Install-ModelStudioProduct, Write-DeploySummary, Add-Result, Add-DefaultProperty