<# 
    Core admin framework / UI shell
    - Designed for Windows PowerShell 5.1 (SCCM/RSAT compatibility)
    - Handles:
        * TLS / module path bootstrap
        * First-run credential + config capture
        * Secure credential storage (DPAPI / Export-Clixml)
        * Connection validation (AD / SCCM; Graph/Entra only when $Global:CloudMode -ne 'Off')
        * Retry / clear / exit loop on failures
        * ASCII main menu with placeholders
#>
# Console colors: set once at startup and re-applied after each menu/screen redraw so tasks or modules (e.g. Graph) cannot leave the background as DarkBlue.
function Reset-ConsoleColors {
    $Host.UI.RawUI.BackgroundColor = 'Black'
    $Host.UI.RawUI.ForegroundColor = 'White'
}
Reset-ConsoleColors
Clear-Host

if ($PSVersionTable.PSVersion.Major -ne 5 -or $PSVersionTable.PSEdition -ne 'Desktop') {
    Write-Host 'Warning: This utility is designed for Windows PowerShell 5.1. SCCM and some RSAT features may not function correctly under PowerShell 7+' -ForegroundColor Yellow
}

# --- Ctrl+C safe handling ---
# Register a Windows API handler that intercepts CTRL_C_EVENT before PowerShell or cmd.exe
# can terminate the process. This prevents "Terminate batch job (Y/N)?" from .bat and
# prevents PowerShell from exiting. Combined with TreatControlCAsInput, Ctrl+C becomes a
# regular key character (char code 3) that our key-reading helpers simply ignore, so it
# does not act like a cancel / back-to-menu action.
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public class CtrlCInterceptor {
    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool SetConsoleCtrlHandler(HandlerRoutine handler, bool add);
    public delegate bool HandlerRoutine(uint ctrlType);
    private static HandlerRoutine _handler;
    public static void Register() {
        _handler = new HandlerRoutine(Handler);
        SetConsoleCtrlHandler(_handler, true);
    }
    private static bool Handler(uint ctrlType) {
        // CTRL_C_EVENT = 0, CTRL_BREAK_EVENT = 1
        if (ctrlType == 0) return true;   // Handled — do not terminate
        return false;                      // Let other signals (close, logoff) pass through
    }
}
'@ -ErrorAction SilentlyContinue
[CtrlCInterceptor]::Register()
[Console]::TreatControlCAsInput = $true

