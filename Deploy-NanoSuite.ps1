#Requires -Version 5.1
<#
    Deploy-NanoSuite.ps1
    Orchestrator for Nanosoft nanoCAD and ModelStudioCS deployment.

    Parameters:
        -Products           Product keys from config. If specified, interactive selection is skipped.
        -Mode               DryRun (default) or Execute.
        -ConfigPath         Path to deploy.config.json (default: alongside this script).
        -SkipNanoCad        If set, nanoCAD deployment is skipped (and hidden from interactive selection).
        -NonInteractive     Skip selection entirely and use all products from config.
#>
[CmdletBinding()]
param(
    [string[]]$Products = @(),
    [ValidateSet('DryRun','Execute')]
    [string]$Mode,
    [ValidateNotNullOrEmpty()]
    [string]$ConfigPath = (Join-Path $PSScriptRoot 'deploy.config.json'),
    [switch]$SkipNanoCad,
    [switch]$NonInteractive
)

$ErrorActionPreference = 'Stop'

$exitCode          = 0
$transcriptStarted = $false
$config            = $null
$results           = [System.Collections.Generic.List[object]]::new()
if (-not $Mode)    { $Mode = 'DryRun' }

try {
    Import-Module (Join-Path $PSScriptRoot 'NanoSuite.Deploy.psm1') -Force

    $config = Read-DeployConfig -Path $ConfigPath
    if (-not $PSBoundParameters.ContainsKey('Mode')) {
        if ($null -ne $config.PSObject.Properties['mode'] -and $config.mode) {
            $Mode = $config.mode
        }
    }
    Test-Prerequisites -Config $config

    $logTs = Get-Date -Format 'yyyyMMdd_HHmmss'
    $transcriptPath = Join-Path $config.paths.logDir ("deploy_{0}_{1}_{2}.log" -f $env:COMPUTERNAME, $logTs, $Mode.ToLower())
    Start-Transcript -Path $transcriptPath | Out-Null
    $transcriptStarted = $true

    $selection = if ($Products.Count -gt 0) {
        [PSCustomObject]@{
            Products       = @($config.products | Where-Object { $_.key -in $Products })
            InstallNanoCad = (-not $SkipNanoCad)
        }
    }
    elseif ($NonInteractive) {
        [PSCustomObject]@{
            Products       = @($config.products)
            InstallNanoCad = (-not $SkipNanoCad)
        }
    }
    else {
        Select-DeployProducts -Config $config -IncludeNanoCadOption:(-not $SkipNanoCad)
    }

    $selected       = @($selection.Products)
    $installNanoCad = [bool]$selection.InstallNanoCad

    if ($selected.Count -eq 0 -and -not $installNanoCad) {
        throw 'No products and no nanoCAD selected for installation.'
    }

    Write-Host ''
    if ($selected.Count -gt 0) {
        Write-Host ("Products: {0}" -f (($selected | ForEach-Object { $_.key }) -join ', '))
    }
    else {
        Write-Host 'Products: (none)'
    }
    Write-Host ("Mode:     {0}" -f $Mode)
    Write-Host ("NanoCAD:  {0}" -f $(if ($installNanoCad) { 'included' } else { 'skipped' }))

    if ($installNanoCad) {
        Install-NanoCad -Config $config -Mode $Mode -Results $results
    }

    foreach ($p in $selected) {
        Install-ModelStudioProduct -Product $p -Config $config -Mode $Mode -Results $results
    }
}
catch {
    $exitCode = 1
    $errMsg = $_.Exception.Message
    Write-Host ''
    Write-Host "UNHANDLED ERROR: $errMsg" -ForegroundColor Red
    try {
        Add-Result -Results $results -Stage 'Orchestrator' -Status 'Failed' -Message $errMsg
    }
    catch {
        Write-Host "Failed to record error: $($_.Exception.Message)" -ForegroundColor Red
    }
}
finally {
    if ($config) {
        try {
            Write-DeploySummary -Results $results -Mode $Mode -LogDir $config.paths.logDir
        }
        catch {
            Write-Host "Failed to write summary: $($_.Exception.Message)" -ForegroundColor Red
        }
    }
    if ($transcriptStarted) {
        try { Stop-Transcript | Out-Null } catch { }
    }
}

exit $exitCode