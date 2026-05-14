<#
.SYNOPSIS
    Installs required PowerShell modules into the project Modules folder.
.DESCRIPTION
    Checks each required module and version. If missing from the local Modules
    folder, downloads and installs it there. Run manually when setting up a new
    machine or restoring missing modules.
.NOTES
    Run as Administrator if Save-Module requires it.
    Target: PowerShell 5.1
#>

$ErrorActionPreference = 'Stop'

$modulesPath = Join-Path $PSScriptRoot '..\Modules'

if (-not (Test-Path $modulesPath)) {
    New-Item -Path $modulesPath -ItemType Directory -Force | Out-Null
}

# Required modules with exact versions
$requiredModules = @(
    @{ Name = 'Microsoft.Graph.Authentication';                Version = '2.35.1' }
    @{ Name = 'Microsoft.Graph.Users';                         Version = '2.35.1' }
    @{ Name = 'Microsoft.Graph.Groups';                        Version = '2.35.1' }
    @{ Name = 'Microsoft.Graph.Identity.DirectoryManagement';  Version = '2.35.1' }
    @{ Name = 'Microsoft.Graph.Identity.SignIns';              Version = '2.35.1' }
    @{ Name = 'Microsoft.Graph.DeviceManagement';              Version = '2.35.1' }
    @{ Name = 'Microsoft.Graph.DeviceManagement.Actions';      Version = '2.25.0' }
    @{ Name = 'Microsoft.Graph.DeviceManagement.Administration'; Version = '2.35.1' }
    @{ Name = 'Microsoft.Graph.DeviceManagement.Enrollment';   Version = '2.35.1' }
    @{ Name = 'Microsoft.Graph.Intune';                        Version = '6.1907.1.0' }
    @{ Name = 'WindowsAutoPilotIntune';                        Version = '5.7' }
)

$installed = 0
$skipped   = 0
$failed    = 0

foreach ($mod in $requiredModules) {
    $name    = $mod.Name
    $version = $mod.Version
    $modDir  = Join-Path $modulesPath "$name\$version"

    if (Test-Path $modDir) {
        Write-Host "  [OK] $name $version - already installed" -ForegroundColor Green
        $skipped++
        continue
    }

    Write-Host "  [..] $name $version - downloading..." -ForegroundColor Yellow -NoNewline
    try {
        Save-Module -Name $name -RequiredVersion $version -Path $modulesPath -Force
        Write-Host "`r  [OK] $name $version - installed successfully" -ForegroundColor Green
        $installed++
    }
    catch {
        Write-Host "`r  [FAIL] $name $version - $($_.Exception.Message)" -ForegroundColor Red
        $failed++
    }
}

Write-Host ""
Write-Host "Done. Installed: $installed | Already present: $skipped | Failed: $failed" -ForegroundColor Cyan

if ($failed -gt 0) {
    Write-Host "Some modules failed to install. Try running as Administrator." -ForegroundColor Yellow
}