[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
$script:ModulesPath = Join-Path $PSScriptRoot 'Modules'
if (-not (Test-Path -LiteralPath $script:ModulesPath)) {
    New-Item -ItemType Directory -Path $script:ModulesPath -Force -ErrorAction SilentlyContinue | Out-Null
}
$env:PSModulePath = "$($script:ModulesPath);$($env:PSModulePath)"

$Global:CredsPath = 'C:\creds'
$Global:CredsFile = Join-Path $Global:CredsPath 'admin_creds.xml'
$Global:ConfigFile = Join-Path $Global:CredsPath 'config.json'

# SCCM is pinned to a specific site (hardcoded)
$Global:SccmSiteServer = 'sccm01.corp.example.com'
$Global:SccmSiteCode = 'PS1'

# Cloud mode: Off = no Graph/Entra; Minimal = Graph, minimal scopes (login + compliance); Full = Graph, full scopes (device delete, needs admin consent).
$Global:CloudMode = 'Minimal'

# Set in Initialize-And-Run after config is loaded: true when current user is the config admin (AD/SCCM use current identity; no credential needed).
$script:RunningAsConfigAdmin = $false

$Global:CloudState = [pscustomobject]@{
    GraphOk     = $false
    RolesOk     = $false
    CloudOk     = $false
    Message     = 'Cloud not initialized.'
    LastAttempt = $null
    Roles       = @()
}

# Graph: we use SDK interactive auth (like searchpc) so it works on corp; token only set if we used device code
$script:GraphAccessToken = $null
$script:GraphAccount     = $null

# Task logging: readable daily log in Logs folder next to main.ps1
$Global:LogPath = Join-Path $PSScriptRoot 'Logs'

# Menu categories: main menu shows categories; each category has a submenu of tasks
$script:MenuCategories = @{
    UserTools = @(
        @{ Key = '1'; Label = 'Babylon'; Script = 'Babylon.ps1'; Function = 'Invoke-Babylon'; LogDetail = 'UserTools-1-Babylon' }
        @{ Key = '2'; Label = 'Reset User Password'; Script = 'Reset-User-Password.ps1'; Function = 'Invoke-UserPasswordReset'; LogDetail = 'UserTools-2-Reset User Password' }
        @{ Key = '3'; Label = 'New User Setup'; Script = 'New-User-Setup.ps1'; Function = 'Invoke-NewUserSetup'; LogDetail = 'UserTools-3-New User Setup' }
        @{ Key = '4'; Label = 'Manage User Groups'; Script = 'Manage-User-Groups.ps1'; Function = 'Invoke-ManageUserGroups'; LogDetail = 'UserTools-4-Manage User Groups' }
    )
    ComputerTools = @(
        @{ Key = '1'; Label = 'PC Information'; Script = 'PC-Information.ps1'; Function = 'Invoke-PCInformation'; LogDetail = 'ComputerTools-1-PC Information' }
        @{ Key = '2'; Label = 'Computer Name Finder'; Script = 'Computer-Name-Finder.ps1'; Function = 'Invoke-FindComputerName'; LogDetail = 'ComputerTools-2-Computer Name Finder' }
        @{ Key = '3'; Label = 'New NT Computer Setup'; Script = 'New-NT-Computer-Setup.ps1'; Function = 'Invoke-ComputerSetup'; LogDetail = 'ComputerTools-3-New NT Computer Setup' }
        @{ Key = '4'; Label = 'Delete a Computer (AD, SCCM, Entra)'; Script = 'Delete-a-Computer.ps1'; Function = 'Invoke-ComputerDeletion'; LogDetail = 'ComputerTools-4-Delete a Computer' }
        @{ Key = '5'; Label = 'Remote Command'; Script = 'Remote-Command.ps1'; Function = 'Invoke-RemoteCommand'; LogDetail = 'ComputerTools-5-Remote Command' }
        @{ Key = '6'; Label = 'Add Local Administrator'; Script = 'Add-Local-Administrator.ps1'; Function = 'Invoke-AddLocalAdministrator'; LogDetail = 'ComputerTools-6-Add Local Administrator' }
    )
    CloudTools = @(
        @{ Key = '1'; Label = 'Check Computer Compliance'; Script = $null; Function = $null; WIP = $true; LogDetail = 'CloudTools-1-Check Computer Compliance (WIP)' }
        @{ Key = '2'; Label = 'Autopilot Enrollment'; Script = 'Autopilot-Enrollment.ps1'; Function = 'Invoke-AutopilotEnrollment'; LogDetail = 'CloudTools-2-Autopilot Enrollment' }
        @{ Key = '3'; Label = 'Computer MDM Deletion (Azure)'; Script = 'Delete-AzureAD-Device.ps1'; Function = 'Invoke-DeleteAzureADDevice'; LogDetail = 'CloudTools-3-Computer MDM Deletion (Azure)' }
        @{ Key = '4'; Label = 'Sync Computer'; Script = 'Sync-Computer.ps1'; Function = 'Invoke-SyncComputer'; LogDetail = 'CloudTools-4-Sync Computer' }
        @{ Key = '5'; Label = 'Add Cloud Groups'; Script = 'Add-Cloud-Groups.ps1'; Function = 'Invoke-AddCloudGroups'; LogDetail = 'CloudTools-5-Add Cloud Groups' }
    )
    Utilities = @(
        @{ Key = '1'; Label = 'Bitlocker Utilities'; Submenu = 'BitlockerTools'; LogDetail = 'Utilities-1-Bitlocker Utilities' }
        @{ Key = '2'; Label = 'Ded PC'; Submenu = 'DedTools'; LogDetail = 'Utilities-2-Ded PC' }
        @{ Key = '3'; Label = 'Import Phone Numbers'; Script = 'Import-Phone-Numbers.ps1'; Function = 'Invoke-ImportPhoneNumbers'; LogDetail = 'Utilities-3-Import Phone Numbers' }
    )
    BitlockerTools = @(
        @{ Key = '1'; Label = 'Bitlocker Checker'; Script = 'Bitlocker-Checker.ps1'; Function = 'Invoke-BitlockerChecker'; LogDetail = 'BitlockerTools-1-Bitlocker Checker' }
        @{ Key = '2'; Label = 'Bitlocker Key Retriever'; Script = 'Bitlocker-Key-Retriever.ps1'; Function = 'Invoke-BitlockerKeyRetriever'; LogDetail = 'BitlockerTools-2-Bitlocker Key Retriever' }
    )
    DedTools = @(
        @{ Key = '1'; Label = 'Fix Ded Computer'; Script = 'Fix-Ded-Computer.ps1'; Function = 'Invoke-FixDedComputer'; LogDetail = 'DedTools-1-Fix Ded Computer' }
        @{ Key = '2'; Label = 'Run Ded Sync Actions'; Script = 'Ded-PC-Sync-Actions.ps1'; Function = 'Invoke-DedPCSyncActions'; LogDetail = 'DedTools-2-Run Ded Sync Actions' }
    )
    TestTools = @(
        @{ Key = '1'; Label = 'Test Fix Ded Computer [DRY RUN]'; Script = 'Test-Fix-Ded-Computer.ps1'; Function = 'Invoke-TestFixDedComputer'; LogDetail = 'TestTools-1-Test Fix Ded Computer' }
        @{ Key = '2'; Label = 'Test Enrollment Registry Cleanup'; Script = 'Test-Enrollment-Registry-Cleanup.ps1'; Function = 'Invoke-TestEnrollmentRegistryCleanup'; LogDetail = 'TestTools-2-Test Enrollment Registry Cleanup' }
    )

}

# ---- QuickEdit disable/restore (shared by tasks that use SCCM Run Script) ----
# QuickEdit mode in console can freeze a process when user clicks in the window.
# Tasks that wait for SCCM runner results must disable it to prevent accidental freezes.
if (-not ('CloudAutomation.ConsoleQuickEdit' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
namespace CloudAutomation
{
    public static class ConsoleQuickEdit
    {
        [DllImport("kernel32.dll", SetLastError = true)]
        public static extern IntPtr GetStdHandle(int nStdHandle);
        [DllImport("kernel32.dll", SetLastError = true)]
        public static extern bool GetConsoleMode(IntPtr hConsoleHandle, out int lpMode);
        [DllImport("kernel32.dll", SetLastError = true)]
        public static extern bool SetConsoleMode(IntPtr hConsoleHandle, int mode);
    }
}
'@
}

$script:QuickEditHandle = [IntPtr]::Zero
$script:QuickEditOriginalMode = 0

function Disable-QuickEdit {
    try {
        $handle = [CloudAutomation.ConsoleQuickEdit]::GetStdHandle(-10)
        if ($handle -eq [IntPtr]::Zero) { return }
        $mode = 0
        if (-not [CloudAutomation.ConsoleQuickEdit]::GetConsoleMode($handle, [ref]$mode)) { return }
        $script:QuickEditHandle = $handle
        $script:QuickEditOriginalMode = $mode
        $newMode = $mode -band (-bnot 0x0040) # clear ENABLE_QUICK_EDIT_MODE
        [void][CloudAutomation.ConsoleQuickEdit]::SetConsoleMode($handle, $newMode)
    }
    catch { }
}

function Restore-QuickEdit {
    try {
        if ($script:QuickEditHandle -ne [IntPtr]::Zero -and $script:QuickEditOriginalMode -ne 0) {
            [void][CloudAutomation.ConsoleQuickEdit]::SetConsoleMode($script:QuickEditHandle, $script:QuickEditOriginalMode)
        }
    }
    catch { }
}

# Flush both Console and PSHost input buffers to prevent stale keypresses from bleeding across menus.
# [Console]::ReadKey and $Host.UI.RawUI.ReadKey can use separate buffers — flushing only one is not enough.
function Clear-InputBuffer {
    try { while ([Console]::KeyAvailable) { $null = [Console]::ReadKey($true) } } catch { }
    try { $Host.UI.RawUI.FlushInputBuffer() } catch { }
}

# ReadKey fallback: some hosts (e.g. launched from .bat, Windows Terminal) don't support NoEcho
# Hides cursor during key press so it does not blink at prompt.
function Read-KeyNoEcho {
    $cursorSize = $Host.UI.RawUI.CursorSize
    try { $Host.UI.RawUI.CursorSize = 0 } catch { }
    try {
        while ($true) {
            $result = $null
            try {
                $k = $Host.UI.RawUI.ReadKey('NoEcho,IncludeKeyDown')
                $result = [pscustomobject]@{ Key = [System.ConsoleKey]$k.VirtualKeyCode; Character = $k.Character }
            }
            catch {
                $ck = [Console]::ReadKey($true)
                $result = [pscustomobject]@{ Key = $ck.Key; Character = $ck.KeyChar }
            }
            # Silently ignore Ctrl+C (char code 3) — read next key
            if ([int]$result.Character -eq 3) { continue }
            return $result
        }
    }
    finally {
        try { $Host.UI.RawUI.CursorSize = $cursorSize } catch { }
    }
}

# Key press with IncludeKeyDown (e.g. for Y/Enter prompts). Hides cursor during wait.
# Fallback to Console.ReadKey when host fails (e.g. launched from .bat).
function Read-KeyIncludeKeyDown {
    $cursorSize = $Host.UI.RawUI.CursorSize
    try { $Host.UI.RawUI.CursorSize = 0 } catch { }
    try {
        while ($true) {
            $result = $null
            try {
                $k = $Host.UI.RawUI.ReadKey('NoEcho,IncludeKeyDown')
                $result = [pscustomobject]@{ Key = [System.ConsoleKey]$k.VirtualKeyCode; Character = $k.Character }
            }
            catch {
                $ck = [Console]::ReadKey($true)
                $result = [pscustomobject]@{ Key = $ck.Key; Character = $ck.KeyChar }
            }
            # Silently ignore Ctrl+C (char code 3) — read next key
            if ([int]$result.Character -eq 3) { continue }
            return $result
        }
    }
    finally {
        try { $Host.UI.RawUI.CursorSize = $cursorSize } catch { }
    }
}

# Reads a line of text; returns $null if Escape is pressed (caller should return to menu).
# Uses [Console]::ReadKey for proper Hebrew/Unicode support; redraws full string for RTL.
function Read-LineWithEscape {
    $sb = [System.Text.StringBuilder]::new()
    $startPos = try { $Host.UI.RawUI.CursorPosition } catch { $null }
    $prevLen = 0
    while ($true) {
        # [Console]::ReadKey handles Hebrew/Unicode correctly; $Host.UI.RawUI.ReadKey does not.
        $key = $null
        $ch  = [char]0
        try {
            $ck = [Console]::ReadKey($true)
            $key = $ck.Key
            $ch  = $ck.KeyChar
        }
        catch {
            $k   = $Host.UI.RawUI.ReadKey('NoEcho,IncludeKeyDown')
            $key = [System.ConsoleKey]$k.VirtualKeyCode
            $ch  = $k.Character
        }

        # Silently ignore Ctrl+C (char code 3)
        if ([int]$ch -eq 3) { continue }
        if ($key -eq [System.ConsoleKey]::Escape) {
            Write-Host ''
            return $null
        }
        if ($key -eq [System.ConsoleKey]::Enter) {
            Write-Host ''
            return $sb.ToString()
        }
        if ($key -eq [System.ConsoleKey]::Backspace) {
            if ($sb.Length -gt 0) {
                [void]$sb.Remove($sb.Length - 1, 1)
            }
        }
        else {
            if ($ch -and [int]$ch -ge 32 -and [int]$ch -ne 127) {
                [void]$sb.Append([char]$ch)
            }
        }
        # Redraw full text from start position (handles RTL and encoding)
        $text = $sb.ToString()
        if ($startPos) {
            try {
                $Host.UI.RawUI.CursorPosition = $startPos
                $clearPad = ''
                if ($prevLen -gt $text.Length) {
                    $clearPad = ' ' * ($prevLen - $text.Length)
                }
                Write-Host ($text + $clearPad) -NoNewline
                if ($clearPad.Length -gt 0) {
                    $endPos = New-Object System.Management.Automation.Host.Coordinates
                    $endPos.X = $startPos.X + $text.Length
                    $endPos.Y = $Host.UI.RawUI.CursorPosition.Y
                    $Host.UI.RawUI.CursorPosition = $endPos
                }
                $prevLen = $text.Length
                continue
            }
            catch { }
        }
        # Fallback: backspace-based redraw if CursorPosition is unavailable
        if ($prevLen -gt 0) {
            Write-Host ("`b" * $prevLen + ' ' * $prevLen + "`b" * $prevLen) -NoNewline
        }
        Write-Host $text -NoNewline
        $prevLen = $text.Length
    }
}

# Reads a secure string (password); returns $null if Escape is pressed (caller should return to menu).
function Read-SecureStringWithEscape {
    $chars = [System.Collections.Generic.List[char]]::new()
    while ($true) {
        $key = $null
        $ch  = [char]0
        try {
            $ck = [Console]::ReadKey($true)
            $key = $ck.Key
            $ch  = $ck.KeyChar
        }
        catch {
            $k   = $Host.UI.RawUI.ReadKey('NoEcho,IncludeKeyDown')
            $key = [System.ConsoleKey]$k.VirtualKeyCode
            $ch  = $k.Character
        }

        # Silently ignore Ctrl+C (char code 3)
        if ([int]$ch -eq 3) { continue }
        if ($key -eq [System.ConsoleKey]::Escape) { return $null }
        if ($key -eq [System.ConsoleKey]::Enter) {
            $ss = New-Object System.Security.SecureString
            foreach ($c in $chars) { $ss.AppendChar($c) }
            return $ss
        }
        if ($key -eq [System.ConsoleKey]::Backspace) {
            if ($chars.Count -gt 0) {
                $chars.RemoveAt($chars.Count - 1)
                Write-Host "`b `b" -NoNewline
            }
        }
        else {
            if ($ch -and [int]$ch -ge 32 -and [int]$ch -ne 127) {
                $chars.Add([char]$ch) | Out-Null
                Write-Host '*' -NoNewline
            }
        }
    }
}

# Centered prompt; waits for any key including Escape (no typing, cursor hidden).
# Uses Read-KeyNoEcho — Enter can fail to register in some hosts (e.g. launched from .bat), so any key is accepted.
# Falls back to Read-Host if ReadKey fails (e.g. redirected input).
function Wait-KeyEnter {
    param([string]$Prompt = 'Press any key to return to the menu')
    $width = Get-ConsoleWidth
    $pad = [Math]::Max(0, [int](($width - $Prompt.Length) / 2))
    Write-Host (' ' * $pad + $Prompt) -ForegroundColor Cyan -NoNewline
    try {
        $null = Read-KeyNoEcho
    }
    catch {
        $null = Read-Host
    }
    Write-Host ''
}

# Shared final prompt for task loops. Uses the host-safe Y/Enter/Escape reader.
function Read-SearchAgainPrompt {
    param(
        [int]$Width = 0,
        [string]$Prompt = 'Search again? (Y / Enter) || Escape = menu '
    )

    if ($Width -le 0) {
        $Width = Get-ConsoleWidth
    }

    $pad = [Math]::Max(0, [int](($Width - $Prompt.Length) / 2))
    Write-Host (' ' * $pad + $Prompt) -ForegroundColor Gray -NoNewline
    $key = Read-KeyIncludeKeyDown
    Write-Host ''

    if ($key.Key -eq 'Escape') {
        return $false
    }

    return (Test-KeyIsAffirmativeOrEnter -KeyInfo $key)
}

# Reliable console width: [Console]::WindowWidth returns the visible window width;
# $Host.UI.RawUI.WindowSize.Width can return the buffer width in some hosts (.bat, Windows Terminal).
function Get-ConsoleWidth {
    try { $cw = [Console]::WindowWidth; if ($cw -gt 0) { return $cw } } catch {}
    try { $hw = $Host.UI.RawUI.WindowSize.Width; if ($hw -gt 0) { return $hw } } catch {}
    return 120
}

# Shared centered-text helper. Used by task scripts (dot-sourced into the same scope).
function Write-Centered {
    param([string]$Text, [string]$Color = 'White')
    $w = Get-ConsoleWidth
    $p = [Math]::Max(0, [int](($w - $Text.Length) / 2))
    Write-Host (' ' * $p + $Text) -ForegroundColor $Color
}

# Reusable inline progress indicator. Overwrites the same centered line on each call.
# Usage: Write-ProgressLine 'Searching AD...'   (init or update)
#        Write-ProgressLine 'Searching SCCM...' (overwrites previous)
#        Write-ProgressLine -Clear               (erase and reset)
function Write-ProgressLine {
    param(
        [string]$Message,
        [string]$Color = 'DarkGray',
        [switch]$Clear
    )
    $w = Get-ConsoleWidth
    if ($Clear) {
        if ($null -ne $script:_progressLineY) {
            try {
                [Console]::SetCursorPosition(0, $script:_progressLineY)
                Write-Host (' ' * $w) -NoNewline
                [Console]::SetCursorPosition(0, $script:_progressLineY)
            } catch {}
        }
        $script:_progressLineY = $null
        return
    }
    if ($null -eq $script:_progressLineY) {
        try {
            $script:_progressLineY = [Console]::CursorTop
        } catch {
            $script:_progressLineY = -1
        }
    }
    
    # If console does not support cursoring, fallback without Clear/SetCursor
    if ($script:_progressLineY -eq -1) {
        if (-not $Clear) {
            $pad = [Math]::Max(0, [int](($w - $Message.Length) / 2))
            Write-Host (' ' * $pad + $Message) -ForegroundColor $Color
        }
        return
    }

    try {
        [Console]::SetCursorPosition(0, $script:_progressLineY)
        Write-Host (' ' * $w) -NoNewline
        [Console]::SetCursorPosition(0, $script:_progressLineY)
    } catch {}
    $pad = [Math]::Max(0, [int](($w - $Message.Length) / 2))
    Write-Host (' ' * $pad + $Message) -ForegroundColor $Color -NoNewline
}

function Read-PendingKeyInfo {
    try {
        if ([Console]::KeyAvailable) {
            $ck = [Console]::ReadKey($true)
            return [pscustomobject]@{
                Character = [string]$ck.KeyChar
                Key       = [string]$ck.Key
                Modifiers = $ck.Modifiers
            }
        }
    }
    catch { }

    return $null
}

function Format-SccmOutput {
    param([string]$Raw)

    if (-not $Raw) {
        return $Raw
    }

    if ($Raw.StartsWith('[')) {
        try {
            $arr = $Raw | ConvertFrom-Json
            $lines = @($arr | Where-Object { $_ -and $_.Trim() })
            return ($lines -join ' | ')
        }
        catch {
            return $Raw
        }
    }

    return $Raw
}

function ConvertFrom-SccmJsonOutput {
    param(
        [Parameter(Mandatory)]
        [AllowEmptyString()]
        [string]$Raw
    )

    $candidates = New-Object System.Collections.Generic.List[string]
    $trimmed = $Raw.Trim()
    if (-not [string]::IsNullOrWhiteSpace($trimmed)) {
        [void]$candidates.Add($trimmed)
    }
    if ($trimmed -match '\\\"') {
        [void]$candidates.Add(($trimmed -replace '\\\"', '"'))
    }
    try {
        $unescaped = [regex]::Unescape($trimmed)
        if (-not [string]::IsNullOrWhiteSpace($unescaped)) {
            [void]$candidates.Add($unescaped)
        }
    }
    catch { }

    foreach ($candidate in $candidates) {
        if ([string]::IsNullOrWhiteSpace($candidate)) {
            continue
        }

        try {
            $parsed = $candidate | ConvertFrom-Json -ErrorAction Stop
            if ($parsed -is [string]) {
                $inner = $parsed.Trim()
                if (-not [string]::IsNullOrWhiteSpace($inner)) {
                    try {
                        return ($inner | ConvertFrom-Json -ErrorAction Stop)
                    }
                    catch { }
                }
            }
            else {
                return $parsed
            }
        }
        catch { }
    }

    throw "Unable to parse SCCM JSON output: $trimmed"
}

function Get-SccmFailureDetail {
    param(
        $Result,
        [string]$DefaultMessage = 'SCCM command failed'
    )

    if (-not $Result) {
        return $DefaultMessage
    }

    $detail = if ($Result.ErrorMessage) {
        [string]$Result.ErrorMessage
    }
    elseif ($Result.TimedOut) {
        'SCCM command timed out'
    }
    elseif (($null -ne $Result.ExitCode) -and ($Result.ExitCode -ne 0)) {
        "Remote script returned exit code $($Result.ExitCode)"
    }
    else {
        $DefaultMessage
    }

    if ($Result.Output) {
        $cleanOutput = Format-SccmOutput $Result.Output
        if ($cleanOutput) {
            $detail = "$detail | Output: $cleanOutput"
        }
    }

    return $detail
}

function Get-SccmResultSummary {
    param($Result)

    if (-not $Result) {
        return 'No SCCM result object returned'
    }

    $parts = @()
    $parts += "Success=$([string]$Result.Success)"
    if ($null -ne $Result.ExitCode) { $parts += "ExitCode=$($Result.ExitCode)" }
    if ($null -ne $Result.TimedOut) { $parts += "TimedOut=$([string]$Result.TimedOut)" }
    if ($Result.ErrorMessage) { $parts += "Error=$($Result.ErrorMessage)" }
    if ($Result.Output) {
        $outputText = [string]$Result.Output
        if ($outputText.Length -gt 180) {
            $outputText = $outputText.Substring(0, 180) + '...'
        }
        $parts += "Output=$outputText"
    }
    else {
        $parts += 'Output=<empty>'
    }

    return ($parts -join ' | ')
}

# Stickman ASCII art displayed at the bottom of main menu and category menus.
# CAUTION: Spacing, PadRight values, and colors are fragile — do not alter without visual testing.
function Show-StickmanArt {
    param([int]$Width)
    $stickmanWidth = 14
    $pad = [Math]::Max(0, [int](($Width - $stickmanWidth) / 2))
    $sp = ' ' * $pad
    Write-Host ($sp + '    ') -NoNewline -ForegroundColor White
    Write-Host '~' -NoNewline -ForegroundColor Blue
    Write-Host 'x' -NoNewline -ForegroundColor White
    Write-Host ('~'.PadRight(7)) -ForegroundColor Blue
    Write-Host ($sp + '   /') -NoNewline -ForegroundColor White
    Write-Host '=' -NoNewline -ForegroundColor Red
    Write-Host '=' -NoNewline -ForegroundColor Yellow
    Write-Host '=' -NoNewline -ForegroundColor Green
    Write-Host ('\'.PadRight(7)) -ForegroundColor White
    Write-Host ($sp + ('   (._.)').PadRight($stickmanWidth)) -ForegroundColor White
    Write-Host ($sp + '(') -NoNewline -ForegroundColor White
    Write-Host '@' -NoNewline -ForegroundColor Green
    Write-Host (') _|_   _'.PadRight(12)) -ForegroundColor White
    Write-Host ($sp + (' \_/ | \_/ )').PadRight($stickmanWidth)) -ForegroundColor White
    Write-Host ($sp + ('     |').PadRight($stickmanWidth)) -ForegroundColor White
    Write-Host ($sp + ('    / \').PadRight($stickmanWidth)) -ForegroundColor White
    Write-Host ($sp + ('   /   \').PadRight($stickmanWidth)) -ForegroundColor White
    Write-Host ''
}

# Prefer Key over Character so single-key choices work regardless of keyboard layout (e.g. Hebrew).
# Key is the physical/virtual key; Character is the typed character and can be Hebrew when layout is Hebrew.
function Get-KeySelectionChar {
    param(
        $KeyInfo
    )

    if (-not $KeyInfo) {
        return ''
    }

    $keyText = [string]$KeyInfo.Key
    if ($keyText -match '^D([0-9])$') {
        return $Matches[1]
    }
    if ($keyText -match '^NumPad([0-9])$') {
        return $Matches[1]
    }
    if ($keyText.Length -eq 1) {
        return $keyText.ToUpperInvariant()
    }

    $charText = ''
    if ($null -ne $KeyInfo.Character) {
        $charText = [string]$KeyInfo.Character
    }
    if (-not [string]::IsNullOrWhiteSpace($charText)) {
        return $charText.ToUpperInvariant()
    }

    return ''
}

function Test-KeyIsAffirmativeOrEnter {
    param(
        $KeyInfo
    )

    if (-not $KeyInfo) {
        return $false
    }

    if ($KeyInfo.Key -eq 'Enter' -or $KeyInfo.Key -eq 'Return') {
        return $true
    }

    $charText = ''
    if ($null -ne $KeyInfo.Character) {
        $charText = [string]$KeyInfo.Character
    }
    if (-not [string]::IsNullOrWhiteSpace($charText)) {
        try {
            if ([int][char]$charText[0] -eq 13) {
                return $true
            }
        }
        catch { }
    }

    return (Get-KeySelectionChar -KeyInfo $KeyInfo) -eq 'Y'
}

function Resolve-EmployeeIdFromComputerName {
    param(
        [string]$ComputerName
    )

    if ([string]::IsNullOrWhiteSpace($ComputerName)) {
        return $null
    }

    if ($ComputerName -match '^([Ee]\d{6}|[Tt][Cc]\d{5})') {
        return $Matches[1].ToUpperInvariant()
    }

    return $null
}

function Resolve-UserDisplayInfo {
    param(
        [string]$EmployeeId,
        $User,
        $Config,
        [System.Management.Automation.PSCredential]$Credential
    )

    if (-not $Config) {
        $Config = Get-AdminConfig
    }
    if (-not $Config) {
        return $null
    }

    $resolvedUser = $User
    if (-not $resolvedUser -and -not [string]::IsNullOrWhiteSpace($EmployeeId)) {
        $safeEmployeeId = $EmployeeId.Trim().ToUpperInvariant() -replace "'", "''"
        $userParams = @{
            Server      = $Config.Domain
            Properties  = @('GivenName', 'Surname', 'DisplayName', 'Name', 'samAccountName')
            ErrorAction = 'SilentlyContinue'
        }
        if ($Credential) {
            $userParams['Credential'] = $Credential
        }

        $resolvedUser = Get-ADUser -Filter "samAccountName -eq '$safeEmployeeId'" @userParams | Select-Object -First 1
        if (-not $resolvedUser) {
            $resolvedUser = Get-ADUser -Filter "samAccountName -like '$safeEmployeeId*'" @userParams | Select-Object -First 1
        }
    }

    if (-not $resolvedUser) {
        return $null
    }

    $displayName = [string]$resolvedUser.DisplayName
    if ([string]::IsNullOrWhiteSpace($displayName)) {
        $nameParts = @($resolvedUser.GivenName, $resolvedUser.Surname) | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }
        $displayName = ($nameParts -join ' ').Trim()
    }
    if ([string]::IsNullOrWhiteSpace($displayName)) {
        $displayName = [string]$resolvedUser.Name
    }
    if ([string]::IsNullOrWhiteSpace($displayName)) {
        $displayName = [string]$resolvedUser.samAccountName
    }

    [pscustomobject]@{
        User        = $resolvedUser
        DisplayName = $displayName
    }
}

function Get-MenuCategoryTitle {
    param(
        [string]$CategoryId
    )

    switch ($CategoryId) {
        'UserTools'      { return 'User Tools' }
        'ComputerTools'  { return 'Computer Tools' }
        'CloudTools'     { return 'Cloud Tools' }
        'Utilities'      { return 'Utilities' }
        'BitlockerTools' { return 'Utilities > Bitlocker Utilities' }
        'DedTools'       { return 'Utilities > Ded PC' }
        'TestTools'      { return 'Test Tools' }

        default          { return $CategoryId }
    }
}

function Get-CmRcViewerPath {
    $candidatePaths = [System.Collections.Generic.List[string]]::new()

    if ($env:SMS_ADMIN_UI_PATH) {
        $binPath = Split-Path $env:SMS_ADMIN_UI_PATH -Parent
        if ($binPath) {
            [void]$candidatePaths.Add((Join-Path $binPath 'i386\CmRcViewer.exe'))
            [void]$candidatePaths.Add((Join-Path $binPath 'CmRcViewer.exe'))
            [void]$candidatePaths.Add((Join-Path $binPath 'x64\CmRcViewer.exe'))
        }
    }

    [void]$candidatePaths.Add('C:\Program Files (x86)\Microsoft Configuration Manager\AdminConsole\bin\i386\CmRcViewer.exe')
    [void]$candidatePaths.Add('C:\Program Files (x86)\Microsoft Configuration Manager\AdminConsole\bin\CmRcViewer.exe')
    [void]$candidatePaths.Add('C:\Program Files\Microsoft Configuration Manager\AdminConsole\bin\i386\CmRcViewer.exe')
    [void]$candidatePaths.Add('C:\Program Files\Microsoft Configuration Manager\AdminConsole\bin\CmRcViewer.exe')

    foreach ($path in $candidatePaths) {
        if (-not [string]::IsNullOrWhiteSpace($path) -and (Test-Path -LiteralPath $path)) {
            return $path
        }
    }

    return $null
}

function Open-SccmRemoteControl {
    param(
        [Parameter(Mandatory)]
        [string]$ComputerName
    )

    $cmRcPath = Get-CmRcViewerPath
    if (-not $cmRcPath) {
        return [pscustomobject]@{
            Success      = $false
            Detail       = if (-not $env:SMS_ADMIN_UI_PATH) { 'SMS_ADMIN_UI_PATH not set and CmRcViewer.exe not found in common admin-console paths' } else { 'CmRcViewer.exe not found' }
            LaunchSource = $null
        }
    }

    $startParams = @{
        FilePath         = $cmRcPath
        ArgumentList     = @($ComputerName)
        WorkingDirectory = (Split-Path $cmRcPath -Parent)
        ErrorAction      = 'Stop'
    }

    $launchSource = 'current user'
    if (-not $script:RunningAsConfigAdmin) {
        $credential = Get-AdminCredential
        if (-not $credential) {
            return [pscustomobject]@{
                Success      = $false
                Detail       = 'Admin credential is not available for Remote Control launch'
                LaunchSource = $null
            }
        }

        $startParams['Credential'] = $credential
        $startParams['LoadUserProfile'] = $true
        $launchSource = 'cached admin credential'
    }
    else {
        $launchSource = 'config admin session'
    }

    try {
        Start-Process @startParams | Out-Null
        return [pscustomobject]@{
            Success      = $true
            Detail       = "Launched CmRcViewer via $launchSource"
            LaunchSource = $launchSource
        }
    }
    catch {
        return [pscustomobject]@{
            Success      = $false
            Detail       = $_.Exception.Message
            LaunchSource = $launchSource
        }
    }
}

function Confirm-ExitApplication {
    param(
        [string]$Source = 'Menu'
    )

    $width = Get-ConsoleWidth
    $message = 'Are you sure you want to quit?'
    $prompt = 'Press Escape to exit or any other key to return to the menu'
    $padMessage = [Math]::Max(0, [int](($width - $message.Length) / 2))
    $padPrompt = [Math]::Max(0, [int](($width - $prompt.Length) / 2))

    Write-Host ''
    Write-Host (' ' * $padMessage + $message) -ForegroundColor Yellow
    Write-Host (' ' * $padPrompt + $prompt) -ForegroundColor Cyan -NoNewline
    $key = Read-KeyNoEcho
    Write-Host ''

    if ($key.Key -eq 'Escape') {
        Write-AdminTaskLog -Task 'Menu' -Target 'Exit' -Result 'OK' -Detail ("Confirmed via {0}" -f $Source)
        return $true
    }

    Write-AdminTaskLog -Task 'Menu' -Target 'Exit' -Result 'Skip' -Detail ("Cancelled via {0}" -f $Source)
    return $false
}

function Write-AdminTaskLog {
    param(
        [string]$Task,
        [string]$ComputerName = 'N/A',
        [string]$Target = 'N/A',
        [string]$Result = 'OK',
        [string]$Detail = ''
    )
    if (-not (Test-Path -LiteralPath $Global:LogPath)) {
        New-Item -ItemType Directory -Path $Global:LogPath -Force | Out-Null
    }
    $date = Get-Date -Format 'dd-MM-yyyy'
    $logFile = Join-Path $Global:LogPath ("AdminTasks {0}.log" -f $date)
    $timestamp = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
    $line = "$timestamp | $Task | $ComputerName | $Target | $Result | $Detail"
    Add-Content -LiteralPath $logFile -Value $line -Encoding UTF8
}

function Get-GeneralLogPath {
    if (-not (Test-Path -LiteralPath $Global:LogPath)) {
        New-Item -ItemType Directory -Path $Global:LogPath -Force | Out-Null
    }
    $date = Get-Date -Format 'dd-MM-yyyy'
    return Join-Path $Global:LogPath ("General {0}.log" -f $date)
}

function Write-GeneralLog {
    param(
        [string]$Scope,
        [string]$Level = 'INFO',
        [string]$Context = '',
        [string]$Message = ''
    )

    $logFile = Get-GeneralLogPath
    $timestamp = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
    $line = "$timestamp | $Scope | $Level | $Context | $Message"
    Add-Content -LiteralPath $logFile -Value $line -Encoding UTF8
}

function Show-TaskScreen {
    param(
        [string]$Title,
        [string]$Description
    )
    Clear-Host
    Reset-ConsoleColors
    $width = Get-ConsoleWidth
    $borderChar = '_'
    $borderLine = ($borderChar * [Math]::Min(60, $Title.Length + 16))
    $padT = [Math]::Max(0, [int](($width - $Title.Length) / 2))
    $padD = [Math]::Max(0, [int](($width - $Description.Length) / 2))
    $padB = [Math]::Max(0, [int](($width - $borderLine.Length) / 2))
    Write-Host ''
    Write-Host (' ' * $padB + $borderLine) -ForegroundColor DarkGray
    Write-Host (' ' * $padT + $Title) -ForegroundColor White
    Write-Host (' ' * $padD + $Description) -ForegroundColor DarkGray
    Write-Host (' ' * $padB + $borderLine) -ForegroundColor DarkGray
    Write-Host ''
}

function Initialize-CredsFolder {
    if (-not (Test-Path -LiteralPath $Global:CredsPath)) {
        New-Item -ItemType Directory -Path $Global:CredsPath -Force | Out-Null
    }
}

function Invoke-FirstRunSetup {
    Write-Host '=== First-time configuration ===' -ForegroundColor Cyan

    $domain = 'YOURCOMPANY'

    $adminUser = Read-Host 'Admin username (e.g. E123456P)'
    while ([string]::IsNullOrWhiteSpace($adminUser)) {
        Write-Host 'Username cannot be empty.' -ForegroundColor Yellow
        $adminUser = Read-Host 'Admin username (e.g. E123456P)'
    }

    $securePassword = Read-Host 'Admin password' -AsSecureString

    # SCCM site is hardcoded; do not prompt
    $sccmServer = $Global:SccmSiteServer
    $sccmSiteCode = $Global:SccmSiteCode
    Write-Host ("SCCM Site pinned to {0} (Site Code {1})." -f $sccmServer, $sccmSiteCode) -ForegroundColor DarkGray

    $fullUserName = "$domain\$adminUser"
    $credential = New-Object System.Management.Automation.PSCredential($fullUserName, $securePassword)

    $config = [pscustomobject]@{
        Domain         = $domain
        AdminUserName  = $adminUser
        SccmSiteServer = $sccmServer
        SccmSiteCode   = $sccmSiteCode
        CreatedOn      = (Get-Date)
    }

    try {
        Initialize-CredsFolder
        $credential | Export-Clixml -Path $Global:CredsFile
        $config | ConvertTo-Json | Out-File -FilePath $Global:ConfigFile -Encoding UTF8
        Write-Host 'Configuration and credentials saved under C:\creds.' -ForegroundColor Green
    }
    catch {
        Write-Host "Failed to save credentials or config: $($_.Exception.Message)" -ForegroundColor Red
        Write-Host 'Retry save? [Y]Yes / [N]No ' -NoNewline
        do {
            $key = Read-KeyNoEcho
            $ch = Get-KeySelectionChar -KeyInfo $key
            if ($key.Key -eq 'Escape') { $ch = 'N'; break }
            if ($ch -eq 'Y' -or $ch -eq 'N') { Write-Host $ch; break }
        } while ($true)
        if ($ch -eq 'Y') {
            Invoke-FirstRunSetup
        }
        else {
            throw
        }
    }
}

function Get-AdminConfig {
    if (-not (Test-Path -LiteralPath $Global:ConfigFile)) {
        return $null
    }

    try {
        $raw = Get-Content -LiteralPath $Global:ConfigFile -Raw -ErrorAction Stop
        $cfg = $raw | ConvertFrom-Json
    }
    catch {
        Write-Host "Config file is invalid or unreadable: $($_.Exception.Message)" -ForegroundColor Yellow
        return $null
    }

    if (-not $cfg.Domain -or -not $cfg.AdminUserName) {
        Write-Host 'Config file is missing required fields; treating as first run.' -ForegroundColor Yellow
        return $null
    }

    # Force SCCM values to the hardcoded site (ignore config.json values)
    if (-not $cfg.PSObject.Properties.Match('SccmSiteServer')) {
        $cfg | Add-Member -NotePropertyName SccmSiteServer -NotePropertyValue $Global:SccmSiteServer
    }
    else {
        $cfg.SccmSiteServer = $Global:SccmSiteServer
    }

    if (-not $cfg.PSObject.Properties.Match('SccmSiteCode')) {
        $cfg | Add-Member -NotePropertyName SccmSiteCode -NotePropertyValue $Global:SccmSiteCode
    }
    else {
        $cfg.SccmSiteCode = $Global:SccmSiteCode
    }

    return $cfg
}

function Get-AdminCredential {
    if (-not (Test-Path -LiteralPath $Global:CredsFile)) {
        return $null
    }

    try {
        $cred = Import-Clixml -Path $Global:CredsFile
        if (-not $cred -or -not $cred.UserName) {
            throw "Decrypted credential is empty or invalid."
        }
        return $cred
    }
    catch {
        Write-Host 'Existing credential cache is invalid for this user/context. Deleting and re-prompting.' -ForegroundColor Yellow
        try {
            Remove-Item -LiteralPath $Global:CredsFile -Force -ErrorAction SilentlyContinue
        }
        catch { }
        return $null
    }
}

function Clear-CachedCredentials {
    Write-Host 'You are about to clear cached credentials and configuration in C:\creds.' -ForegroundColor Yellow
    Write-Host 'Are you sure? [Y]Yes / [N]No ' -NoNewline
    do {
        $key = Read-KeyNoEcho
        $ch = Get-KeySelectionChar -KeyInfo $key
        if ($key.Key -eq 'Escape') { $ch = 'N'; break }
        if ($ch -eq 'Y' -or $ch -eq 'N') { Write-Host $ch; break }
    } while ($true)
    if ($ch -ne 'Y') {
        Write-Host 'Clear operation cancelled.' -ForegroundColor Cyan
        return
    }

    foreach ($path in @($Global:CredsFile, $Global:ConfigFile)) {
        try {
            if (Test-Path -LiteralPath $path) {
                Remove-Item -LiteralPath $path -Force
            }
        }
        catch {
            Write-Host "Failed to delete $path : $($_.Exception.Message)" -ForegroundColor Red
        }
    }

    Write-Host 'Cached credentials and config cleared.' -ForegroundColor Green
}

function New-ConnectionStatus {
    param(
        [string]$Target,
        [bool]  $IsConnected,
        [string]$Message
    )

    [pscustomobject]@{
        Target      = $Target
        Status      = if ($IsConnected) { 'OK' } else { 'FAIL' }
        IsConnected = $IsConnected
        Message     = $Message
    }
}

function Set-CloudState {
    param(
        [bool]  $GraphOk,
        [bool]  $RolesOk,
        [string]$Message,
        $Roles = @()
    )

    # CloudOk = Graph connected and (PIM roles active, or Minimal mode where read-only doesn't need PIM)
    $cloudOk = [bool]$GraphOk -and ([bool]$RolesOk -or $Global:CloudMode -eq 'Minimal')
    $Global:CloudState = [pscustomobject]@{
        GraphOk     = [bool]$GraphOk
        RolesOk     = [bool]$RolesOk
        CloudOk     = $cloudOk
        Message     = $Message
        LastAttempt = (Get-Date)
        Roles       = @($Roles)
    }
}

function Connect-ActiveDirectory {
    param(
        [System.Management.Automation.PSCredential]$Credential,
        $Config
    )

    $targetName = 'Active Directory'

    if ($PSVersionTable.PSVersion.Major -ne 5) {
        Write-Host 'Warning: Script is designed for Windows PowerShell 5.1; current version differs.' -ForegroundColor Yellow
    }

    try {
        Import-Module ActiveDirectory -ErrorAction Stop
    }
    catch {
        return New-ConnectionStatus -Target $targetName -IsConnected:$false -Message 'ActiveDirectory module not found. Install RSAT (Scripts\Install-RSAT.ps1 as Administrator) or place the module in the project Modules folder.'
    }

    if (-not $Config) {
        $Config = Get-AdminConfig
    }
    if (-not $Credential -and -not $script:RunningAsConfigAdmin) {
        $Credential = Get-AdminCredential
    }

    try {
        # Simple connectivity test (use explicit credential only when provided)
        if ($Credential) {
            $null = Get-ADDomain -Credential $Credential -Server $Config.Domain -ErrorAction Stop
        }
        else {
            $null = Get-ADDomain -Server $Config.Domain -ErrorAction Stop
        }
        return New-ConnectionStatus -Target $targetName -IsConnected:$true -Message 'AD Connected'
    }
    catch {
        return New-ConnectionStatus -Target $targetName -IsConnected:$false -Message "AD connectivity test failed: $($_.Exception.Message)"
    }
}

function Connect-SCCM {
    param(
        $Config,
        [System.Management.Automation.PSCredential]$Credential
    )

    $targetName = 'SCCM'

    if (-not $Config) {
        $Config = Get-AdminConfig
    }
    if (-not $Config) {
        return New-ConnectionStatus -Target $targetName -IsConnected:$false -Message 'SCCM connectivity skipped: missing configuration.'
    }

    $siteCode = $Global:SccmSiteCode
    $siteServer = $Global:SccmSiteServer

    # When not running as the config admin user (P), we use WMI with Credential only (no CM drive). No relaunch = always this path if we have cred.
    $adminUser = [string]$Config.AdminUserName
    if ($adminUser -match '^.+\\(.+)$') { $adminUser = $Matches[1] }
    $runningAsAdmin = ($env:USERNAME -ieq $adminUser)
    if (-not $runningAsAdmin -and $Credential) {
        try {
            $wmiParams = @{
                Namespace    = "root\sms\site_$siteCode"
                Query       = 'SELECT ResourceId FROM SMS_R_System WHERE ResourceId = -1'
                ComputerName = $siteServer
                ErrorAction  = 'Stop'
                Credential   = $Credential
            }
            $null = Get-WmiObject @wmiParams
            return New-ConnectionStatus -Target $targetName -IsConnected:$true -Message ("SCCM Connected via WMI ({0}, Site Code {1})" -f $siteServer, $siteCode)
        }
        catch {
            return New-ConnectionStatus -Target $targetName -IsConnected:$false -Message "SCCM WMI with credential failed: $($_.Exception.Message)"
        }
    }
    if (-not $runningAsAdmin -and -not $Credential) {
        return New-ConnectionStatus -Target $targetName -IsConnected:$false -Message 'SCCM requires admin credential when not running as the admin user. Enter credentials in first-run setup.'
    }

    # Running as P: use ConfigurationManager drive as before
    if (-not $env:SMS_ADMIN_UI_PATH) {
        return New-ConnectionStatus -Target $targetName -IsConnected:$false -Message 'SCCM console path (SMS_ADMIN_UI_PATH) not set; SCCM module unavailable.'
    }
    $cmModulePath = Join-Path (Split-Path $env:SMS_ADMIN_UI_PATH -Parent) 'ConfigurationManager.psd1'
    if (-not (Test-Path -LiteralPath $cmModulePath)) {
        return New-ConnectionStatus -Target $targetName -IsConnected:$false -Message 'ConfigurationManager.psd1 not found. Ensure the SCCM Admin Console is installed.'
    }
    try {
        Import-Module $cmModulePath -ErrorAction Stop
    }
    catch {
        return New-ConnectionStatus -Target $targetName -IsConnected:$false -Message 'Failed to import ConfigurationManager module.'
    }
    try {
        $originalFsLocation = (Get-Location -PSProvider FileSystem).Path
        $existing = Get-PSDrive -Name $siteCode -ErrorAction SilentlyContinue
        if ($existing) {
            if ($existing.Root -ne $siteServer -or $existing.Provider.Name -ne 'CMSite') {
                Remove-PSDrive -Name $siteCode -Force -ErrorAction SilentlyContinue
                $existing = $null
            }
        }
        if (-not $existing) {
            New-PSDrive -Name $siteCode -PSProvider CMSite -Root $siteServer -ErrorAction Stop | Out-Null
        }
        Set-Location "$siteCode`:" -ErrorAction Stop
        Set-Location -Path $originalFsLocation -ErrorAction SilentlyContinue
        return New-ConnectionStatus -Target $targetName -IsConnected:$true -Message ("SCCM Connected ({0}, Site Code {1})" -f $siteServer, $siteCode)
    }
    catch {
        return New-ConnectionStatus -Target $targetName -IsConnected:$false -Message "SCCM connectivity test failed: $($_.Exception.Message)"
    }
}

# ---------------------------------------------------------------------------
# Invoke-SccmRunScript: run a command on a remote PC via SCCM Run Script
# Uses Start-Process -Credential to launch a child PowerShell as the admin
# user with the CM module, then polls SMS_ScriptsExecutionStatus for output.
# ---------------------------------------------------------------------------
function Invoke-SccmRunScript {
    param(
        [Parameter(Mandatory)]
        [string]$Command,
        [Parameter(Mandatory)]
        [string]$ComputerName,
        [string]$Description = 'Command',
        [string]$CollectionId = 'ESP0014A',
        [int]$TimeoutSeconds = 300,
        [switch]$WaitForResult,
        [switch]$ReturnPaths
    )

    $credential = if (-not $script:RunningAsConfigAdmin) { Get-AdminCredential } else { $null }
    if (-not $credential) {
        return [pscustomobject]@{ Success = $false; OperationId = $null; Output = $null; ErrorMessage = 'No admin credential available' }
    }

    $siteCode   = $Global:SccmSiteCode
    $siteServer = $Global:SccmSiteServer
    $scriptName = 'RepairDisabledComputer'

    # Flatten newlines to semicolons so the command stays single-line inside the
    # runner's quoted parameter. No base64/EncodedCommand — those trigger EDR.
    $finalCommand = ($Command -replace '\r?\n\s*', '; ') -replace ';\s*;\s*', '; '
    $finalCommand = $finalCommand.Trim('; ')

    # Build the runner script that runs as admin user with CM module
    if (-not (Test-Path 'C:\temp')) { New-Item -Path 'C:\temp' -ItemType Directory -Force | Out-Null }
    $guid = [guid]::NewGuid().ToString('N')
    $runnerPath = "C:\temp\sccm_runner_$guid.ps1"
    $resultPath = "C:\temp\sccm_result_$guid.txt"

    # Escape single quotes in the final command for embedding in the runner
    $escapedCommand = $finalCommand -replace "'", "''"

    $debugPath = "C:\temp\sccm_debug_$guid.log"
    $runnerContent = @"
`$debugFile = '$debugPath'
try {
    "$(Get-Date -Format 'HH:mm:ss') Starting runner for $ComputerName - $Description" | Out-File `$debugFile
    Import-Module 'C:\Program Files (x86)\Microsoft Configuration Manager\AdminConsole\bin\ConfigurationManager.psd1' -ErrorAction Stop
    "$(Get-Date -Format 'HH:mm:ss') CM module imported" | Out-File `$debugFile -Append
    if (-not (Get-PSDrive -Name '$siteCode' -ErrorAction SilentlyContinue)) {
        New-PSDrive -Name '$siteCode' -PSProvider CMSite -Root '$siteServer' -Description 'SCCM Site' -ErrorAction Stop | Out-Null
        "$(Get-Date -Format 'HH:mm:ss') PSDrive created" | Out-File `$debugFile -Append
    } else {
        "$(Get-Date -Format 'HH:mm:ss') PSDrive already exists" | Out-File `$debugFile -Append
    }
    Set-Location '${siteCode}:' -ErrorAction Stop
    "$(Get-Date -Format 'HH:mm:ss') Set-Location to ${siteCode}:" | Out-File `$debugFile -Append
    `$deviceMatches = @()
    `$deviceMatches = @(Get-CMDevice -Name '$ComputerName' -CollectionId '$CollectionId' -Fast -ErrorAction SilentlyContinue | Where-Object { `$_.Name -ieq '$ComputerName' })
    if (`$deviceMatches.Count -eq 0) {
        "$(Get-Date -Format 'HH:mm:ss') Device not found in collection $CollectionId. Retrying exact-name SCCM lookup without collection filter." | Out-File `$debugFile -Append
        `$deviceMatches = @(Get-CMDevice -Name '$ComputerName' -Fast -ErrorAction SilentlyContinue | Where-Object { `$_.Name -ieq '$ComputerName' })
    }
    if (`$deviceMatches.Count -gt 1) {
        "$(Get-Date -Format 'HH:mm:ss') Multiple exact SCCM matches found (`$(`$deviceMatches.Count)); using the first match returned." | Out-File `$debugFile -Append
    }
    `$device = `$deviceMatches | Select-Object -First 1
    "$(Get-Date -Format 'HH:mm:ss') Get-CMDevice result: `$(`$device | Select-Object Name,ResourceID | ConvertTo-Json -Compress)" | Out-File `$debugFile -Append
    if (-not `$device) {
        'ERROR: Device $ComputerName not found in SCCM (also not in collection $CollectionId)' | Out-File '$resultPath'
        exit 1
    }
    `$s = Get-CMScript -ScriptName '$scriptName' -Fast
    "$(Get-Date -Format 'HH:mm:ss') Get-CMScript result: `$(`$s | Select-Object ScriptName,ScriptGuid | ConvertTo-Json -Compress)" | Out-File `$debugFile -Append
    if (-not `$s) {
        'ERROR: SCCM script $scriptName not found' | Out-File '$resultPath'
        exit 1
    }
    "$(Get-Date -Format 'HH:mm:ss') Running Invoke-CMScript with command: $($escapedCommand.Substring(0, [Math]::Min(80, $escapedCommand.Length)))..." | Out-File `$debugFile -Append
    `$result = Invoke-CMScript -ScriptGuid `$s.ScriptGuid -Device `$device -ScriptParameter @{ Command = '$escapedCommand' } -PassThru
    `$opId = `$result.PropertyList['OperationID']
    "$(Get-Date -Format 'HH:mm:ss') Invoke-CMScript done. OperationID=`$opId" | Out-File `$debugFile -Append
    # Poll for result every 5s up to $TimeoutSeconds instead of hard sleep
    `$pollInterval = 5
    `$elapsed = 0
    `$status = `$null
    while (`$elapsed -lt $TimeoutSeconds) {
        Start-Sleep -Seconds `$pollInterval
        `$elapsed += `$pollInterval
        "$(Get-Date -Format 'HH:mm:ss') Polling SMS_ScriptsExecutionStatus (`$elapsed/$TimeoutSeconds s)..." | Out-File `$debugFile -Append
        `$status = Get-WmiObject -Namespace 'root\sms\site_$siteCode' -Class SMS_ScriptsExecutionStatus -Filter "ClientOperationID = `$opId" -ComputerName '$siteServer' -ErrorAction SilentlyContinue
        if (`$status) {
            "$(Get-Date -Format 'HH:mm:ss') Result received at `${elapsed}s" | Out-File `$debugFile -Append
            break
        }
    }
    `$resultLines = @()
    `$resultLines += "OperationID:`$opId"
    if (`$status) {
        "$(Get-Date -Format 'HH:mm:ss') Status: Output=`$(`$status.ScriptOutput) ExitCode=`$(`$status.ScriptExitCode)" | Out-File `$debugFile -Append
        `$resultLines += "Output:`$(`$status.ScriptOutput)"
        `$resultLines += "ExitCode:`$(`$status.ScriptExitCode)"
    } else {
        "$(Get-Date -Format 'HH:mm:ss') No status returned after ${TimeoutSeconds}s" | Out-File `$debugFile -Append
        `$resultLines += "Output:"
        `$resultLines += "TimedOut:true"
        `$resultLines += "ExitCode:-1"
    }
    `$resultLines | Out-File '$resultPath'
    "$(Get-Date -Format 'HH:mm:ss') Runner complete" | Out-File `$debugFile -Append
}
catch {
    "$(Get-Date -Format 'HH:mm:ss') CATCH: `$(`$_.Exception.Message)" | Out-File `$debugFile -Append
    "$(Get-Date -Format 'HH:mm:ss') Stack: `$(`$_.ScriptStackTrace)" | Out-File `$debugFile -Append
    "ERROR:`$(`$_.Exception.Message)" | Out-File '$resultPath'
}
"@
    Set-Content -Path $runnerPath -Value $runnerContent -Encoding UTF8

    # Launch as admin user (hidden window)
    try {
        Start-Process powershell.exe -Credential $credential -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$runnerPath`"" -WindowStyle Hidden
    }
    catch {
        # Cleanup
        Remove-Item $runnerPath -Force -ErrorAction SilentlyContinue
        return [pscustomobject]@{ Success = $false; OperationId = $null; Output = $null; ErrorMessage = "Failed to launch runner: $($_.Exception.Message)" }
    }

    if ($ReturnPaths) {
        # Caller will poll for result and clean up themselves
        return [pscustomobject]@{
            Success      = $true
            ResultPath   = $resultPath
            RunnerPath   = $runnerPath
            DebugPath    = $debugPath
            ErrorMessage = $null
        }
    }

    if (-not $WaitForResult) {
        # Fire and forget — schedule cleanup after enough time for the runner to finish
        $cleanupDelay = $TimeoutSeconds + 60
        $cleanupPaths = @($runnerPath, $resultPath, $debugPath)
        Start-Job -ScriptBlock {
            param($paths, $delay)
            Start-Sleep -Seconds $delay
            foreach ($p in $paths) { Remove-Item $p -Force -ErrorAction SilentlyContinue }
        } -ArgumentList @(,$cleanupPaths), $cleanupDelay | Out-Null
        return [pscustomobject]@{ Success = $true; OperationId = $null; Output = $null; ErrorMessage = $null }
    }

    # Wait for result file — child needs: ~20s CM module load + $TimeoutSeconds sleep + ~10s overhead
    $waitTotal = $TimeoutSeconds + 90  # generous buffer for CM module import + PSDrive + query
    $elapsed = 0
    while ($elapsed -lt $waitTotal -and -not (Test-Path $resultPath)) {
        Start-Sleep -Seconds 5
        $elapsed += 5
    }

    # Parse result
    $opId = $null
    $output = $null
    $exitCode = -1
    $errorMsg = $null
    $timedOut = $false
    $debugTail = $null

    if (Test-Path $resultPath) {
        $lines = Get-Content $resultPath
        foreach ($line in $lines) {
            if ($line -match '^OperationID:(.*)') { $opId = $Matches[1] }
            elseif ($line -match '^Output:(.*)') { $output = $Matches[1] }
            elseif ($line -match '^ExitCode:(.*)') { $exitCode = [int]$Matches[1] }
            elseif ($line -match '^TimedOut:(.*)') { $timedOut = $Matches[1] -eq 'true' }
            elseif ($line -match '^ERROR:(.*)') { $errorMsg = $Matches[1] }
        }
        Remove-Item $resultPath -Force -ErrorAction SilentlyContinue
    }
    else {
        $errorMsg = 'Timed out waiting for runner process'
        $timedOut = $true
    }

    if (Test-Path $debugPath) {
        try {
            $debugLines = Get-Content $debugPath -ErrorAction Stop
            if ($debugLines) {
                $tailCount = [Math]::Min(8, $debugLines.Count)
                $debugTail = (($debugLines | Select-Object -Last $tailCount) -join ' || ')
            }
        }
        catch { }
    }

    if (-not $errorMsg -and $timedOut) {
        $errorMsg = "SCCM script status timed out after ${TimeoutSeconds}s"
    }
    if (-not $errorMsg -and $exitCode -ne 0) {
        $errorMsg = "Remote script returned exit code $exitCode"
    }
    if ($errorMsg -and $debugTail) {
        $errorMsg = "$errorMsg | Debug: $debugTail"
    }

    # Cleanup
    Remove-Item $runnerPath -Force -ErrorAction SilentlyContinue
    Remove-Item $debugPath -Force -ErrorAction SilentlyContinue
    $success = (-not $errorMsg) -and (-not $timedOut) -and ($exitCode -eq 0)
    return [pscustomobject]@{
        Success      = $success
        OperationId  = $opId
        Output       = $output
        ExitCode     = $exitCode
        TimedOut     = $timedOut
        ErrorMessage = $errorMsg
    }
}

# Call Graph API: use SDK (Invoke-MgGraphRequest) when connected via interactive auth; token path only if we had device code
function Invoke-GraphApi {
    param(
        [string]$Method = 'GET',
        [string]$Uri,
        [object]$Body = $null,
        [string]$ContentType = 'application/json'
    )
    if ($script:GraphAccessToken) {
        $headers = @{
            'Authorization' = "Bearer $script:GraphAccessToken"
            'Content-Type'  = $ContentType
        }
        $params = @{
            Method     = $Method
            Uri        = $Uri
            Headers    = $headers
            ErrorAction = 'Stop'
        }
        if ($Body -and $Method -ne 'GET') {
            $params['Body'] = if ($Body -is [string]) { $Body } else { $Body | ConvertTo-Json -Depth 8 }
        }
        return Invoke-RestMethod @params
    }
    if ($Body -and $Method -eq 'POST') {
        return Invoke-MgGraphRequest -Method $Method -Uri $Uri -Body $Body -ContentType $ContentType -ErrorAction Stop
    }
    return Invoke-MgGraphRequest -Method $Method -Uri $Uri -ErrorAction Stop
}

function Connect-GraphInfrastructure {
    $targetName = 'Microsoft Graph / Entra / Intune'

    # Load Graph like the working searchpc script: try user profile first, then C:\Modules / default
    $authManifest = "$env:USERPROFILE\Documents\WindowsPowerShell\Modules\Microsoft.Graph.Authentication\Microsoft.Graph.Authentication.psd1"
    try {
        if (Test-Path -LiteralPath $authManifest) {
            Import-Module -Name $authManifest -ErrorAction Stop
        }
        else {
            Import-Module Microsoft.Graph.Authentication -ErrorAction Stop
        }
    }
    catch {
        return New-ConnectionStatus -Target $targetName -IsConnected:$false -Message 'Microsoft.Graph.Authentication module not found. Copy the Microsoft Graph modules into the project Modules folder or install them on this machine.'
    }

    # Scopes must match what the tenant has granted to the app you sign in with (e.g. "Microsoft Graph PowerShell").
    # Minimal = all script-relevant scopes except PIM activation and BitLocker read. Full = Minimal + those two.
    $minimalScopes = @(
        'User.Read.All'
        'Directory.Read.All'
        'Device.Read.All'
        'Device.ReadWrite.All'
        'DeviceManagementManagedDevices.Read.All'
        'DeviceManagementManagedDevices.ReadWrite.All'
        'DeviceManagementConfiguration.Read.All'
        'RoleManagement.Read.Directory'
        'GroupMember.ReadWrite.All'
    )
    $fullScopes = $minimalScopes + @(
        'RoleAssignmentSchedule.ReadWrite.Directory'   # PIM role activation
        'BitlockerKey.Read.All'                        # BitLocker recovery key read
    )
    $requiredScopes = if ($Global:CloudMode -eq 'Full') { $fullScopes } else { $minimalScopes }

    try {
        $ctx = Get-MgContext -ErrorAction SilentlyContinue
        $needConnect = (-not $ctx -or -not $ctx.Account)
        if (-not $needConnect) {
            $currentScopes = @()
            try { $currentScopes = @($ctx.Scopes) } catch { }
            foreach ($s in $requiredScopes) {
                if ($currentScopes -notcontains $s) { $needConnect = $true; break }
            }
        }

        if ($needConnect) {
            try { Disconnect-MgGraph -ErrorAction SilentlyContinue | Out-Null } catch { }
            Write-Host "Connecting to Microsoft Graph. Approve the sign-in prompt (browser or dialog)..." -ForegroundColor Yellow
            Connect-MgGraph -Scopes $requiredScopes -ErrorAction Stop
        }

        $ctx = Get-MgContext -ErrorAction Stop
        if ($ctx -and $ctx.Account) {
            return New-ConnectionStatus -Target $targetName -IsConnected:$true -Message "Graph Connected as $($ctx.Account)"
        }
        return New-ConnectionStatus -Target $targetName -IsConnected:$false -Message 'Graph context could not be established.'
    }
    catch {
        return New-ConnectionStatus -Target $targetName -IsConnected:$false -Message "Graph connectivity failed: $($_.Exception.Message)"
    }
}

# Read-only PIM role status (Minimal mode): uses RoleManagement.Read.Directory only; no activation.
function Get-EntraPimRoleStatusReadOnly {
    $rolesToCheck = @('Authentication Administrator', 'Cloud Device Administrator', 'BitLocker Recovery Key Reader')
    $roleStates = @()
    try {
        $me = Invoke-GraphApi -Method GET -Uri 'https://graph.microsoft.com/v1.0/me?$select=id,userPrincipalName'
        $meId = $me.id
        if (-not $meId) { return @() }
    }
    catch { return @() }

    $nowUtc = [DateTime]::UtcNow
    foreach ($roleName in $rolesToCheck) {
        $state = [pscustomobject]@{ Role = $roleName; Active = $false; Attempted = $false; Message = ''; ExpiryUtc = $null }
        try {
            $safeName = $roleName.Replace("'", "''")
            $filter = [uri]::EscapeDataString(("displayName eq '{0}'" -f $safeName))
            $roleDefRes = Invoke-GraphApi -Method GET -Uri ("https://graph.microsoft.com/v1.0/roleManagement/directory/roleDefinitions?`$filter={0}&`$select=id,displayName" -f $filter)
            $roleDef = @($roleDefRes.value) | Select-Object -First 1
            if (-not $roleDef -or -not $roleDef.id) { $state.Message = 'Role not in tenant.'; $roleStates += $state; continue }
            $roleDefId = $roleDef.id

            $activeFilter = [uri]::EscapeDataString(("principalId eq '{0}' and roleDefinitionId eq '{1}'" -f $meId, $roleDefId))
            $activeRes = Invoke-GraphApi -Method GET -Uri ("https://graph.microsoft.com/v1.0/roleManagement/directory/roleAssignmentScheduleInstances?`$filter={0}" -f $activeFilter)
            $activeInstances = @($activeRes.value)
            $isActive = $false
            $latestEnd = $null
            foreach ($inst in $activeInstances) {
                if (-not $inst.endDateTime) { $isActive = $true; $latestEnd = $null; break }
                try {
                    $endUtc = ([datetime]$inst.endDateTime).ToUniversalTime()
                    if ($endUtc -gt $nowUtc) {
                        $isActive = $true
                        if (-not $latestEnd -or $endUtc -gt $latestEnd) { $latestEnd = $endUtc }
                    }
                }
                catch { }
            }
            if ($isActive) {
                $state.Active = $true
                $state.ExpiryUtc = $latestEnd
                $state.Message = if ($latestEnd) { ('Active (until {0} UTC)' -f $latestEnd.ToString('HH:mm')) } else { 'Active' }
            }
            else {
                $eligFilter = [uri]::EscapeDataString(("principalId eq '{0}' and roleDefinitionId eq '{1}'" -f $meId, $roleDefId))
                $eligRes = Invoke-GraphApi -Method GET -Uri ("https://graph.microsoft.com/v1.0/roleManagement/directory/roleEligibilityScheduleInstances?`$filter={0}" -f $eligFilter)
                $eligibleInstances = @($eligRes.value)
                $state.Message = if ($eligibleInstances -and $eligibleInstances.Count -gt 0) { 'Inactive (eligible)' } else { 'Not eligible' }
            }
            $roleStates += $state
        }
        catch {
            $state.Message = 'Read failed'
            $roleStates += $state
        }
    }
    return @($roleStates)
}

function Enable-EntraPimRolesActive {
    param(
        [string]$Duration = 'PT8H',
        [string]$Justification = 'Admin utility startup'
    )

    $targetName = 'Entra PIM roles'
    $rolesToEnsure = @(
        'Authentication Administrator'
        'Cloud Device Administrator'
        'BitLocker Recovery Key Reader'
    )

    try {
        $me = Invoke-GraphApi -Method GET -Uri 'https://graph.microsoft.com/v1.0/me?$select=id,userPrincipalName'
        $meId = $me.id
        if (-not $meId) { throw 'Could not determine current user id from /me.' }
    }
    catch {
        return New-ConnectionStatus -Target $targetName -IsConnected:$false -Message "Unable to query current user (/me): $($_.Exception.Message)"
    }

    $nowUtc = [DateTime]::UtcNow
    $roleStates = @()
    $missing = @()
    $failures = @()

    foreach ($roleName in $rolesToEnsure) {
        $state = [pscustomobject]@{
            Role      = $roleName
            Active    = $false
            Attempted = $false
            Message   = ''
            ExpiryUtc = $null
        }

        try {
            $safeName = $roleName.Replace("'", "''")
            $filter = [uri]::EscapeDataString(("displayName eq '{0}'" -f $safeName))
            $roleDefRes = Invoke-GraphApi -Method GET -Uri ("https://graph.microsoft.com/v1.0/roleManagement/directory/roleDefinitions?`$filter={0}&`$select=id,displayName" -f $filter)
            $roleDef = @($roleDefRes.value) | Select-Object -First 1
            if (-not $roleDef -or -not $roleDef.id) {
                $state.Message = 'Role definition not found in tenant.'
                $missing += $roleName
                $roleStates += $state
                continue
            }

            $roleDefId = $roleDef.id

            $activeFilter = [uri]::EscapeDataString(("principalId eq '{0}' and roleDefinitionId eq '{1}'" -f $meId, $roleDefId))
            $activeRes = Invoke-GraphApi -Method GET -Uri ("https://graph.microsoft.com/v1.0/roleManagement/directory/roleAssignmentScheduleInstances?`$filter={0}" -f $activeFilter)
            $activeInstances = @($activeRes.value)

            $isActive = $false
            $latestEnd = $null
            foreach ($inst in $activeInstances) {
                if (-not $inst.endDateTime) {
                    $isActive = $true
                    $latestEnd = $null
                    break
                }
                try {
                    $endUtc = ([datetime]$inst.endDateTime).ToUniversalTime()
                    if ($endUtc -gt $nowUtc) {
                        $isActive = $true
                        if (-not $latestEnd -or $endUtc -gt $latestEnd) {
                            $latestEnd = $endUtc
                        }
                    }
                }
                catch { }
            }

            if ($isActive) {
                $state.Active = $true
                $state.ExpiryUtc = $latestEnd
                if ($latestEnd) {
                    $state.Message = ('Already active (expires {0} UTC).' -f $latestEnd.ToString('yyyy-MM-dd HH:mm'))
                }
                else {
                    $state.Message = 'Already active.'
                }
                $roleStates += $state
                continue
            }

            $eligFilter = [uri]::EscapeDataString(("principalId eq '{0}' and roleDefinitionId eq '{1}'" -f $meId, $roleDefId))
            $eligRes = Invoke-GraphApi -Method GET -Uri ("https://graph.microsoft.com/v1.0/roleManagement/directory/roleEligibilityScheduleInstances?`$filter={0}" -f $eligFilter)
            $eligibleInstances = @($eligRes.value)

            if (-not $eligibleInstances -or $eligibleInstances.Count -lt 1) {
                $state.Message = 'Not eligible for this role (PIM).'
                $missing += $roleName
                $roleStates += $state
                continue
            }

            $state.Attempted = $true

            $body = @{
                action           = 'selfActivate'
                principalId      = $meId
                roleDefinitionId = $roleDefId
                directoryScopeId = '/'
                justification    = $Justification
                scheduleInfo     = @{
                    startDateTime = (Get-Date).ToUniversalTime().ToString('o')
                    expiration    = @{
                        type     = 'AfterDuration'
                        duration = $Duration
                    }
                }
            }

            $null = Invoke-GraphApi -Method POST -Uri 'https://graph.microsoft.com/v1.0/roleManagement/directory/roleAssignmentScheduleRequests' -Body $body
            $state.Active = $true
            $state.Message = "Activated (Duration $Duration)."
            $roleStates += $state
        }
        catch {
            $msg = $_.Exception.Message
            $state.Message = $msg
            $failures += $roleName
            $roleStates += $state
        }
    }

    $Global:CloudState.Roles = @($roleStates)

    $allActive = -not ($roleStates | Where-Object { -not $_.Active })
    if ($allActive) {
        return New-ConnectionStatus -Target $targetName -IsConnected:$true -Message 'All required PIM roles are active.'
    }

    $notActive = @($roleStates | Where-Object { -not $_.Active } | ForEach-Object { $_.Role })
    $summary = 'Missing/Inactive roles: ' + ($notActive -join ', ')
    return New-ConnectionStatus -Target $targetName -IsConnected:$false -Message $summary
}

function Invoke-CloudRoleActivationAttempt {
    param(
        [switch]$Quiet
    )

    if (-not $Quiet) {
        Write-Host ''
        Write-Host '=== Cloud role activation (PIM) ===' -ForegroundColor Cyan
        Write-Host 'Attempting to connect to Graph and activate required Entra roles...' -ForegroundColor DarkGray
    }

    $graphStatus = Connect-GraphInfrastructure
    $rolesStatus = $null

    if ($graphStatus.IsConnected) {
        if ($Global:CloudMode -eq 'Full') {
            $rolesStatus = Enable-EntraPimRolesActive
            $msg = if ($rolesStatus.IsConnected) {
                'Cloud ready (Graph connected + roles active).'
            }
            else {
                'Cloud disabled (roles not active). Press R in the menu to retry.'
            }
            Set-CloudState -GraphOk:$true -RolesOk:$rolesStatus.IsConnected -Message $msg -Roles $Global:CloudState.Roles
        }
        else {
            # Minimal = read-only; no PIM activation (avoids RoleAssignmentSchedule consent)
            $rolesStatus = New-ConnectionStatus -Target 'Entra PIM roles' -IsConnected:$false -Message 'Skipped (Minimal mode is read-only).'
            Set-CloudState -GraphOk:$true -RolesOk:$false -Message 'Graph connected (Minimal mode; compliance only).' -Roles @()
        }
    }
    else {
        $rolesStatus = New-ConnectionStatus -Target 'Entra PIM roles' -IsConnected:$false -Message 'Skipped (Graph not connected).'
        Set-CloudState -GraphOk:$false -RolesOk:$false -Message:'Cloud disabled (Graph not connected). Press R in the menu to retry.' -Roles:@()
    }

    if (-not $Quiet) {
        foreach ($r in @($graphStatus, $rolesStatus)) {
            $tag = if ($r.Status -eq 'OK') { '[OK]  ' } else { '[FAIL]' }
            $color = if ($r.Status -eq 'OK') { 'Green' } else { 'Red' }
            Write-Host ("{0} {1} - {2}" -f $tag, $r.Target, $r.Message) -ForegroundColor $color
        }
    }

    return [pscustomobject]@{
        GraphStatus = $graphStatus
        RolesStatus = $rolesStatus
        CloudOk     = $Global:CloudState.CloudOk
    }
}
function Test-InfrastructureConnections {
    param(
        $Config,
        [System.Management.Automation.PSCredential]$Credential
    )

    $width = Get-ConsoleWidth
    $valTitle = '=== Validating infrastructure connections ==='
    $padVal = [Math]::Max(0, [int](($width - $valTitle.Length) / 2))
    Write-Host ''
    Write-Host (' ' * $padVal + $valTitle) -ForegroundColor Cyan

    if (-not $Config) {
        $Config = Get-AdminConfig
    }
    if (-not $Credential -and -not $script:RunningAsConfigAdmin) {
        $Credential = Get-AdminCredential
    }

    $results = @()
    $results += Connect-ActiveDirectory -Credential $Credential -Config $Config
    $results += Connect-SCCM -Config $Config -Credential $Credential

    # Cloud / Graph check as part of infrastructure validation
    if ($Global:CloudMode -ne 'Off') {
        if ($Global:CloudMode -eq 'Minimal') {
            # Minimal = all script scopes except PIM activation + BitLocker.
            # Just test Graph connectivity; do not attempt PIM activation.
            $graphStatus = Connect-GraphInfrastructure
            $results += New-ConnectionStatus -Target 'Cloud (Minimal)' -IsConnected:$graphStatus.IsConnected -Message $graphStatus.Message

            # Update CloudState so the main menu/banner can use it. Populate Roles read-only so menu can show Active/Inactive.
            if ($graphStatus.IsConnected) {
                $readOnlyRoles = Get-EntraPimRoleStatusReadOnly
                Set-CloudState -GraphOk:$true -RolesOk:$false -Message:'Cloud (Minimal) connected (no PIM/BitLocker).' -Roles:$readOnlyRoles
            }
            else {
                Set-CloudState -GraphOk:$false -RolesOk:$false -Message:'Cloud disabled (Graph not connected).' -Roles:@()
            }
        }
        else {
            # Full = Graph + PIM activation and (optionally) BitLocker read.
            $cloudAttempt = Invoke-CloudRoleActivationAttempt -Quiet
            if ($cloudAttempt.GraphStatus) {
                $results += New-ConnectionStatus -Target $cloudAttempt.GraphStatus.Target -IsConnected:$cloudAttempt.GraphStatus.IsConnected -Message $cloudAttempt.GraphStatus.Message
            }
            if ($cloudAttempt.RolesStatus) {
                $results += New-ConnectionStatus -Target $cloudAttempt.RolesStatus.Target -IsConnected:$cloudAttempt.RolesStatus.IsConnected -Message $cloudAttempt.RolesStatus.Message
            }
        }
    }

    foreach ($r in $results) {
        $tag = if ($r.Status -eq 'OK') { '[OK]  ' } else { '[FAIL]' }
        $color = if ($r.Status -eq 'OK') { 'Green' } else { 'Red' }
        $line = "{0} {1} - {2}" -f $tag, $r.Target, $r.Message
        $padLine = [Math]::Max(0, [int](($width - $line.Length) / 2))
        Write-Host (' ' * $padLine + $line) -ForegroundColor $color
    }

    $adOk = [bool](@($results | Where-Object { $_.Target -eq 'Active Directory' } | Select-Object -First 1).IsConnected)
    $sccmOk = [bool](@($results | Where-Object { $_.Target -eq 'SCCM' } | Select-Object -First 1).IsConnected)
    $criticalOk = ($adOk -and $sccmOk)

    return [pscustomobject]@{
        CriticalConnected = $criticalOk
        CloudConnected    = [bool]$Global:CloudState.CloudOk
        Results           = $results
    }
}

function Show-MainMenu {
    Clear-InputBuffer
    Clear-Host
    Reset-ConsoleColors

    $width = Get-ConsoleWidth

    $title = 'Unified Infrastructure Admin Utility'
    $subtitle = if ($Global:CloudMode -ne 'Off') { 'Central console for AD / SCCM / Entra / Intune tasks' } else { 'AD + SCCM (cloud off)' }
    $borderChar = '_'

    $borderLine = ($borderChar * [Math]::Min(60, $title.Length + 16))

    $pad = [Math]::Max(0, [int](($width - $title.Length) / 2))
    $padSub = [Math]::Max(0, [int](($width - $subtitle.Length) / 2))
    $padBorder = [Math]::Max(0, [int](($width - $borderLine.Length) / 2))

    Write-Host ''
    Write-Host (' ' * $padBorder + $borderLine) -ForegroundColor DarkGray
    Write-Host (' ' * $pad + $title) -ForegroundColor Cyan
    Write-Host (' ' * $padSub + $subtitle) -ForegroundColor DarkGray
    Write-Host (' ' * $padBorder + $borderLine) -ForegroundColor DarkGray
    Write-Host ''

    if ($Global:CloudMode -ne 'Off') {
        if (-not $Global:CloudState.CloudOk) {
            $cloudLine = 'Cloud not connected. Use [R] to retry.'
            $cPad = [Math]::Max(0, [int](($width - $cloudLine.Length) / 2))
            Write-Host (' ' * $cPad + $cloudLine) -ForegroundColor Yellow
            Write-Host ''
        }

        # Show PIM role status when cloud is on and we have role data (Full = may show Active; Minimal = typically Inactive)
        if ($Global:CloudState.Roles -and $Global:CloudState.Roles.Count -gt 0) {
            $roles = @($Global:CloudState.Roles | Where-Object { $_.Role -in @('Authentication Administrator','Cloud Device Administrator') })
            if ($roles.Count -gt 0) {
                $parts = @()
                $jerusalemTz = [TimeZoneInfo]::FindSystemTimeZoneById('Israel Standard Time')
                foreach ($r in $roles) {
                    $statusText = if ($r.Active) { 'Active' } else { 'Inactive' }
                    if ($r.ExpiryUtc) {
                        $expiryJerusalem = [TimeZoneInfo]::ConvertTimeFromUtc([datetime]$r.ExpiryUtc, $jerusalemTz)
                        $statusText = "{0} (Till {1})" -f $statusText, $expiryJerusalem.ToString('HH:mm')
                    }
                    $parts += ("{0}: {1}" -f $r.Role, $statusText)
                }
                $pimLine = 'PIM roles - ' + ($parts -join '  |  ')
                $pPad = [Math]::Max(0, [int](($width - $pimLine.Length) / 2))
                Write-Host (' ' * $pPad + $pimLine) -ForegroundColor DarkGray
                Write-Host ''
            }
        }
    }
    else {
        $cloudLine = 'Cloud offline (Entra/Intune tasks unavailable).'
        $cPad = [Math]::Max(0, [int](($width - $cloudLine.Length) / 2))
        Write-Host (' ' * $cPad + $cloudLine) -ForegroundColor DarkGray
        Write-Host ''
    }

    # Main menu: categories
    $optionPad = [Math]::Max(0, [int](($width - 50) / 2))
    $indent = ' ' * $optionPad

    Write-Host ($indent) -NoNewline
    Write-Host "[" -NoNewline; Write-Host "1" -ForegroundColor Green -NoNewline; Write-Host "] User Tools" -ForegroundColor White

    Write-Host ($indent) -NoNewline
    Write-Host "[" -NoNewline; Write-Host "2" -ForegroundColor Green -NoNewline; Write-Host "] Computer Tools" -ForegroundColor White

    Write-Host ($indent) -NoNewline
    Write-Host "[" -NoNewline; Write-Host "3" -ForegroundColor Green -NoNewline; Write-Host "] Cloud Tools" -ForegroundColor White

    Write-Host ($indent) -NoNewline
    Write-Host "[" -NoNewline; Write-Host "4" -ForegroundColor Green -NoNewline; Write-Host "] Utilities" -ForegroundColor White

    Write-Host ''

    # Maintenance actions
    Write-Host ($indent) -NoNewline
    Write-Host "[" -NoNewline; Write-Host "R" -ForegroundColor Green -NoNewline; Write-Host "]" -NoNewline; Write-Host " Reconnect" -ForegroundColor Cyan
    Write-Host ($indent) -NoNewline
    Write-Host "[" -NoNewline; Write-Host "C" -ForegroundColor Green -NoNewline; Write-Host "]" -NoNewline; Write-Host " Clear Cached Credentials" -ForegroundColor Red

    Write-Host ($indent) -NoNewline
    Write-Host "[" -NoNewline; Write-Host "0" -ForegroundColor Green -NoNewline; Write-Host "] Exit" -ForegroundColor White
    Write-Host ''
    $escapeLine = 'Escape = exit prompt here, back/cancel inside tasks'
    $padEsc = [Math]::Max(0, [int](($width - $escapeLine.Length) / 2))
    Write-Host (' ' * $padEsc + $escapeLine) -ForegroundColor DarkGray
    Write-Host (' ' * $padBorder + $borderLine) -ForegroundColor DarkGray
    $creditLine = 'by Your Name'
    $padCredit = [Math]::Max(0, [int](($width - $creditLine.Length) / 2))
    Write-Host (' ' * $padCredit + $creditLine) -ForegroundColor DarkGray
    Write-Host ''
    Show-StickmanArt -Width $width

    $validKeys = @('1','2','3','4','R','C','0')
    $secretCombo = @('UpArrow','DownArrow','LeftArrow','RightArrow','LeftArrow','UpArrow','DownArrow')
    $secretIndex = 0

    do {
        $key = Read-KeyNoEcho
        if ($key.Key -eq 'Escape') { return 'ESCAPE' }
        $selection = Get-KeySelectionChar -KeyInfo $key
        if ($validKeys -contains $selection) { return $selection }
        # Secret arrow combos
        $keyName = try { [string]$key.Key } catch { '' }
        if ($keyName -eq $secretCombo[$secretIndex]) {
            $secretIndex++
            if ($secretIndex -ge $secretCombo.Count) { return 'TEST' }
        }
        else {
            $secretIndex = if ($keyName -eq $secretCombo[0]) { 1 } else { 0 }
        }

    } while ($true)
}

function Show-CategoryMenu {
    param([string]$CategoryId)

    Clear-InputBuffer
    Clear-Host
    Reset-ConsoleColors
    $tasks = $script:MenuCategories[$CategoryId]
    if (-not $tasks) {
        return 'BACK'
    }

    $width = Get-ConsoleWidth
    $optionPad = [Math]::Max(0, [int](($width - 50) / 2))
    $indent = ' ' * $optionPad

    $categoryTitle = Get-MenuCategoryTitle -CategoryId $CategoryId

    $subtitle = if ($Global:CloudMode -ne 'Off') { 'Central console for AD / SCCM / Entra / Intune tasks' } else { 'AD + SCCM (cloud off)' }
    $borderChar = '_'
    $borderLine = ($borderChar * [Math]::Min(60, $categoryTitle.Length + 16))
    $padTitle = [Math]::Max(0, [int](($width - $categoryTitle.Length) / 2))
    $padSub = [Math]::Max(0, [int](($width - $subtitle.Length) / 2))
    $padBorder = [Math]::Max(0, [int](($width - $borderLine.Length) / 2))

    Write-Host ''
    Write-Host (' ' * $padBorder + $borderLine) -ForegroundColor DarkGray
    Write-Host (' ' * $padTitle + $categoryTitle) -ForegroundColor Cyan
    Write-Host (' ' * $padSub + $subtitle) -ForegroundColor DarkGray
    Write-Host (' ' * $padBorder + $borderLine) -ForegroundColor DarkGray
    Write-Host ''

    if ($Global:CloudMode -ne 'Off') {
        if (-not $Global:CloudState.CloudOk) {
            $cloudLine = 'Cloud not connected. Use [R] to retry.'
            $cPad = [Math]::Max(0, [int](($width - $cloudLine.Length) / 2))
            Write-Host (' ' * $cPad + $cloudLine) -ForegroundColor Yellow
            Write-Host ''
        }
    }
    else {
        $cloudLine = 'Cloud offline (Entra/Intune tasks unavailable).'
        $cPad = [Math]::Max(0, [int](($width - $cloudLine.Length) / 2))
        Write-Host (' ' * $cPad + $cloudLine) -ForegroundColor DarkGray
        Write-Host ''
    }

    $validKeys = @('B')
    foreach ($t in $tasks) {
        $color = if ($t.WIP) { 'Gray' } else { 'White' }
        Write-Host ($indent) -NoNewline
        Write-Host "[" -NoNewline; Write-Host $t.Key -ForegroundColor Green -NoNewline; Write-Host "] $($t.Label)" -ForegroundColor $color
        if (-not ($validKeys -contains $t.Key)) {
            $validKeys = $validKeys + $t.Key
        }
    }

    Write-Host ''
    Write-Host ($indent) -NoNewline
    Write-Host "[" -NoNewline; Write-Host "B" -ForegroundColor Green -NoNewline; Write-Host "] Back" -ForegroundColor Cyan
    Write-Host ''
    $escapeLine = 'Escape = back to menu / cancel task'
    $padEsc = [Math]::Max(0, [int](($width - $escapeLine.Length) / 2))
    Write-Host (' ' * $padEsc + $escapeLine) -ForegroundColor DarkGray
    Write-Host (' ' * $padBorder + $borderLine) -ForegroundColor DarkGray
    $creditLine = 'by Your Name'
    $padCredit = [Math]::Max(0, [int](($width - $creditLine.Length) / 2))
    Write-Host (' ' * $padCredit + $creditLine) -ForegroundColor DarkGray
    Write-Host ''
    Show-StickmanArt -Width $width

    do {
        $key = Read-KeyNoEcho
        if ($key.Key -eq 'Escape') {
            Write-AdminTaskLog -Task 'Menu' -Target 'Selection' -Result 'OK' -Detail 'Category-Back (Escape)'
            return 'BACK'
        }
        $selection = Get-KeySelectionChar -KeyInfo $key
        if ($selection -eq 'B') {
            Write-AdminTaskLog -Task 'Menu' -Target 'Selection' -Result 'OK' -Detail "Category-$CategoryId-Back"
            return 'BACK'
        }
        if ($validKeys -contains $selection) {
            $task = $tasks | Where-Object { $_.Key -eq $selection } | Select-Object -First 1
            if ($task) {
                Write-AdminTaskLog -Task 'Menu' -Target 'Selection' -Result 'OK' -Detail $task.LogDetail
                return $task
            }
        }
    } while ($true)
}

function Invoke-TaskFromCategory {
    param($TaskObj)

    if ($TaskObj.Submenu) {
        Invoke-CategoryLoop -CategoryId $TaskObj.Submenu
        return
    }

    if ($TaskObj.WIP) {
        Write-Host ''
        Write-Centered ("Work in progress... ({0})" -f $TaskObj.Label) 'Yellow'
        Wait-KeyEnter
        return
    }

    # Only dot-source if the function isn't already loaded (startup pre-loads all task scripts).
    if (-not (Get-Command $TaskObj.Function -ErrorAction SilentlyContinue)) {
        $taskScript = if ($TaskObj.Script) { Join-Path $PSScriptRoot "Tasks\$($TaskObj.Script)" } else { $null }
        if (-not $taskScript -or -not (Test-Path -LiteralPath $taskScript)) {
            Write-AdminTaskLog -Task $TaskObj.Label -Target 'Script' -Result 'FAIL' -Detail 'Script not found'
            Write-GeneralLog -Scope $TaskObj.Label -Level 'ERROR' -Context 'Script' -Message "Task script not found: $taskScript"
            Write-Centered "Task script not found: $taskScript" 'Red'
            Wait-KeyEnter
            return
        }
        . $taskScript
    }

    $errorCountBefore = $Error.Count
    $generalLogFile = Get-GeneralLogPath
    $script:TranscriptActive = $false

    Write-GeneralLog -Scope $TaskObj.Label -Level 'INFO' -Context 'Start' -Message "Starting task."

    try {
        # Capture all console output (Write-Host, errors, warnings, etc.) into General log via transcript
        try {
            Start-Transcript -Path $generalLogFile -Append -ErrorAction Stop *>&1 | Out-Null
            $script:TranscriptActive = $true
        }
        catch {
            # If transcript fails (e.g. already active), continue without it; structured lines still go to General
        }
        try {
            & $TaskObj.Function
        }
        finally {
            if ($script:TranscriptActive) {
                try { Stop-Transcript -ErrorAction Stop } catch { }
                $script:TranscriptActive = $false
            }
        }
    }
    catch {
        if ($script:TranscriptActive) {
            try { Stop-Transcript -ErrorAction Stop } catch { }
            $script:TranscriptActive = $false
        }

        # Detect pipeline stop (e.g. rare Ctrl+C leak) and handle gracefully
        $ex = $_.Exception
        $isCancelled = ($ex -is [System.Management.Automation.PipelineStoppedException]) -or
                       ($ex.InnerException -is [System.Management.Automation.PipelineStoppedException]) -or
                       ($ex -is [System.OperationCanceledException])
        if ($isCancelled) {
            Clear-InputBuffer
            Write-AdminTaskLog -Task $TaskObj.Label -Target 'Cancelled' -Result 'Skip' -Detail 'Task cancelled'
            Write-GeneralLog -Scope $TaskObj.Label -Level 'WARN' -Context 'Cancelled' -Message 'Task cancelled.'
            Write-Host ''
            Write-Centered 'Task cancelled -- returning to menu.' 'Yellow'
            Start-Sleep -Milliseconds 800
            return
        }

        $errMsg = $_.Exception.Message
        $fqid = $_.FullyQualifiedErrorId
        Write-AdminTaskLog -Task $TaskObj.Label -Target 'Error' -Result 'FAIL' -Detail $errMsg
        Write-GeneralLog -Scope $TaskObj.Label -Level 'ERROR' -Context 'Exception' -Message ("{0} (FQID={1})" -f $errMsg, $fqid)
        Write-Centered "$($TaskObj.Label) failed: $errMsg" 'Red'
        Wait-KeyEnter
        return
    }

    $newErrors = @()
    if ($Error.Count -gt $errorCountBefore) {
        $delta = $Error.Count - $errorCountBefore
        $newErrors = @($Error[0..($delta - 1)]) 2>$null
    }

    if ($newErrors.Count -gt 0) {
        $firstErr = try { $newErrors[0].Exception.Message } catch { "$($newErrors[0])" }
        $summary = "Non-terminating errors during task: Count={0}, First={1}" -f $newErrors.Count, $firstErr
        Write-GeneralLog -Scope $TaskObj.Label -Level 'ERROR' -Context 'NonTerminating' -Message $summary
    }

    Write-GeneralLog -Scope $TaskObj.Label -Level 'INFO' -Context 'End' -Message 'Task finished.'
}

function Invoke-CategoryLoop {
    param([string]$CategoryId)
    do {
        $taskResult = Show-CategoryMenu -CategoryId $CategoryId
        if ($taskResult -eq 'BACK') { break }
        Invoke-TaskFromCategory -TaskObj $taskResult
    } while ($true)
}

function Start-MainLoop {
    while ($true) {
        $choice = Show-MainMenu

        switch -Regex ($choice) {
            '^[1]$' {
                Write-AdminTaskLog -Task 'Menu' -Target 'Selection' -Result 'OK' -Detail '1-User Tools'
                Invoke-CategoryLoop -CategoryId 'UserTools'
            }
            '^[2]$' {
                Write-AdminTaskLog -Task 'Menu' -Target 'Selection' -Result 'OK' -Detail '2-Computer Tools'
                Invoke-CategoryLoop -CategoryId 'ComputerTools'
            }
            '^[3]$' {
                Write-AdminTaskLog -Task 'Menu' -Target 'Selection' -Result 'OK' -Detail '3-Cloud Tools'
                Invoke-CategoryLoop -CategoryId 'CloudTools'
            }
            '^[4]$' {
                Write-AdminTaskLog -Task 'Menu' -Target 'Selection' -Result 'OK' -Detail '4-Utilities'
                Invoke-CategoryLoop -CategoryId 'Utilities'
            }
            '^[Rr]$' {
                Write-AdminTaskLog -Task 'Menu' -Target 'Selection' -Result 'OK' -Detail 'R-Reconnect'
                $config = Get-AdminConfig
                $credential = $null
                if (-not $script:RunningAsConfigAdmin) { $credential = Get-AdminCredential }
                if (-not $config -or (-not $credential -and -not $script:RunningAsConfigAdmin)) {
                    Invoke-FirstRunSetup
                    $config = Get-AdminConfig
                    if (-not $script:RunningAsConfigAdmin) { $credential = Get-AdminCredential }
                }
                $null = Test-InfrastructureConnections -Config $config -Credential $credential
                $width = Get-ConsoleWidth
                $returnMsg = 'Press any key to return to menu'
                $padReturn = [Math]::Max(0, [int](($width - $returnMsg.Length) / 2))
                Write-Host ''
                Write-Host (' ' * $padReturn + $returnMsg) -ForegroundColor Cyan -NoNewline
                $null = Read-KeyNoEcho
            }
            '^[Cc]$' {
                Write-AdminTaskLog -Task 'Menu' -Target 'Selection' -Result 'OK' -Detail 'C-Clear credentials'
                Clear-CachedCredentials
                Write-Host 'You will be prompted for credentials again on next run or after connection retry.' -ForegroundColor Cyan
                Wait-KeyEnter
            }
            '^ESCAPE$' {
                Write-AdminTaskLog -Task 'Menu' -Target 'Selection' -Result 'OK' -Detail 'Escape-Exit prompt'
                if (Confirm-ExitApplication -Source 'Escape') {
                    Write-Host 'Exiting...' -ForegroundColor Cyan
                    exit
                }
            }
            '^TEST$' {
                Write-AdminTaskLog -Task 'Menu' -Target 'Selection' -Result 'OK' -Detail 'Secret-Test Menu'
                Invoke-CategoryLoop -CategoryId 'TestTools'
            }

            '^[0]$' {
                Write-AdminTaskLog -Task 'Menu' -Target 'Selection' -Result 'OK' -Detail '0-Exit prompt'
                if (Confirm-ExitApplication -Source '0') {
                    Write-Host 'Exiting...' -ForegroundColor Cyan
                    exit
                }
            }
        }
    }
}

function Initialize-And-Run {
    Initialize-CredsFolder

    # RSAT check: offer to install if Active Directory module is missing (once per session)
    $adModule = Get-Module -ListAvailable -Name ActiveDirectory | Select-Object -First 1
    if (-not $adModule) {
        $width = Get-ConsoleWidth
        $msg1 = 'RSAT Active Directory tools were not found. They are required for this utility.'
        $msg2 = 'Install now? (Requires Administrator.) [Y] Yes [N] No'
        Write-Host ''
        Write-Host (' ' * [Math]::Max(0, [int](($width - $msg1.Length) / 2)) + $msg1) -ForegroundColor Yellow
        $padMsg2 = [Math]::Max(0, [int](($width - $msg2.Length) / 2))
        Write-Host (' ' * $padMsg2 + $msg2 + ' ') -ForegroundColor Cyan -NoNewline
        do {
            $keyR = Read-KeyNoEcho
            $chR = Get-KeySelectionChar -KeyInfo $keyR
            if ($keyR.Key -eq 'Escape') { $chR = 'N'; break }
            if ($chR -eq 'Y' -or $chR -eq 'N') { Write-Host $chR; break }
        } while ($true)
        if ($chR -ne 'Y') {
            $exitMsg = 'Exiting. Install RSAT manually (run Scripts\Install-RSAT.ps1 as Administrator) then run this script again.'
            Write-Host (' ' * [Math]::Max(0, [int](($width - $exitMsg.Length) / 2)) + $exitMsg) -ForegroundColor Cyan
            return
        }
        Write-Host ''
        $waitMsg = 'This might take a while. An Administrator window will open.'
        Write-Host (' ' * [Math]::Max(0, [int](($width - $waitMsg.Length) / 2)) + $waitMsg) -ForegroundColor Cyan
        $installScript = Join-Path $PSScriptRoot 'Scripts\Install-RSAT.ps1'
        if (-not (Test-Path -LiteralPath $installScript)) {
            Write-Centered 'Install script not found: Scripts\Install-RSAT.ps1' 'Red'
            return
        }
        $timeoutSeconds = 90 * 60   # 90 minutes
        $pollIntervalSeconds = 10
        $proc = $null
        try {
            $proc = Start-Process -FilePath 'powershell.exe' -ArgumentList '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $installScript -Verb RunAs -PassThru
        }
        catch {
            Write-Centered 'Installation was not started (e.g. UAC cancelled).' 'Yellow'
            $adModule = Get-Module -ListAvailable -Name ActiveDirectory | Select-Object -First 1
            if (-not $adModule) {
                Write-Centered 'Run this script again after installing RSAT or restarting PowerShell.' 'Yellow'
                return
            }
        }
        if ($proc) {
            $elapsed = 0
            while (-not $proc.HasExited -and $elapsed -lt $timeoutSeconds) {
                Start-Sleep -Seconds $pollIntervalSeconds
                $elapsed += $pollIntervalSeconds
            }
            if (-not $proc.HasExited) {
                $proc.Kill()
                Write-Centered 'Installation timed out. Try running Scripts\Install-RSAT.ps1 as Administrator manually.' 'Red'
            }
            else {
                try {
                    if ($proc.ExitCode -ne 0) {
                        Write-Centered 'Installation failed or was cancelled.' 'Red'
                    }
                }
                catch { }
            }
        }
        $adModule = Get-Module -ListAvailable -Name ActiveDirectory | Select-Object -First 1
        if (-not $adModule) {
            $restartMsg = 'Installation may require a new PowerShell session or logoff. Please run this script again after restarting PowerShell.'
            Write-Host (' ' * [Math]::Max(0, [int](($width - $restartMsg.Length) / 2)) + $restartMsg) -ForegroundColor Yellow
            return
        }
    }

    $config = Get-AdminConfig
    $script:RunningAsConfigAdmin = ($config -and -not [string]::IsNullOrWhiteSpace($config.AdminUserName) -and ($env:USERNAME -ieq $config.AdminUserName))
    $credential = $null
    if (-not $script:RunningAsConfigAdmin) {
        $credential = Get-AdminCredential
    }

    if (-not $config -or (-not $credential -and -not $script:RunningAsConfigAdmin)) {
        Invoke-FirstRunSetup
        $config = Get-AdminConfig
        $script:RunningAsConfigAdmin = ($config -and -not [string]::IsNullOrWhiteSpace($config.AdminUserName) -and ($env:USERNAME -ieq $config.AdminUserName))
        if (-not $script:RunningAsConfigAdmin) {
            $credential = Get-AdminCredential
        }
    }

    # Dot-source all task scripts once at startup so functions are available without re-reading from disk each time.
    foreach ($category in $script:MenuCategories.Values) {
        foreach ($task in $category) {
            if ($task.Script) {
                $scriptPath = Join-Path $PSScriptRoot "Tasks\$($task.Script)"
                if (Test-Path -LiteralPath $scriptPath) { . $scriptPath }
            }
        }
    }

    if ($env:SKIP_INFRA_CHECKS -eq '1') {
        Write-AdminTaskLog -Task 'Validation' -Target 'Skip' -Result 'OK' -Detail 'SKIP_INFRA_CHECKS=1'
        Write-Host 'SKIP_INFRA_CHECKS=1 detected. Skipping AD/SCCM/Graph validation and showing the main menu directly.' -ForegroundColor Yellow
        Start-MainLoop
        return
    }

    $width = Get-ConsoleWidth
    while ($true) {
        $conn = Test-InfrastructureConnections -Config $config -Credential $credential
        foreach ($r in $conn.Results) {
            Write-AdminTaskLog -Task 'Validation' -Target $r.Target -Result $r.Status -Detail $r.Message
        }
        if ($conn.CriticalConnected) {
            Write-Host ''
            Write-Centered 'AD and SCCM are connected.' 'Green'
            if ($Global:CloudMode -eq 'Off') {
                Write-Centered 'Cloud offline (Entra/Intune tasks unavailable).' 'DarkGray'
            }
            elseif ($Global:CloudMode -eq 'Minimal') {
                if ($Global:CloudState.CloudOk) {
                    Write-Centered 'Cloud (Minimal) connected (no PIM/BitLocker).' 'DarkGray'
                }
            }
            else {
                if (-not $Global:CloudState.CloudOk) {
                    Write-Centered 'Cloud not fully ready. Use [R] in the menu to retry.' 'DarkGray'
                }
            }
            Wait-KeyEnter -Prompt 'Press any key to continue to the main menu'
            Write-AdminTaskLog -Task 'Menu' -Target 'Validation' -Result 'OK' -Detail 'Entering main menu'
            break
        }

        Write-Host ''
        Write-Centered 'One or more critical connections failed (AD and/or SCCM).' 'Red'
        $actionPrompt = '[R]Retry, [C]Clear cached credentials, or [E]Exit?'
        $padAction = [Math]::Max(0, [int](($width - ($actionPrompt.Length + 2)) / 2))
        Write-Host (' ' * $padAction + $actionPrompt + ' ') -ForegroundColor Cyan -NoNewline
        do {
            $keyAction = Read-KeyNoEcho
            $actionCh = Get-KeySelectionChar -KeyInfo $keyAction
            if ($keyAction.Key -eq 'Escape') { $actionCh = 'E'; break }
            if ($actionCh -eq 'R' -or $actionCh -eq 'C' -or $actionCh -eq 'E') { Write-Host $actionCh; break }
        } while ($true)

        switch ($actionCh) {
            'R' {
                Write-AdminTaskLog -Task 'Validation' -Target 'User' -Result 'OK' -Detail 'Retry'
                continue
            }
            'C' {
                Write-AdminTaskLog -Task 'Validation' -Target 'User' -Result 'OK' -Detail 'Clear credentials'
                Clear-CachedCredentials
                Invoke-FirstRunSetup
                $config = Get-AdminConfig
                $script:RunningAsConfigAdmin = ($config -and -not [string]::IsNullOrWhiteSpace($config.AdminUserName) -and ($env:USERNAME -ieq $config.AdminUserName))
                if (-not $script:RunningAsConfigAdmin) {
                    $credential = Get-AdminCredential
                }
                else {
                    $credential = $null
                }
            }
            'E' {
                Write-Centered 'Exiting per user request.' 'Cyan'
                Write-AdminTaskLog -Task 'Validation' -Target 'User' -Result 'OK' -Detail 'Exit'
                return
            }
        }
    }

    Start-MainLoop
}

try {
    Write-GeneralLog -Scope 'App' -Level 'INFO' -Context 'Startup' -Message 'Application starting.'
}
catch { }

try {
    Initialize-And-Run
}
catch {
    try {
        $errMsg = $_.Exception.Message
        $fqid = $_.FullyQualifiedErrorId
        Write-GeneralLog -Scope 'App' -Level 'FATAL' -Context 'UnhandledException' -Message ("{0} (FQID={1})" -f $errMsg, $fqid)
    }
    catch { }
    throw
}
