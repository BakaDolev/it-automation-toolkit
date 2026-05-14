<#
.SYNOPSIS
    Installs RSAT Active Directory PowerShell tools (Server or Client).
.DESCRIPTION
    Must run as Administrator. On Server: Install-WindowsFeature RSAT-AD-PowerShell.
    On Client (Windows 10/11): Add-WindowsCapability for Rsat.ActiveDirectory.DS-LDS.Tools.
    Progress and status are shown in this window.
#>

$ErrorActionPreference = 'Stop'

function Test-Administrator {
    $currentUser = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($currentUser)
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Write-Status {
    param([string]$Message)
    Write-Host "[$(Get-Date -Format 'HH:mm:ss')] $Message" -ForegroundColor Cyan
}

# --- Require Administrator ---
if (-not (Test-Administrator)) {
    Write-Host 'This script must run as Administrator.' -ForegroundColor Yellow
    Write-Host 'Run as Administrator? [Y] Yes [N] No ' -NoNewline
    $cursorSize = $Host.UI.RawUI.CursorSize
    try { $Host.UI.RawUI.CursorSize = 0 } catch { }
    try {
        do {
            $key = $Host.UI.RawUI.ReadKey('NoEcho')
            $charText = if ($null -ne $key.Character) { [string]$key.Character } else { '' }
            if (-not [string]::IsNullOrWhiteSpace($charText)) {
                $ch = $charText.ToUpperInvariant()
            }
            elseif ([string]$key.Key -match '^[YN]$') {
                $ch = ([string]$key.Key).ToUpperInvariant()
            }
            else {
                $ch = ''
            }
            if ($key.Key -eq 'Escape') { $ch = 'N'; break }
            if ($ch -eq 'Y' -or $ch -eq 'N') { Write-Host $ch; break }
        } while ($true)
    }
    finally {
        try { $Host.UI.RawUI.CursorSize = $cursorSize } catch { }
    }
    if ($ch -eq 'Y') {
        $scriptPath = $MyInvocation.MyCommand.Path
        Start-Process powershell.exe -ArgumentList '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $scriptPath -Verb RunAs
        exit
    }
    Write-Host 'Exiting. Run this script as Administrator to install RSAT.' -ForegroundColor Red
    exit 1
}

Write-Status 'Checking whether this machine is a Server or Client...'
$os = Get-CimInstance -ClassName Win32_OperatingSystem
$productType = $os.ProductType
# 1 = Workstation, 2 = Domain Controller, 3 = Server
$isServer = ($productType -eq 2 -or $productType -eq 3)

if ($isServer) {
    Write-Status 'Detected Windows Server. Installing RSAT AD PowerShell feature...'
    try {
        $result = Install-WindowsFeature -Name RSAT-AD-PowerShell -IncludeAllSubFeature
        if ($result.Success) {
            Write-Status 'RSAT AD PowerShell installed successfully.'
            exit 0
        }
        Write-Host "Install failed: $($result.ExitCode)" -ForegroundColor Red
        exit 1
    }
    catch {
        Write-Host "Error: $_" -ForegroundColor Red
        exit 1
    }
}

# Client (Windows 10/11)
$capName = 'Rsat.ActiveDirectory.DS-LDS.Tools~~~~0.0.1.0'
Write-Status "Detected Windows Client. Checking capability: $capName"
$cap = Get-WindowsCapability -Name $capName -Online -ErrorAction SilentlyContinue
if (-not $cap) {
    Write-Host "Capability not found: $capName" -ForegroundColor Red
    Write-Status 'Listing RSAT capabilities:'
    Get-WindowsCapability -Name 'RSAT*' -Online | Format-Table Name, State -AutoSize
    exit 1
}

if ($cap.State -eq 'Installed') {
    Write-Status 'RSAT Active Directory tools are already installed.'
    exit 0
}

Write-Status 'Installing RSAT Active Directory tools (this can take 30-60 minutes)...'
try {
    $result = Add-WindowsCapability -Name $capName -Online
    Write-Status 'Install completed successfully.'
    if ($result.RestartNeeded) {
        Write-Host 'A restart may be required for changes to take effect.' -ForegroundColor Yellow
    }
    exit 0
}
catch {
    Write-Host "Error: $_" -ForegroundColor Red
    exit 1
}
