<#
    Fix Ded Computer: Re-register a disabled/offline computer across AD, SCCM, Entra, and Intune.
    Called from main.ps1 when user selects Ded PC then [1] Fix Ded Computer.
    Uses Get-AdminConfig, Get-AdminCredential, Write-AdminTaskLog, Write-Centered,
    Invoke-SccmRunScript, Invoke-GraphApi, and other helpers from parent scope.

    Ctrl+N aborts the entire task at supported prompts and shows a summary of completed steps.
    Step-failure prompts and the final retry prompt use the shared Retry/Continue/Escape conventions.
#>

function Invoke-FixDedComputer {

    $taskName = 'Fix-Ded-Computer'
    $config = Get-AdminConfig
    $credential = if (-not $script:RunningAsConfigAdmin) { Get-AdminCredential } else { $null }

    if (-not $config) {
        Write-Host 'Config not found. Run first-time setup from the main menu.' -ForegroundColor Red
        Write-AdminTaskLog -Task $taskName -ComputerName 'N/A' -Target 'N/A' -Result 'FAIL' -Detail 'Config missing'
        Wait-KeyEnter
        return
    }

    # --- Target OU (to be confirmed) ---
    $targetOU = 'OU=WindowsDefender,OU=Windows11,OU=Computers,OU=MainOffice,DC=corp,DC=example,DC=com'

    # Abort signal for Ctrl+N
    $abortSignal = 'FIX_DED_ABORT_CTRL_N'

    Disable-QuickEdit
    try {
    $retryComputerName = $null
    $searchAgain = $true
    while ($searchAgain) {
        $searchAgain = $false
        try {
        Show-TaskScreen -Title 'Fix Ded Computer' -Description 'Re-enable and re-register a disabled computer in AD, Entra, and Intune.'
        $width = Get-ConsoleWidth
        $searchAgainPrompt = 'Search again? (Y / Enter) || Escape = menu '
        $padPrompt = [Math]::Max(0, [int](($width - $searchAgainPrompt.Length) / 2))
        $inputPromptText = 'Computer Name: '
        $padInput = [Math]::Max(0, [int](($width - $inputPromptText.Length - 10) / 2))

        # Helper: show step status line
        function Show-StepStatus {
            param([string]$StepLabel, [string]$Message, [string]$Color = 'Green')
            Write-Centered "$StepLabel $Message" $Color
        }

        function Invoke-SccmRunScriptWithProgress {
            param(
                [Parameter(Mandatory)]
                [string]$Command,
                [Parameter(Mandatory)]
                [string]$Description,
                [Parameter(Mandatory)]
                [string]$ProgressMessage,
                [int]$TimeoutSeconds = 300,
                [switch]$WaitForResult,
                [switch]$ClearBefore
            )

            if ($ClearBefore) { Write-ProgressLine -Clear }
            Write-ProgressLine $ProgressMessage 'DarkGray'
            try {
                return Invoke-SccmRunScript -Command $Command -ComputerName $ComputerName -Description $Description -TimeoutSeconds $TimeoutSeconds -WaitForResult:$WaitForResult
            }
            finally {
                Write-ProgressLine -Clear
            }
        }

        function Get-DsregJoinedState {
            $statusScript = @'
$out = dsregcmd /status 2>&1
$joined = ($out | Select-String 'AzureAdJoined' | Select-Object -First 1)
if ($joined) {
    $joinedText = $joined.ToString().Trim()
    if ($joinedText -match 'AzureAdJoined\s*:\s*YES') {
        Write-Output 'JOINED=YES'
    }
    elseif ($joinedText -match 'AzureAdJoined\s*:\s*NO') {
        Write-Output 'JOINED=NO'
    }
    else {
        Write-Output 'JOINED=UNKNOWN'
    }
    Write-Output "JOINED-LINE:$joinedText"
}
else {
    Write-Output 'JOINED=UNKNOWN'
    Write-Output 'JOINED-LINE:AzureAdJoined line not found'
}
'@
            $statusResult = Invoke-SccmRunScriptWithProgress -Command $statusScript -Description 'DsregStatus' -ProgressMessage 'Checking dsregcmd status...' -TimeoutSeconds 60 -WaitForResult
            $statusOutput = Format-SccmOutput $statusResult.Output
            $joinedState = 'Unknown'
            if ($statusOutput -match 'JOINED=YES') { $joinedState = 'Yes' }
            elseif ($statusOutput -match 'JOINED=NO') { $joinedState = 'No' }

            [pscustomobject]@{
                Success     = $statusResult.Success
                Joined      = $joinedState
                Output      = $statusOutput
                ErrorDetail = Get-SccmFailureDetail -Result $statusResult -DefaultMessage 'dsregcmd /status failed'
            }
        }

        function Get-EntraDeviceRegistrationState {
            $deviceId = $null
            $lastGraphError = $null
            $currentStatus = 'NotFound'

            try {
                $graphUri = "https://graph.microsoft.com/v1.0/devices?`$filter=displayName eq '$ComputerName' and operatingSystem eq 'Windows'&`$select=id,displayName,accountEnabled,registrationDateTime"
                $graphResult = Invoke-GraphApi -Method GET -Uri $graphUri
                $devices = $graphResult.value
                if ($devices -and $devices.Count -gt 0) {
                    $device = $devices[0]
                    $deviceId = $device.id
                    if ($device.accountEnabled -eq $true) {
                        $currentStatus = 'Enabled'
                    }
                    elseif ($device.accountEnabled -eq $false) {
                        $currentStatus = 'Disabled'
                    }
                    else {
                        $currentStatus = 'Pending'
                    }
                }
            }
            catch {
                $lastGraphError = $_.Exception.Message
            }

            [pscustomobject]@{
                Status       = $currentStatus
                DeviceId     = $deviceId
                ErrorDetail  = $lastGraphError
            }
        }

        function Get-CoManagementClientState {
            $coMgmtScript = @'
$result = [ordered]@{
    State = 'Unknown'
    Detail = ''
}

$logPath = Join-Path $env:windir 'CCM\Logs\CoManagementHandler.log'
if (-not (Test-Path -LiteralPath $logPath)) {
    $result.Detail = 'CoManagementHandler.log not found'
    $result | ConvertTo-Json -Compress
    return
}

$tail = @(Get-Content -LiteralPath $logPath -Tail 600 -ErrorAction SilentlyContinue)
$signals = New-Object System.Collections.Generic.List[object]
for ($i = 0; $i -lt $tail.Count; $i++) {
    $line = [string]$tail[$i]
    if ($line -match 'Co-?management is disabled') {
        [void]$signals.Add([pscustomobject]@{ Index = $i; State = 'Disabled'; Line = $line.Trim() })
        continue
    }
    if ($line -match 'Co-?management is enabled|MDM enrollment succeeded|Machine is already enrolled with MDM|Device is already enrolled|MEM authority detected in CSP|CoManagement flags registry key updated|Workload settings initialized|Successfully enrolled in MDM') {
        [void]$signals.Add([pscustomobject]@{ Index = $i; State = 'Enabled'; Line = $line.Trim() })
    }
}

$latestSignal = $signals | Sort-Object Index -Descending | Select-Object -First 1
if ($latestSignal) {
    $result.State = [string]$latestSignal.State
    $result.Detail = [string]$latestSignal.Line
}
else {
    $result.Detail = 'No explicit co-management enabled/disabled indicator found in recent log lines'
}

$result | ConvertTo-Json -Compress
'@

            $coMgmtResult = Invoke-SccmRunScriptWithProgress -Command $coMgmtScript -Description 'CoMgmtState' -ProgressMessage 'Checking co-management state...' -TimeoutSeconds 180 -WaitForResult
            if (-not $coMgmtResult.Success) {
                return [pscustomobject]@{
                    Success = $false
                    State = 'Unknown'
                    Detail = Get-SccmFailureDetail -Result $coMgmtResult -DefaultMessage 'Co-management state check failed'
                }
            }

            try {
                $coMgmtData = ConvertFrom-SccmJsonOutput -Raw ([string]$coMgmtResult.Output)
                return [pscustomobject]@{
                    Success = $true
                    State = [string]$coMgmtData.State
                    Detail = [string]$coMgmtData.Detail
                }
            }
            catch {
                return [pscustomobject]@{
                    Success = $false
                    State = 'Unknown'
                    Detail = 'Unreadable co-management state output'
                }
            }
        }

        # Helper: check if key is Ctrl+N; confirm abort then throw
        function Test-AbortKey {
            param($KeyInfo)
            if ($KeyInfo.Modifiers -band [System.ConsoleModifiers]::Control -and $KeyInfo.Key -eq 'N') {
                Write-Host ''
                $abortPrompt = 'Abort task? (Y = abort, any other key = cancel) '
                $abortPad = [Math]::Max(0, [int](($width - $abortPrompt.Length) / 2))
                Write-Host (' ' * $abortPad + $abortPrompt) -ForegroundColor Red -NoNewline
                $confirm = Read-KeyIncludeKeyDown; Write-Host ''
                $ch = Get-KeySelectionChar -KeyInfo $confirm
                if ($ch -eq 'Y') {
                    throw $abortSignal
                }
                Write-Centered 'Abort cancelled.' 'DarkGray'
                return $true
            }
            return $false
        }

        # Helper: read Y or N only (loops on any other input), checks Ctrl+N
        function Read-YesNo {
            while ($true) {
                $k = Read-KeyIncludeKeyDown
                if (Test-AbortKey -KeyInfo $k) { continue }
                $ch = Get-KeySelectionChar -KeyInfo $k
                if ($ch -eq 'Y') { Write-Host ''; return $true }
                if ($ch -eq 'N') { Write-Host ''; return $false }
                # Ignore all other keys
            }
        }

        function Show-YesNoPrompt {
            param(
                [Parameter(Mandatory)]
                [string]$PromptText,
                [string]$Color = 'Yellow'
            )

            $pad = [Math]::Max(0, [int](($width - $PromptText.Length) / 2))
            Write-Host (' ' * $pad + $PromptText) -ForegroundColor $Color -NoNewline
            return (Read-YesNo)
        }

        function Read-StepFailureAction {
            while ($true) {
                $k = Read-KeyIncludeKeyDown
                if (Test-AbortKey -KeyInfo $k) { continue }
                if ($k.Key -eq 'Escape') { Write-Host ''; return 'Menu' }

                $ch = Get-KeySelectionChar -KeyInfo $k
                if ($ch -eq 'R') { Write-Host ''; return 'Retry' }
                if ($ch -eq 'C' -or $ch -eq 'Y') { Write-Host ''; return 'Continue' }
                if ($ch -eq 'N') { Write-Host ''; return 'Menu' }
            }
        }

        # Helper: show search again prompt and return Y/N
        function Show-SearchAgainPrompt {
            Write-Host (' ' * $padPrompt + $searchAgainPrompt) -ForegroundColor Gray -NoNewline
            while ($true) {
                $k = Read-KeyIncludeKeyDown
                if (Test-AbortKey -KeyInfo $k) {
                    Write-Host ''
                    Write-Host (' ' * $padPrompt + $searchAgainPrompt) -ForegroundColor Gray -NoNewline
                    continue
                }
                if ($k.Key -eq 'Escape') { Write-Host ''; return $false }

                $ch = Get-KeySelectionChar -KeyInfo $k
                if ($ch -eq 'Y' -or $k.Key -eq 'Enter' -or $k.Key -eq 'Return' -or [int]$k.Character -eq 13) {
                    Write-Host ''
                    return $true
                }

                Write-Host ''
                Write-Host (' ' * $padPrompt + $searchAgainPrompt) -ForegroundColor Gray -NoNewline
            }
        }

        function Invoke-EntraPoll {
            param(
                [int]$InitialTimeoutSeconds = 1800,
                [int]$PollIntervalSeconds = 30,
                [int]$ProgressUpdateSeconds = 120,
                [switch]$AllowExtensions,
                [switch]$StopOnFoundNonEnabled,
                [string]$PromptPrefix = 'Polling for Entra device registration'
            )

            $elapsed = 0
            $currentLimit = $InitialTimeoutSeconds
            $lastAnnouncedState = $null
            $deviceId = $null
            $lastGraphError = $null

            while ($true) {
                $pollKey = Read-PendingKeyInfo
                if ($pollKey) {
                    if ($pollKey.Modifiers -band [System.ConsoleModifiers]::Control -and $pollKey.Key -eq 'N') {
                        Write-Host ''
                        $abortPrompt = 'Abort task? (Y = abort, any other key = cancel) '
                        $abortPad = [Math]::Max(0, [int](($width - $abortPrompt.Length) / 2))
                        Write-Host (' ' * $abortPad + $abortPrompt) -ForegroundColor Red -NoNewline
                        $confirm = Read-KeyIncludeKeyDown; Write-Host ''
                        $ch = Get-KeySelectionChar -KeyInfo $confirm
                        if ($ch -eq 'Y') { throw $abortSignal }
                        Write-Centered 'Abort cancelled.' 'DarkGray'
                    }
                    else {
                        $pollCh = Get-KeySelectionChar -KeyInfo $pollKey
                        if ($pollCh -eq 'N') {
                            Write-ProgressLine -Clear
                            Write-Centered 'Stopped waiting.' 'Yellow'
                            return [pscustomobject]@{
                                Status         = 'Stopped'
                                DeviceId       = $deviceId
                                ElapsedSeconds = $elapsed
                                LastGraphError = $lastGraphError
                            }
                        }
                    }
                }

                $currentStatus = 'NotFound'
                try {
                    $graphUri = "https://graph.microsoft.com/v1.0/devices?`$filter=displayName eq '$ComputerName' and operatingSystem eq 'Windows'&`$select=id,displayName,accountEnabled,registrationDateTime"
                    $graphResult = Invoke-GraphApi -Method GET -Uri $graphUri
                    $devices = $graphResult.value
                    $lastGraphError = $null

                    if ($devices -and $devices.Count -gt 0) {
                        $device = $devices[0]
                        $deviceId = $device.id
                        if ($device.accountEnabled -eq $true) {
                            $currentStatus = 'Enabled'
                        }
                        elseif ($device.accountEnabled -eq $false) {
                            $currentStatus = 'Disabled'
                        }
                        else {
                            $currentStatus = 'Pending'
                        }
                    }
                }
                catch {
                    $lastGraphError = $_.Exception.Message
                }

                if ($currentStatus -ne $lastAnnouncedState -and $currentStatus -ne 'NotFound') {
                    Write-ProgressLine -Clear
                    $stateMessage = switch ($currentStatus) {
                        'Enabled'  { 'Entra status: Device registered and enabled' }
                        'Disabled' { 'Entra status: Device found but disabled' }
                        'Pending'  { 'Entra status: Device registration is pending' }
                        default    { "Entra status: $currentStatus" }
                    }
                    Write-Centered $stateMessage $(if ($currentStatus -eq 'Enabled') { 'Green' } else { 'Yellow' })
                    $lastAnnouncedState = $currentStatus
                }

                if ($currentStatus -eq 'Enabled') {
                    Write-ProgressLine -Clear
                    return [pscustomobject]@{
                        Status         = 'Enabled'
                        DeviceId       = $deviceId
                        ElapsedSeconds = $elapsed
                        LastGraphError = $lastGraphError
                    }
                }
                if ($StopOnFoundNonEnabled -and $currentStatus -in @('Disabled', 'Pending')) {
                    Write-ProgressLine -Clear
                    return [pscustomobject]@{
                        Status         = $currentStatus
                        DeviceId       = $deviceId
                        ElapsedSeconds = $elapsed
                        LastGraphError = $lastGraphError
                    }
                }

                if ($elapsed -ge $currentLimit) {
                    Write-ProgressLine -Clear
                    if ($AllowExtensions) {
                        Write-Host ''
                        $extendPrompt = 'Extend waiting by 5 more minutes? (Y = extend, N = stop waiting) '
                        $extendPad = [Math]::Max(0, [int](($width - $extendPrompt.Length) / 2))
                        Write-Host (' ' * $extendPad + $extendPrompt) -ForegroundColor Yellow -NoNewline
                        if (Read-YesNo) {
                            $currentLimit += 300
                            $limitMinutes = [math]::Floor($currentLimit / 60)
                            Write-Centered "Continuing Entra polling. New total wait: ${limitMinutes} minutes." 'DarkGray'
                            continue
                        }

                        Write-Centered 'Stopped waiting after polling timeout.' 'Yellow'
                        return [pscustomobject]@{
                            Status         = 'TimedOut'
                            DeviceId       = $deviceId
                            ElapsedSeconds = $elapsed
                            LastGraphError = $lastGraphError
                        }
                    }

                    return [pscustomobject]@{
                        Status         = 'TimedOut'
                        DeviceId       = $deviceId
                        ElapsedSeconds = $elapsed
                        LastGraphError = $lastGraphError
                    }
                }

                Start-Sleep -Seconds $PollIntervalSeconds
                $elapsed += $PollIntervalSeconds

                if (($elapsed % $ProgressUpdateSeconds) -eq 0) {
                    $elapsedMins = [math]::Floor($elapsed / 60)
                    $limitMins = [math]::Floor($currentLimit / 60)
                    Write-ProgressLine "$PromptPrefix... (${elapsedMins}m elapsed / ${limitMins}m current limit)" 'DarkGray'
                }
            }
        }

        # Helper: ask how to handle a step failure
        function Confirm-ContinueOnError {
            param(
                [string]$StepLabel, 
                [string]$ErrorDetail,
                [string]$CurrentTask = $taskName,
                [string]$TargetComputer = $ComputerName,
                [int]$ConsoleWidth = $width
            )
            Write-Host ''
            $prompt = 'Retry (R) | Continue (C) | Escape = menu '
            $pad = [Math]::Max(0, [int](($ConsoleWidth - $prompt.Length) / 2))
            Write-Host (' ' * $pad + $prompt) -ForegroundColor Yellow -NoNewline
            $result = Read-StepFailureAction
            switch ($result) {
                'Retry' {
                    Write-AdminTaskLog -Task $CurrentTask -ComputerName $TargetComputer -Target $StepLabel -Result 'Skip' -Detail "User chose retry after: $ErrorDetail"
                }
                'Continue' {
                    Write-AdminTaskLog -Task $CurrentTask -ComputerName $TargetComputer -Target $StepLabel -Result 'Skip' -Detail "User chose continue after: $ErrorDetail"
                }
                'Menu' {
                    Write-AdminTaskLog -Task $CurrentTask -ComputerName $TargetComputer -Target $StepLabel -Result 'FAIL' -Detail "User returned to menu after: $ErrorDetail"
                }
            }
            return $result
        }

        function Resolve-StepFailureAction {
            param(
                [string]$Action,
                [string]$RetryComputer = $ComputerName
            )

            switch ($Action) {
                'Retry' {
                    Set-Variable -Scope 1 -Name 'retryComputerName' -Value $RetryComputer
                    Set-Variable -Scope 1 -Name 'searchAgain' -Value $true
                    return 'Restart'
                }
                'Menu' {
                    return 'Menu'
                }
                default {
                    return 'Continue'
                }
            }
        }

        # Helper: reboot + wait for login
        function Wait-RebootAndLogin {
            param([string]$Reason)
            Write-Host ''
            Write-Centered "Triggering reboot ($Reason)..." 'Yellow'
            $rebootCommand = @'
$guid = [guid]::NewGuid().ToString('N')
$taskName = "FixDedComputer-Reboot-$guid"
$cmdPath = Join-Path $env:windir "Temp\FixDedReboot-$guid.cmd"

$cmdContent = "@echo off`r`nshutdown.exe /r /t 5 /f /c ""Fix Ded Computer""`r`n"
Set-Content -Path $cmdPath -Value $cmdContent -Encoding ASCII -Force

if (-not (Test-Path -LiteralPath $cmdPath)) {
    Write-Output "ERROR:Failed to create reboot command file at $cmdPath"
    exit 31
}

$taskCommand = "cmd.exe /c `"$cmdPath`""

$createOut = & schtasks.exe /Create /TN $taskName /SC ONCE /ST 00:00 /RL HIGHEST /RU SYSTEM /TR $taskCommand /F 2>&1
$createOut | ForEach-Object {
    if ($null -ne $_) { Write-Output ([string]$_) }
}
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }

$runOut = & schtasks.exe /Run /TN $taskName 2>&1
$runOut | ForEach-Object {
    if ($null -ne $_) { Write-Output ([string]$_) }
}
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }

Start-Sleep -Seconds 2
try { schtasks.exe /Delete /TN $taskName /F 2>$null | Out-Null } catch { }

Write-Output "Reboot scheduled task triggered successfully via $cmdPath"
exit 0
'@
            $rebootTrigger = Invoke-SccmRunScriptWithProgress -Command $rebootCommand -Description 'Reboot' -ProgressMessage "Scheduling reboot on $ComputerName..." -TimeoutSeconds 90 -WaitForResult
            if (-not $rebootTrigger.Success) {
                $rebootFailure = Get-SccmFailureDetail -Result $rebootTrigger -DefaultMessage 'Failed to trigger reboot'
                Write-Centered "Reboot trigger failed: $rebootFailure" 'Red'
                Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Reboot' -Result 'FAIL' -Detail "Trigger failed: $rebootFailure"
                return $false
            }

            Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Reboot' -Result 'OK' -Detail "Reboot triggered: $Reason"
            Start-Sleep -Seconds 15

            Write-ProgressLine 'Waiting for PC to go offline...' 'Yellow'

            $offlineTimeout = 300
            $offlineElapsed = 0
            $pcWentOffline = $false
            while ($offlineElapsed -lt $offlineTimeout) {
                if (-not (Test-Connection -ComputerName $ComputerName -Count 1 -Quiet -ErrorAction SilentlyContinue)) {
                    $pcWentOffline = $true
                    break
                }
                Start-Sleep -Seconds 10
                $offlineElapsed += 10
                $remaining = [math]::Max(0, $offlineTimeout - $offlineElapsed)
                Write-ProgressLine "Waiting for PC to go offline... (${remaining}s remaining)" 'DarkGray'
            }

            if (-not $pcWentOffline) {
                Write-ProgressLine -Clear
                Write-Centered 'PC never went offline after reboot trigger.' 'Red'
                Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Reboot' -Result 'FAIL' -Detail 'PC stayed online after reboot trigger'
                return $false
            }

            Write-ProgressLine 'PC went offline. Waiting for it to come back online...' 'Yellow'

            # Poll ping for up to 10 minutes after the machine actually goes offline
            $pingTimeout = 600
            $pingElapsed = 0
            $pcBack = $false
            while ($pingElapsed -lt $pingTimeout) {
                if (Test-Connection -ComputerName $ComputerName -Count 1 -Quiet -ErrorAction SilentlyContinue) {
                    $pcBack = $true
                    break
                }
                Start-Sleep -Seconds 15
                $pingElapsed += 15
                $remaining = [math]::Max(0, $pingTimeout - $pingElapsed)
                $mins = [math]::Floor($remaining / 60)
                $secs = $remaining % 60
                Write-ProgressLine "Still waiting for PC to come back... (${mins}m ${secs}s remaining)" 'DarkGray'
            }

            if (-not $pcBack) {
                Write-ProgressLine -Clear
                Write-Centered 'PC did not come back online within 10 minutes.' 'Red'
                Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Reboot' -Result 'FAIL' -Detail 'Ping timeout after confirmed reboot start'
                return $false
            }

            Write-ProgressLine -Clear
            Write-Centered 'PC is back online! Waiting 90s for services...' 'Green'
            Start-Sleep -Seconds 90

            # Prompt user to log in
            $loginDone = $false
            while (-not $loginDone) {
                Write-Host ''
                $loginPrompt = 'Log in on the PC, then press Y to continue (N = skip) '
                $padLogin = [Math]::Max(0, [int](($width - $loginPrompt.Length) / 2))
                Write-Host (' ' * $padLogin + $loginPrompt) -ForegroundColor Cyan -NoNewline
                $loginAnswer = Read-YesNo
                if (-not $loginAnswer) {
                    Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Login' -Result 'Skip' -Detail 'User skipped login verification'
                    return $true
                }

                # Auto-verify user session
                $sessionResult = Invoke-SccmRunScriptWithProgress -Command 'query user' -Description 'QueryUser' -ProgressMessage 'Checking for active user session...' -TimeoutSeconds 45 -WaitForResult -ClearBefore
                if ($sessionResult.Output -and $sessionResult.Output -match 'Active') {
                    Write-Centered 'User session detected!' 'Green'
                    Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Login' -Result 'OK' -Detail 'User session confirmed'
                    $loginDone = $true
                }
                else {
                    Write-Centered 'No active user session detected yet.' 'Yellow'
                    $retryPrompt = 'Try again? (Y = retry, N = continue without session) '
                    $padRetry = [Math]::Max(0, [int](($width - $retryPrompt.Length) / 2))
                    Write-Host (' ' * $padRetry + $retryPrompt) -ForegroundColor Gray -NoNewline
                    if (-not (Read-YesNo)) {
                        Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Login' -Result 'Skip' -Detail 'User continued without session verification'
                        $loginDone = $true
                    }
                }
            }
            return $true
        }

        if ($retryComputerName) {
            $ComputerName = $retryComputerName
            $retryComputerName = $null
            Write-Centered "Retrying Fix Ded Computer for: $ComputerName" 'DarkGray'
        }
        else {
            Write-Host (' ' * $padInput + $inputPromptText) -ForegroundColor Cyan -NoNewline
            $inputName = Read-LineWithEscape
            if ($null -eq $inputName) { return }
            $inputName = $inputName.Trim()
            if ([string]::IsNullOrWhiteSpace($inputName)) {
                Write-Centered 'Computer name cannot be empty.' 'Yellow'
                Write-AdminTaskLog -Task $taskName -ComputerName 'N/A' -Target 'N/A' -Result 'FAIL' -Detail 'Empty computer name'
                if (Show-SearchAgainPrompt) { $searchAgain = $true } else { return }
                continue
            }
            $ComputerName = ($inputName -split '\.')[0].Trim()
        }

        Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Start' -Result 'OK' -Detail 'Task started'

        # ============================================================
        # STEP RESULTS TRACKER
        # ============================================================
        $stepResults = [ordered]@{}

        # ============================================================
        # STEP 1: AD - Enable Computer
        # ============================================================
        Write-Host ''
        Write-Centered '--- Step 1/11: Enable Computer in AD ---' 'Cyan'

        $adComputer = $null
        try {
            $adParams = @{
                Identity    = $ComputerName
                Server      = $config.Domain
                Properties  = 'Enabled', 'OperatingSystem', 'DistinguishedName'
                ErrorAction = 'Stop'
            }
            if ($credential) { $adParams['Credential'] = $credential }
            $adComputer = Get-ADComputer @adParams

            # Use canonical name from AD
            $ComputerName = $adComputer.Name

            if ($adComputer.Enabled) {
                Show-StepStatus '[Step 1/11]' 'AD: Already enabled' 'Green'
                $stepResults['Step 1'] = 'OK (already enabled)'
            }
            else {
                $enableParams = @{
                    Identity    = $adComputer.DistinguishedName
                    Server      = $config.Domain
                    ErrorAction = 'Stop'
                }
                if ($credential) { $enableParams['Credential'] = $credential }
                Enable-ADAccount @enableParams
                Show-StepStatus '[Step 1/11]' 'AD: Computer account enabled' 'Green'
                $stepResults['Step 1'] = 'OK'
            }
            Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'AD Enable' -Result 'OK' -Detail $stepResults['Step 1']
        }
        catch {
            Show-StepStatus '[Step 1/11]' "AD Enable FAILED: $($_.Exception.Message)" 'Red'
            $stepResults['Step 1'] = 'FAIL'
            Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'AD Enable' -Result 'FAIL' -Detail $_.Exception.Message
            $failureAction = Confirm-ContinueOnError -StepLabel 'Step 1' -ErrorDetail $_.Exception.Message
            $failureResolution = Resolve-StepFailureAction -Action $failureAction
            if ($failureResolution -eq 'Restart') {
                continue
            }
            if ($failureResolution -eq 'Menu') { return }
        }

        # ============================================================
        # STEP 2: AD - Move to target OU
        # ============================================================
        Write-Host ''
        Write-Centered '--- Step 2/11: Move to target OU ---' 'Cyan'

        try {
            if (-not $adComputer) {
                Show-StepStatus '[Step 2/11]' 'Skipped (no AD object)' 'Yellow'
                $stepResults['Step 2'] = 'Skip'
                Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'AD Move' -Result 'Skip' -Detail 'No AD object from Step 1'
            }
            else {
                $currentOU = ($adComputer.DistinguishedName -replace '^CN=[^,]+,', '')
                if ($currentOU -eq $targetOU) {
                    Show-StepStatus '[Step 2/11]' 'AD: Already in correct OU' 'Green'
                    $stepResults['Step 2'] = 'OK (already there)'
                }
                else {
                    Write-Centered "Current OU: $currentOU" 'DarkGray'
                    Write-Centered "Target OU:  $targetOU" 'DarkGray'
                    $moveParams = @{
                        Identity    = $adComputer.DistinguishedName
                        TargetPath  = $targetOU
                        Server      = $config.Domain
                        ErrorAction = 'Stop'
                    }
                    if ($credential) { $moveParams['Credential'] = $credential }
                    Move-ADObject @moveParams
                    Show-StepStatus '[Step 2/11]' 'AD: Moved to target OU' 'Green'
                    $stepResults['Step 2'] = 'OK'
                }
                Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'AD Move' -Result 'OK' -Detail $stepResults['Step 2']
            }
        }
        catch {
            Show-StepStatus '[Step 2/11]' "AD Move FAILED: $($_.Exception.Message)" 'Red'
            $stepResults['Step 2'] = 'FAIL'
            Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'AD Move' -Result 'FAIL' -Detail $_.Exception.Message
            $failureAction = Confirm-ContinueOnError -StepLabel 'Step 2' -ErrorDetail $_.Exception.Message
            $failureResolution = Resolve-StepFailureAction -Action $failureAction
            if ($failureResolution -eq 'Restart') {
                continue
            }
            if ($failureResolution -eq 'Menu') { return }
        }

        # ============================================================
        # SCCM PRE-FLIGHT (after AD steps, before SCCM-dependent steps)
        # Steps 3-11 require SCCM — if this fails, we stop here.
        # ============================================================
        Write-Host ''
        Write-Centered '--- Pre-flight: SCCM Run Script Check ---' 'Cyan'
        Write-Centered 'Testing SCCM Run Script pipeline (hostname)...' 'DarkGray'

        $sccmReady = $false
        while (-not $sccmReady) {
            $preFlightResult = Invoke-SccmRunScriptWithProgress -Command 'hostname' -Description 'PreFlight' -ProgressMessage 'Testing SCCM Run Script pipeline...' -TimeoutSeconds 30 -WaitForResult -ClearBefore
            if ($preFlightResult.Success) {
                Write-Centered "SCCM pipeline OK: $(Format-SccmOutput $preFlightResult.Output)" 'Green'
                Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Pre-flight' -Result 'OK' -Detail "SCCM Run Script OK"
                $sccmReady = $true
            }
            else {
                Write-Centered "SCCM pipeline FAILED: $($preFlightResult.ErrorMessage)" 'Red'
                Write-Centered 'SCCM connectivity is required for Steps 3-11.' 'Red'
                Write-Centered 'Make sure the PC is online and has a healthy SCCM client.' 'Yellow'
                Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Pre-flight' -Result 'FAIL' -Detail $preFlightResult.ErrorMessage
                Write-Host ''
                $retryPrompt = 'Try again? (Y = retry SCCM check, N = back to menu) '
                $retryPad = [Math]::Max(0, [int](($width - $retryPrompt.Length) / 2))
                Write-Host (' ' * $retryPad + $retryPrompt) -ForegroundColor Yellow -NoNewline
                if (Read-YesNo) {
                    Write-Host ''
                    Write-Centered 'Retrying SCCM Run Script check...' 'Cyan'
                }
                else {
                    if (Show-SearchAgainPrompt) { $searchAgain = $true } else { return }
                    break
                }
            }
        }
        if (-not $sccmReady) { continue }

        # ============================================================
        # STEP 3: Check OS Edition (Enterprise)
        # ============================================================
        Write-Host ''
        Write-Centered '--- Step 3/11: Check OS = Enterprise ---' 'Cyan'

        $needsRebootAfterSlmgr = $false
        if ($adComputer -and $adComputer.OperatingSystem -and $adComputer.OperatingSystem -match 'Enterprise') {
            Show-StepStatus '[Step 3/11]' "OS: $($adComputer.OperatingSystem)" 'Green'
            $stepResults['Step 3'] = 'OK'
            Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'OS Check' -Result 'OK' -Detail $adComputer.OperatingSystem
        }
        elseif (-not $adComputer) {
            Show-StepStatus '[Step 3/11]' 'Skipped (no AD object)' 'Yellow'
            $stepResults['Step 3'] = 'Skip'
            Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'OS Check' -Result 'Skip' -Detail 'No AD object'
        }
        else {
            $osName = if ($adComputer.OperatingSystem) { $adComputer.OperatingSystem } else { 'Unknown' }
            Write-Centered "Current OS: $osName - NOT Enterprise" 'Yellow'
            Write-Centered 'Running SLMGR to activate Enterprise edition...' 'Cyan'

            $ipkCommand = @'
$out = cscript.exe //nologo C:\Windows\System32\slmgr.vbs /ipk "NPPR9-FWDCX-D2C8J-H872K-2YT43" 2>&1
$out | ForEach-Object {
    if ($null -ne $_) { Write-Output ([string]$_) }
}
exit 0
'@
            $ipkResult = Invoke-SccmRunScriptWithProgress -Command $ipkCommand -Description 'SLMGR-IPK' -ProgressMessage 'Installing Enterprise product key...' -TimeoutSeconds 180 -WaitForResult -ClearBefore
            if ($ipkResult.Success) {
                Write-Centered 'Product key installed. Running activation...' 'Green'
                $atoCommand = @'
$out = cscript.exe //nologo C:\Windows\System32\slmgr.vbs /ato 2>&1
$out | ForEach-Object {
    if ($null -ne $_) { Write-Output ([string]$_) }
}
exit 0
'@
                $atoResult = Invoke-SccmRunScriptWithProgress -Command $atoCommand -Description 'SLMGR-ATO' -ProgressMessage 'Activating Enterprise license...' -TimeoutSeconds 180 -WaitForResult
                if ($atoResult.Success) {
                    Show-StepStatus '[Step 3/11]' 'OS: Enterprise key installed + activated' 'Green'
                    $stepResults['Step 3'] = 'OK'
                    $needsRebootAfterSlmgr = $true
                }
                else {
                    Show-StepStatus '[Step 3/11]' "SLMGR /ato failed: $(Get-SccmFailureDetail -Result $atoResult -DefaultMessage 'SLMGR /ato failed')" 'Red'
                    $stepResults['Step 3'] = 'FAIL'
                }
            }
            else {
                Show-StepStatus '[Step 3/11]' "SLMGR /ipk failed: $(Get-SccmFailureDetail -Result $ipkResult -DefaultMessage 'SLMGR /ipk failed')" 'Red'
                $stepResults['Step 3'] = 'FAIL'
            }
            $step3Detail = if ($stepResults['Step 3'] -eq 'OK') {
                'SLMGR /ipk + /ato completed via cscript'
            }
            elseif ($ipkResult -and -not $ipkResult.Success) {
                Get-SccmFailureDetail -Result $ipkResult -DefaultMessage 'SLMGR /ipk failed'
            }
            else {
                Get-SccmFailureDetail -Result $atoResult -DefaultMessage 'SLMGR /ato failed'
            }
            Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'OS Check' -Result $(if ($stepResults['Step 3'] -eq 'OK') { 'OK' } else { 'FAIL' }) -Detail $step3Detail

            if ($stepResults['Step 3'] -eq 'FAIL') {
                $failureAction = Confirm-ContinueOnError -StepLabel 'Step 3' -ErrorDetail $step3Detail
                $failureResolution = Resolve-StepFailureAction -Action $failureAction
                if ($failureResolution -eq 'Restart') {
                    continue
                }
                if ($failureResolution -eq 'Menu') { return }
            }

            if ($needsRebootAfterSlmgr) {
                $rebootOk = Wait-RebootAndLogin -Reason 'SLMGR activation'
                if (-not $rebootOk) {
                    $failureAction = Confirm-ContinueOnError -StepLabel 'Step 3 Reboot' -ErrorDetail 'PC did not come back'
                    $failureResolution = Resolve-StepFailureAction -Action $failureAction
                    if ($failureResolution -eq 'Restart') {
                        continue
                    }
                    if ($failureResolution -eq 'Menu') { return }
                }
            }
        }

        # ============================================================
        # STEP 4: IntuneEnrollCleanup
        # ============================================================
        Write-Host ''
        Write-Centered '--- Step 4/11: Intune Enrollment Cleanup ---' 'Cyan'

        $cleanupCmd = @'
$cleanupPath = '\\logserver\log$\clienthealth\IntuneEnrollCleanup\IntuneEnrollCleanup.ps1'
Write-Output 'START:IntuneEnrollCleanup'
if (-not (Test-Path -LiteralPath $cleanupPath)) {
    Write-Output "ERROR:UNC path not found: $cleanupPath"
    exit 21
}
Write-Output 'PATH OK'
try {
    & $cleanupPath *>&1 | ForEach-Object {
        if ($null -ne $_) { Write-Output ([string]$_) }
    }
    $scriptExitCode = if ($null -ne $LASTEXITCODE) { [int]$LASTEXITCODE } else { 0 }
    Write-Output "SCRIPT EXIT CODE:$scriptExitCode"
    if ($scriptExitCode -ne 0) { exit $scriptExitCode }
    Write-Output 'DONE:IntuneEnrollCleanup'
    exit 0
}
catch {
    Write-Output "ERROR:SCRIPT THREW:$($_.Exception.Message)"
    exit 22
}
'@
        $cleanupResult = Invoke-SccmRunScriptWithProgress -Command $cleanupCmd -Description 'IntuneCleanup' -ProgressMessage 'Running Intune enrollment cleanup...' -TimeoutSeconds 600 -WaitForResult -ClearBefore
        if ($cleanupResult.Success) {
            $cleanupOutput = Format-SccmOutput $cleanupResult.Output
            $cleanupMessage = if ($cleanupOutput) { "Intune cleanup completed | $cleanupOutput" } else { 'Intune enrollment cleanup completed' }
            Show-StepStatus '[Step 4/11]' $cleanupMessage 'Green'
            $stepResults['Step 4'] = 'OK'
        }
        else {
            $cleanupFailure = Get-SccmFailureDetail -Result $cleanupResult -DefaultMessage 'Intune cleanup failed'
            Show-StepStatus '[Step 4/11]' "Cleanup failed: $cleanupFailure" 'Red'
            $stepResults['Step 4'] = 'FAIL'
            $failureAction = Confirm-ContinueOnError -StepLabel 'Step 4' -ErrorDetail $cleanupFailure
            $failureResolution = Resolve-StepFailureAction -Action $failureAction
            if ($failureResolution -eq 'Restart') {
                continue
            }
            if ($failureResolution -eq 'Menu') { return }
        }
        Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'IntuneCleanup' -Result $(if ($stepResults['Step 4'] -eq 'OK') { 'OK' } else { 'FAIL' }) -Detail $(if ($stepResults['Step 4'] -eq 'OK') { 'Completed' } else { Get-SccmFailureDetail -Result $cleanupResult -DefaultMessage 'Intune cleanup failed' })

        # ============================================================
        # STEP 5: dsregcmd /leave
        # ============================================================
        Write-Host ''
        Write-Centered '--- Step 5/11: dsregcmd /leave ---' 'Cyan'

        $dsregResult = Invoke-SccmRunScriptWithProgress -Command 'dsregcmd /leave' -Description 'DsregLeave' -ProgressMessage 'Running dsregcmd /leave...' -TimeoutSeconds 45 -WaitForResult -ClearBefore
        if ($dsregResult.Success) {
            Show-StepStatus '[Step 5/11]' 'dsregcmd /leave executed' 'Green'
            $stepResults['Step 5'] = 'OK'
            Write-Centered 'Waiting for device leave to settle before Entra polling...' 'DarkGray'
            $leaveSettled = $false
            $leaveCheckTimeout = 180
            $leaveCheckElapsed = 0
            $dsregStatus = $null
            $entraLeaveStatus = $null
            while ($leaveCheckElapsed -lt $leaveCheckTimeout) {
                $dsregStatus = Get-DsregJoinedState
                if ($dsregStatus.Success -and $dsregStatus.Joined -eq 'No') {
                    $leaveSettled = $true
                    Write-Centered 'dsregcmd status confirms AzureAdJoined = NO' 'Green'
                    break
                }

                if ($Global:CloudMode -ne 'Off') {
                    $entraLeaveStatus = Get-EntraDeviceRegistrationState
                    if ($entraLeaveStatus.Status -eq 'NotFound') {
                        $leaveSettled = $true
                        Write-Centered 'Entra device is already gone. Treating dsregcmd /leave as settled.' 'Green'
                        break
                    }
                }

                $leaveCheckElapsed += 15
                if ($leaveCheckElapsed -lt $leaveCheckTimeout) {
                    $remaining = [math]::Max(0, $leaveCheckTimeout - $leaveCheckElapsed)
                    $localState = if ($dsregStatus) { $dsregStatus.Joined } else { 'Unknown' }
                    $entraState = if ($Global:CloudMode -eq 'Off') { 'CloudOff' } elseif ($entraLeaveStatus) { $entraLeaveStatus.Status } else { 'Unchecked' }
                    Write-ProgressLine "Waiting for dsregcmd /leave to settle... Local=${localState} | Entra=${entraState} | ${remaining}s remaining" 'DarkGray'
                    Start-Sleep -Seconds 15
                }
            }
            Write-ProgressLine -Clear

            if (-not $leaveSettled) {
                $detailParts = @('Leave did not settle before Entra polling')
                if ($dsregStatus -and $dsregStatus.Output) {
                    $detailParts += "Local status: $($dsregStatus.Output)"
                }
                if ($Global:CloudMode -ne 'Off' -and $entraLeaveStatus) {
                    $detailParts += "Entra status: $($entraLeaveStatus.Status)"
                    if ($entraLeaveStatus.ErrorDetail) {
                        $detailParts += "Graph error: $($entraLeaveStatus.ErrorDetail)"
                    }
                }
                $dsregDetail = ($detailParts -join ' | ')
                Show-StepStatus '[Step 5/11]' "Leave verification warning: $dsregDetail" 'Yellow'
                $stepResults['Step 5'] = 'Warning (leave not confirmed)'
                $failureAction = Confirm-ContinueOnError -StepLabel 'Step 5 Verify' -ErrorDetail $dsregDetail
                $failureResolution = Resolve-StepFailureAction -Action $failureAction
                if ($failureResolution -eq 'Restart') {
                    continue
                }
                if ($failureResolution -eq 'Menu') { return }
            }
        }
        else {
            $dsregDetail = Get-SccmFailureDetail -Result $dsregResult -DefaultMessage 'dsregcmd /leave failed'
            Show-StepStatus '[Step 5/11]' "dsregcmd /leave failed: $dsregDetail" 'Red'
            $stepResults['Step 5'] = 'FAIL'
            $failureAction = Confirm-ContinueOnError -StepLabel 'Step 5' -ErrorDetail $dsregDetail
            $failureResolution = Resolve-StepFailureAction -Action $failureAction
            if ($failureResolution -eq 'Restart') {
                continue
            }
            if ($failureResolution -eq 'Menu') { return }
        }
        Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'dsregcmd' -Result $(if ($stepResults['Step 5'] -eq 'OK') { 'OK' } else { 'FAIL' }) -Detail $stepResults['Step 5']

        # ============================================================
        # STEP 6: Poll Entra ID for Re-registration
        # ============================================================
        Write-Host ''
        Write-Centered '--- Step 6/11: Poll Entra ID ---' 'Cyan'

        $entraStatus = 'Unknown'
        $coMgmtState = 'Unknown'
        $coMgmtDetail = ''

        if ($Global:CloudMode -eq 'Off') {
            Show-StepStatus '[Step 6/11]' 'Skipped (Cloud mode Off)' 'Yellow'
            $stepResults['Step 6'] = 'Skip'
            Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Entra Poll' -Result 'Skip' -Detail 'Cloud mode off'
        }
        else {
            Write-Centered 'Polling for Entra device registration (30 min to start)...' 'DarkGray'
            Write-Centered 'Press N to stop waiting, Ctrl+N to abort task.' 'DarkGray'

            $pollResult = Invoke-EntraPoll -InitialTimeoutSeconds 1800 -PollIntervalSeconds 30 -ProgressUpdateSeconds 120 -AllowExtensions -StopOnFoundNonEnabled -PromptPrefix 'Waiting for Entra re-registration'
            $entraStatus = $pollResult.Status

            if ($entraStatus -eq 'Enabled') {
                Show-StepStatus '[Step 6/11]' 'Entra: Device registered and enabled' 'Green'
                $stepResults['Step 6'] = 'OK'
            }
            elseif ($entraStatus -eq 'Pending') {
                Write-Centered 'Entra device is Pending. Running Automatic-Device-Join...' 'Yellow'
                $joinResult = Invoke-SccmRunScriptWithProgress -Command 'schtasks.exe /Run /TN "\Microsoft\Windows\Workplace Join\Automatic-Device-Join"' -Description 'AutoDeviceJoin' -ProgressMessage 'Triggering Automatic-Device-Join...' -TimeoutSeconds 45 -WaitForResult -ClearBefore
                $joinDetail = Get-SccmFailureDetail -Result $joinResult -DefaultMessage 'Automatic-Device-Join failed'
                Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Auto-Device-Join' -Result $(if ($joinResult.Success) { 'OK' } else { 'FAIL' }) -Detail $(if ($joinResult.Success) { 'Triggered scheduled task' } else { $joinDetail })

                if (-not $joinResult.Success) {
                    Show-StepStatus '[Step 6/11]' "Automatic-Device-Join failed: $joinDetail" 'Red'
                    $stepResults['Step 6'] = 'FAIL'
                    Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Entra Poll' -Result 'FAIL' -Detail "Pending -> Auto-Device-Join failed: $joinDetail"
                    $failureAction = Confirm-ContinueOnError -StepLabel 'Step 6' -ErrorDetail $joinDetail
                    $failureResolution = Resolve-StepFailureAction -Action $failureAction
                    if ($failureResolution -eq 'Restart') {
                        continue
                    }
                    if ($failureResolution -eq 'Menu') { return }
                }
                else {
                    Write-Centered 'Automatic-Device-Join triggered. Waiting for Entra to finish registering before reboot...' 'DarkGray'
                    $postJoinPoll = Invoke-EntraPoll -InitialTimeoutSeconds 300 -PollIntervalSeconds 30 -ProgressUpdateSeconds 120 -StopOnFoundNonEnabled -PromptPrefix 'Waiting for Entra registration after Automatic-Device-Join'
                    $entraStatus = $postJoinPoll.Status

                    if ($entraStatus -eq 'Enabled') {
                        Show-StepStatus '[Step 6/11]' 'Entra: Device registered after Automatic-Device-Join' 'Green'
                        $stepResults['Step 6'] = 'OK'
                    }
                    else {
                        $statusLabel = switch ($entraStatus) {
                            'Disabled' { 'disabled' }
                            'Pending'  { 'still pending' }
                            'Stopped'  { 'waiting stopped by user' }
                            'TimedOut' { 'not registered after Automatic-Device-Join wait' }
                            default    { 'not registered' }
                        }
                        Show-StepStatus '[Step 6/11]' "ALERT: Entra registration is $statusLabel after Automatic-Device-Join. Stopping task." 'Red'
                        $stepResults['Step 6'] = 'FAIL'
                        Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Entra Poll' -Result 'FAIL' -Detail "Pending -> Auto-Device-Join but status=$entraStatus"
                        if (Show-SearchAgainPrompt) { $searchAgain = $true } else { return }
                        continue
                    }
                }
            }
            elseif ($entraStatus -eq 'Disabled') {
                Show-StepStatus '[Step 6/11]' 'Entra: Device is Disabled - Step 7 will still run cleanup and co-management check' 'Yellow'
                $stepResults['Step 6'] = 'Warning (Disabled)'
            }
            else {
                Show-StepStatus '[Step 6/11]' 'Entra: Device not found or timed out' 'Yellow'
                $stepResults['Step 6'] = 'Warning (timeout/not found)'
                $step6Detail = if ($entraStatus -eq 'Stopped') { 'Entra wait stopped by user' } elseif ($pollResult.LastGraphError) { "Entra device not found after polling | Last Graph error: $($pollResult.LastGraphError)" } else { 'Entra device not found after polling' }
                $failureAction = Confirm-ContinueOnError -StepLabel 'Step 6' -ErrorDetail $step6Detail
                $failureResolution = Resolve-StepFailureAction -Action $failureAction
                if ($failureResolution -eq 'Restart') {
                    continue
                }
                if ($failureResolution -eq 'Menu') { return }
            }
            Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Entra Poll' -Result $(if ($stepResults['Step 6'] -eq 'OK') { 'OK' } elseif ($stepResults['Step 6'] -like 'Warning*') { 'FAIL' } else { 'FAIL' }) -Detail "Status: $entraStatus"
        }

        # ============================================================
        # STEP 7: Co-management Check / Registry Cleanup
        # ============================================================
        Write-Host ''
        Write-Centered '--- Step 7/11: Co-management Check / Registry Cleanup ---' 'Cyan'

        if ($entraStatus -eq 'Pending') {
            Show-StepStatus '[Step 7/11]' 'Skipped (Entra still pending)' 'Yellow'
            $stepResults['Step 7'] = 'Skip'
            Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Registry' -Result 'Skip' -Detail 'Entra still pending'
        }
        else {
            $registryCleanupSummary = 'Not run'
            $registryCleanupWarning = $null
            $registryCleanupFailed = $false

            $regScript = @'
$p = 'HKLM:\SOFTWARE\Microsoft\Enrollments'
if (-not (Test-Path -LiteralPath $p)) {
    [pscustomobject]@{
        MatchCount   = 0
        DeletedCount = 0
        Alert        = $false
        Keys         = @()
        Message      = 'Deleted 0 enrollment keys'
    } | ConvertTo-Json -Compress -Depth 4
    return
}

$found = New-Object System.Collections.Generic.List[object]
foreach ($k in (Get-ChildItem -LiteralPath $p)) {
    $valueCount = $k.GetValueNames().Count
    if ($valueCount -gt 5) {
        [void]$found.Add([pscustomobject]@{
            Name       = $k.PSChildName
            Path       = $k.PSPath
            ValueCount = $valueCount
        })
    }
}

$count = $found.Count
if ($count -gt 2) {
    [pscustomobject]@{
        MatchCount   = $count
        DeletedCount = 0
        Alert        = $true
        Keys         = @($found)
        Message      = "ALERT:$count enrollment keys found (>5 values each) - review manually"
    } | ConvertTo-Json -Compress -Depth 4
} else {
    foreach ($k in $found) {
        Remove-Item -LiteralPath $k.Path -Recurse -Force
    }
    [pscustomobject]@{
        MatchCount   = $count
        DeletedCount = $count
        Alert        = $false
        Keys         = @($found)
        Message      = "Deleted $count enrollment keys"
    } | ConvertTo-Json -Compress -Depth 4
}
'@
            $regResult = Invoke-SccmRunScriptWithProgress -Command $regScript -Description 'RegistryCleanup' -ProgressMessage 'Cleaning stale enrollment registry keys...' -TimeoutSeconds 60 -WaitForResult -ClearBefore

            if ($regResult.Success -and $regResult.Output) {
                try {
                    $regData = ConvertFrom-SccmJsonOutput -Raw ([string]$regResult.Output)
                }
                catch {
                    $regData = $null
                }

                if ($regData) {
                    $registryCleanupSummary = [string]$regData.Message
                    if ($regData.Alert) {
                        Write-Centered "ALERT: $($regData.MatchCount) matching enrollment keys found." 'Red'
                        Write-Centered 'These are the keys with more than 5 values:' 'Red'
                        foreach ($regKey in @($regData.Keys)) {
                            Write-Centered "$($regKey.Name) ($($regKey.ValueCount) values)" 'DarkGray'
                        }
                        Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Registry' -Result 'FAIL' -Detail $registryCleanupSummary

                        if (Show-YesNoPrompt -PromptText 'Delete matching enrollment keys anyway? (Y/N) ' -Color 'Yellow') {
                            $pathLiterals = @()
                            foreach ($regKey in @($regData.Keys)) {
                                if ($regKey.Path) {
                                    $escapedPath = [string]$regKey.Path
                                    $escapedPath = $escapedPath -replace "'", "''"
                                    $pathLiterals += "'$escapedPath'"
                                }
                            }

                            if ($pathLiterals.Count -eq 0) {
                                $registryCleanupFailed = $true
                                $registryCleanupSummary = 'Override delete requested, but no registry key paths were returned'
                                Show-StepStatus '[Step 7/11]' "Registry cleanup failed: $registryCleanupSummary" 'Red'
                                Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Registry' -Result 'FAIL' -Detail $registryCleanupSummary
                                $failureAction = Confirm-ContinueOnError -StepLabel 'Step 7' -ErrorDetail $registryCleanupSummary
                                $failureResolution = Resolve-StepFailureAction -Action $failureAction
                                if ($failureResolution -eq 'Restart') {
                                    continue
                                }
                                if ($failureResolution -eq 'Menu') { return }
                            }
                            else {
                                $overrideScript = @"
`$paths = @($($pathLiterals -join ', '))
foreach (`$path in `$paths) {
    Remove-Item -LiteralPath `$path -Recurse -Force
}
[pscustomobject]@{
    DeletedCount = `$paths.Count
    Message      = "Deleted `$(`$paths.Count) enrollment keys (override)"
} | ConvertTo-Json -Compress
"@
                                $overrideResult = Invoke-SccmRunScriptWithProgress -Command $overrideScript -Description 'RegistryCleanupOverride' -ProgressMessage 'Deleting matching enrollment registry keys...' -TimeoutSeconds 60 -WaitForResult -ClearBefore
                                if ($overrideResult.Success -and $overrideResult.Output) {
                                    try {
                                        $overrideData = ConvertFrom-SccmJsonOutput -Raw ([string]$overrideResult.Output)
                                        $registryCleanupSummary = [string]$overrideData.Message
                                    }
                                    catch {
                                        $registryCleanupSummary = Format-SccmOutput $overrideResult.Output
                                    }

                                    Show-StepStatus '[Step 7/11]' "Registry: $registryCleanupSummary" 'Green'
                                    Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Registry' -Result 'OK' -Detail $registryCleanupSummary
                                }
                                elseif ($overrideResult.Success) {
                                    $registryCleanupSummary = 'Deleted matching enrollment keys (override, no output)'
                                    Show-StepStatus '[Step 7/11]' "Registry: $registryCleanupSummary" 'Green'
                                    Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Registry' -Result 'OK' -Detail $registryCleanupSummary
                                }
                                else {
                                    $registryCleanupFailed = $true
                                    $registryCleanupSummary = Get-SccmFailureDetail -Result $overrideResult -DefaultMessage 'Override registry cleanup failed'
                                    Show-StepStatus '[Step 7/11]' "Registry cleanup failed: $registryCleanupSummary" 'Red'
                                    Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Registry' -Result 'FAIL' -Detail $registryCleanupSummary
                                    $failureAction = Confirm-ContinueOnError -StepLabel 'Step 7' -ErrorDetail $registryCleanupSummary
                                    $failureResolution = Resolve-StepFailureAction -Action $failureAction
                                    if ($failureResolution -eq 'Restart') {
                                        continue
                                    }
                                    if ($failureResolution -eq 'Menu') { return }
                                }
                            }
                        }
                        else {
                            $registryCleanupWarning = 'More than 2 matching enrollment keys found; operator declined override delete'
                            Show-StepStatus '[Step 7/11]' $registryCleanupWarning 'Yellow'
                            Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Registry' -Result 'Skip' -Detail $registryCleanupWarning
                        }
                    }
                    else {
                        Show-StepStatus '[Step 7/11]' "Registry: $registryCleanupSummary" 'Green'
                        Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Registry' -Result 'OK' -Detail $registryCleanupSummary
                    }
                }
                else {
                    $registryCleanupFailed = $true
                    $registryCleanupSummary = "Unreadable registry cleanup output: $(Format-SccmOutput $regResult.Output)"
                    Show-StepStatus '[Step 7/11]' "Registry cleanup failed: $registryCleanupSummary" 'Red'
                    Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Registry' -Result 'FAIL' -Detail $registryCleanupSummary
                    $failureAction = Confirm-ContinueOnError -StepLabel 'Step 7' -ErrorDetail $registryCleanupSummary
                    $failureResolution = Resolve-StepFailureAction -Action $failureAction
                    if ($failureResolution -eq 'Restart') {
                        continue
                    }
                    if ($failureResolution -eq 'Menu') { return }
                }
            }
            elseif ($regResult.Success) {
                $registryCleanupSummary = 'Registry cleanup executed (no output)'
                Show-StepStatus '[Step 7/11]' "Registry: $registryCleanupSummary" 'Green'
                Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Registry' -Result 'OK' -Detail $registryCleanupSummary
            }
            else {
                $registryCleanupFailed = $true
                $registryCleanupSummary = Get-SccmFailureDetail -Result $regResult -DefaultMessage 'Registry cleanup failed'
                Show-StepStatus '[Step 7/11]' "Registry cleanup failed: $registryCleanupSummary" 'Red'
                Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Registry' -Result 'FAIL' -Detail $registryCleanupSummary
                $failureAction = Confirm-ContinueOnError -StepLabel 'Step 7' -ErrorDetail $registryCleanupSummary
                $failureResolution = Resolve-StepFailureAction -Action $failureAction
                if ($failureResolution -eq 'Restart') {
                    continue
                }
                if ($failureResolution -eq 'Menu') { return }
            }

            Write-Centered 'Waiting 10s before checking co-management state...' 'DarkGray'
            Start-Sleep -Seconds 10

            $coMgmtCheck = Get-CoManagementClientState
            $coMgmtState = $coMgmtCheck.State
            $coMgmtDetail = $coMgmtCheck.Detail

            if (-not $coMgmtCheck.Success) {
                Show-StepStatus '[Step 7/11]' "Co-management check failed: $coMgmtDetail" 'Yellow'
                $stepResults['Step 7'] = if ($registryCleanupFailed) { 'FAIL' } else { 'Warning (co-management unknown)' }
                Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'CoMgmt Check' -Result 'FAIL' -Detail "Registry=$registryCleanupSummary | $coMgmtDetail"
            }
            elseif ($coMgmtState -eq 'Enabled') {
                Show-StepStatus '[Step 7/11]' "Co-management state: $coMgmtState" 'Green'
                if ($coMgmtDetail) { Write-Centered $coMgmtDetail 'DarkGray' }
                if ($registryCleanupFailed) {
                    $stepResults['Step 7'] = 'FAIL'
                }
                elseif ($registryCleanupWarning) {
                    $stepResults['Step 7'] = 'Warning (registry skipped)'
                }
                else {
                    $stepResults['Step 7'] = 'OK'
                }
                Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'CoMgmt Check' -Result 'OK' -Detail "Registry=$registryCleanupSummary | State=$coMgmtState | $coMgmtDetail"
            }
            else {
                Show-StepStatus '[Step 7/11]' "Co-management state after cleanup: $coMgmtState" 'Yellow'
                if ($coMgmtDetail) { Write-Centered $coMgmtDetail 'DarkGray' }
                $stepResults['Step 7'] = if ($registryCleanupFailed) { 'FAIL' } else { 'Warning (co-management still not enabled)' }
                Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'CoMgmt Check' -Result 'FAIL' -Detail "Registry=$registryCleanupSummary | State=$coMgmtState | $coMgmtDetail"
            }
        }

        # ============================================================
        # STEP 8: Reboot + Wait for Login
        # ============================================================
        Write-Host ''
        Write-Centered '--- Step 8/11: Reboot + Wait for Login ---' 'Cyan'

        $rebootOk = Wait-RebootAndLogin -Reason 'Re-registration'
        if ($rebootOk) {
            Show-StepStatus '[Step 8/11]' 'Reboot: PC back online, user logged in' 'Green'
            $stepResults['Step 8'] = 'OK'
        }
        else {
            Show-StepStatus '[Step 8/11]' 'Reboot: PC did not come back' 'Red'
            $stepResults['Step 8'] = 'FAIL'
            $failureAction = Confirm-ContinueOnError -StepLabel 'Step 8' -ErrorDetail 'Reboot failed'
            $failureResolution = Resolve-StepFailureAction -Action $failureAction
            if ($failureResolution -eq 'Restart') {
                continue
            }
            if ($failureResolution -eq 'Menu') { return }
        }
        Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Reboot' -Result $(if ($rebootOk) { 'OK' } else { 'FAIL' }) -Detail $stepResults['Step 8']

        # ============================================================
        # STEP 9: Verify Entra Registration
        # ============================================================
        Write-Host ''
        Write-Centered '--- Step 9/11: Verify Entra Registration ---' 'Cyan'

        if ($Global:CloudMode -eq 'Off') {
            Show-StepStatus '[Step 9/11]' 'Skipped (Cloud mode Off)' 'Yellow'
            $stepResults['Step 9'] = 'Skip'
            Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Entra Verify' -Result 'Skip' -Detail 'Cloud mode off'
        }
        else {
            try {
                $graphUri = "https://graph.microsoft.com/v1.0/devices?`$filter=displayName eq '$ComputerName' and operatingSystem eq 'Windows'&`$select=id,displayName,accountEnabled"
                $graphResult = Invoke-GraphApi -Method GET -Uri $graphUri
                $devices = $graphResult.value
                if ($devices -and $devices.Count -gt 0 -and $devices[0].accountEnabled -eq $true) {
                    Show-StepStatus '[Step 9/11]' 'Entra: Device registered and enabled' 'Green'
                    $stepResults['Step 9'] = 'OK'
                }
                else {
                    $status = if ($devices -and $devices.Count -gt 0) { "accountEnabled=$($devices[0].accountEnabled)" } else { 'not found' }
                    Show-StepStatus '[Step 9/11]' "Entra: $status - check SCCM client on station" 'Yellow'
                    $stepResults['Step 9'] = 'Warning'
                }
                Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Entra Verify' -Result $(if ($stepResults['Step 9'] -eq 'OK') { 'OK' } else { 'FAIL' }) -Detail $stepResults['Step 9']
            }
            catch {
                Show-StepStatus '[Step 9/11]' "Graph API failed: $($_.Exception.Message)" 'Red'
                $stepResults['Step 9'] = 'FAIL'
                Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Entra Verify' -Result 'FAIL' -Detail $_.Exception.Message
            }
        }

        # ============================================================
        # STEP 10: Sync Everything
        # ============================================================
        Write-Host ''
        Write-Centered '--- Step 10/11: Sync All Systems ---' 'Cyan'

        # 10a: Intune syncDevice
        if ($Global:CloudMode -ne 'Off') {
            Write-Centered '10a: Triggering Intune sync...' 'DarkGray'
            try {
                $intuneUri = "https://graph.microsoft.com/v1.0/deviceManagement/managedDevices?`$filter=deviceName eq '$ComputerName'&`$select=id"
                $intuneResult = Invoke-GraphApi -Method GET -Uri $intuneUri
                if ($intuneResult.value -and $intuneResult.value.Count -gt 0) {
                    $managedId = $intuneResult.value[0].id
                    Invoke-GraphApi -Method POST -Uri "https://graph.microsoft.com/v1.0/deviceManagement/managedDevices/$managedId/syncDevice"
                    Write-Centered '10a: Intune syncDevice triggered' 'Green'
                }
                else {
                    Write-Centered '10a: Device not found in Intune' 'Yellow'
                }
            }
            catch {
                Write-Centered "10a: Intune sync failed: $($_.Exception.Message)" 'Yellow'
            }
        }
        else {
            Write-Centered '10a: Skipped (Cloud mode Off)' 'Yellow'
        }

        # 10b: Manual Work or School sync reminder
        Write-Centered '10b: Skipping remote Work or School sync.' 'Yellow'
        Write-Centered 'If the account still has no Info / Sync button, or Windows asks for auth, sync it manually on the station after login.' 'DarkGray'

        # 10c + 10d + gpupdate
        Write-Centered '10c/10d: Triggering CM Actions and CoMgmt baselines, then gpupdate...' 'DarkGray'
        $dedSyncScript = @'
$result = [ordered]@{
    CMActions = @()
    CoMgmtBaselines = @()
    Summary = [ordered]@{
        CMActionsTriggered = 0
        CMActionsFailed = 0
        BaselinesTriggered = 0
        BaselinesSkipped = 0
        BaselinesFailed = 0
    }
}

$cmActions = @(
    @{ Name = 'Machine Policy Retrieval'; Id = '{00000000-0000-0000-0000-000000000021}' }
    @{ Name = 'Machine Policy Evaluation'; Id = '{00000000-0000-0000-0000-000000000022}' }
    @{ Name = 'Hardware Inventory'; Id = '{00000000-0000-0000-0000-000000000001}' }
    @{ Name = 'Software Inventory'; Id = '{00000000-0000-0000-0000-000000000002}' }
    @{ Name = 'Discovery Data Collection'; Id = '{00000000-0000-0000-0000-000000000003}' }
    @{ Name = 'File Collection'; Id = '{00000000-0000-0000-0000-000000000010}' }
    @{ Name = 'Application Deployment Evaluation'; Id = '{00000000-0000-0000-0000-000000000121}' }
    @{ Name = 'Software Updates Scan'; Id = '{00000000-0000-0000-0000-000000000113}' }
    @{ Name = 'Software Updates Deployment Evaluation'; Id = '{00000000-0000-0000-0000-000000000114}' }
    @{ Name = 'Endpoint Protection Evaluation'; Id = '{00000000-0000-0000-0000-000000000032}' }
)

foreach ($action in $cmActions) {
    $entry = [ordered]@{
        Name = $action.Name
        Id = $action.Id
        Status = 'FAIL'
        Detail = ''
    }
    try {
        Invoke-WmiMethod -Namespace 'root\ccm' -Class 'SMS_Client' -Name 'TriggerSchedule' -ArgumentList $action.Id -ErrorAction Stop | Out-Null
        $entry.Status = 'OK'
        $entry.Detail = 'TriggerSchedule invoked'
        $result.Summary.CMActionsTriggered++
    }
    catch {
        $entry.Detail = $_.Exception.Message
        $result.Summary.CMActionsFailed++
    }
    $result.CMActions += [pscustomobject]$entry
}

$baselineNames = @('CoMgmtSettingsProd', 'CoMgmtSettingsPilotAutoEnroll')
foreach ($baselineName in $baselineNames) {
    $entry = [ordered]@{
        Name = $baselineName
        Status = 'SKIP'
        Detail = ''
    }
    try {
        $configs = @(Get-WmiObject -Namespace 'root\ccm\dcm' -Class 'SMS_DesiredConfiguration' -Filter ("DisplayName='{0}'" -f $baselineName) -ErrorAction SilentlyContinue)
        if (-not $configs -or $configs.Count -eq 0) {
            $entry.Detail = 'Baseline not found on client'
            $result.Summary.BaselinesSkipped++
        }
        else {
            foreach ($config in $configs) {
                ([wmiclass]'root\ccm\dcm:SMS_DesiredConfiguration').TriggerEvaluation($config.Name, $config.Version) | Out-Null
            }
            $entry.Status = 'OK'
            $entry.Detail = ("TriggerEvaluation invoked for {0} instance(s)" -f $configs.Count)
            $result.Summary.BaselinesTriggered++
        }
    }
    catch {
        $entry.Status = 'FAIL'
        $entry.Detail = $_.Exception.Message
        $result.Summary.BaselinesFailed++
    }
    $result.CoMgmtBaselines += [pscustomobject]$entry
}

$result | ConvertTo-Json -Compress -Depth 6
'@
        $gpupdateScript = @'
$raw = (cmd.exe /c "echo N| gpupdate /force" 2>&1 | Out-String).Trim()
if ([string]::IsNullOrWhiteSpace($raw)) { $raw = 'gpupdate /force completed with no output' }
[pscustomobject]@{
    Status = if ($LASTEXITCODE -eq 0) { 'OK' } else { 'FAIL' }
    RestartRequired = [bool]($raw -match '(?i)restart' -or $raw -match '(?i)logoff')
    Detail = $raw
} | ConvertTo-Json -Compress
'@
        $dedSyncResult = Invoke-SccmRunScriptWithProgress -Command $dedSyncScript -Description 'FixDedSync' -ProgressMessage 'Triggering CM actions and co-management baselines...' -TimeoutSeconds 180 -WaitForResult -ClearBefore
        $gpupdateResult = $null
        $step10Data = $null
        if ($dedSyncResult.Success -and $dedSyncResult.Output) {
            try {
                $step10Data = ConvertFrom-SccmJsonOutput -Raw ([string]$dedSyncResult.Output)
            }
            catch {
                Write-Centered '10c/10d: Received unreadable sync output' 'Yellow'
                Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Sync All Parse' -Result 'FAIL' -Detail ([string]$dedSyncResult.Output)
            }
        }
        else {
            Write-Centered "10c/10d failed: $(Get-SccmFailureDetail -Result $dedSyncResult -DefaultMessage 'Sync actions failed')" 'Yellow'
        }

        $gpupdateData = $null
        $runStep10GpUpdate = $dedSyncResult.Success
        if ($runStep10GpUpdate) {
            $gpupdateResult = Invoke-SccmRunScriptWithProgress -Command $gpupdateScript -Description 'FixDedGPUpdate' -ProgressMessage 'Running gpupdate /force...' -TimeoutSeconds 900 -WaitForResult -ClearBefore
            if ($gpupdateResult.Success -and $gpupdateResult.Output) {
                try {
                    $gpupdateData = ConvertFrom-SccmJsonOutput -Raw ([string]$gpupdateResult.Output)
                }
                catch {
                    $gpupdateData = [pscustomobject]@{
                        Status = 'OK'
                        RestartRequired = $false
                        Detail = 'gpupdate /force completed, but restart-prompt status could not be parsed'
                    }
                }
            }
            else {
                $gpupdateData = [pscustomobject]@{
                    Status = 'FAIL'
                    RestartRequired = $false
                    Detail = Get-SccmFailureDetail -Result $gpupdateResult -DefaultMessage 'gpupdate /force failed'
                }
            }
        }
        if ($step10Data) {

            Write-Centered ("10c: CM actions triggered: {0}" -f [int]$step10Data.Summary.CMActionsTriggered) $(if ([int]$step10Data.Summary.CMActionsTriggered -gt 0) { 'Green' } else { 'Yellow' })
            Write-Centered ("10d: CoMgmt baselines triggered: {0}" -f [int]$step10Data.Summary.BaselinesTriggered) $(if ([int]$step10Data.Summary.BaselinesTriggered -gt 0) { 'Green' } else { 'Yellow' })
            Write-Centered ("gpupdate: {0}" -f [string]$gpupdateData.Status) $(if ([string]$gpupdateData.Status -eq 'OK') { 'Green' } else { 'Yellow' })
            if ($gpupdateData.RestartRequired) {
                Write-Centered 'gpupdate reported that restart/logoff is needed. The task declined it and did not reboot automatically.' 'Yellow'
            }
        }
        elseif ($gpupdateData) {
            Write-Centered ("gpupdate: {0}" -f [string]$gpupdateData.Status) $(if ([string]$gpupdateData.Status -eq 'OK') { 'Green' } else { 'Yellow' })
        }

        # Overall step 10 result
        $step10Ok = $false
        if ($step10Data) {
            $step10Ok = (([int]$step10Data.Summary.CMActionsTriggered -gt 0) -or ([int]$step10Data.Summary.BaselinesTriggered -gt 0))
        }
        if ($step10Ok) {
            Show-StepStatus '[Step 10/11]' 'Sync: All systems synced' 'Green'
            $stepResults['Step 10'] = 'OK'
        }
        else {
            Show-StepStatus '[Step 10/11]' 'Sync: Some syncs failed (see above)' 'Yellow'
            $stepResults['Step 10'] = 'Warning'
        }
        $step10Detail = if ($step10Data) {
            "MDM=Manual CMTriggered=$($step10Data.Summary.CMActionsTriggered) CMFailed=$($step10Data.Summary.CMActionsFailed) CoMgmtTriggered=$($step10Data.Summary.BaselinesTriggered) CoMgmtSkipped=$($step10Data.Summary.BaselinesSkipped) CoMgmtFailed=$($step10Data.Summary.BaselinesFailed) GpUpdate=$($gpupdateData.Status) RestartRequired=$($gpupdateData.RestartRequired)"
        }
        else {
            Get-SccmFailureDetail -Result $dedSyncResult -DefaultMessage 'Sync actions failed'
        }
        Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Sync All' -Result $(if ($step10Ok) { 'OK' } else { 'FAIL' }) -Detail $step10Detail

        # ============================================================
        # STEP 11: Verify Co-management Sync
        # ============================================================
        Write-Host ''
        Write-Centered '--- Step 11/11: Verify Co-management ---' 'Cyan'

        # Give it a moment for sync to propagate
        Write-Centered 'Waiting 30s for sync to propagate...' 'DarkGray'
        Start-Sleep -Seconds 30

        $coMgmtCheckAfter = Get-CoManagementClientState
        if ($coMgmtCheckAfter.Success -and $coMgmtCheckAfter.State -eq 'Disabled') {
            Show-StepStatus '[Step 11/11]' 'Co-management still shows Disabled' 'Yellow'
            if ($coMgmtCheckAfter.Detail) { Write-Centered $coMgmtCheckAfter.Detail 'DarkGray' }
            Write-Centered 'Check: C:\Windows\CCM\Logs\CoManagementHandler.log' 'DarkGray'
            $stepResults['Step 11'] = 'Warning'
        }
        elseif ($coMgmtCheckAfter.Success -and $coMgmtCheckAfter.State -eq 'Enabled') {
            Show-StepStatus '[Step 11/11]' 'Co-management state no longer shows Disabled' 'Green'
            if ($coMgmtCheckAfter.Detail) { Write-Centered $coMgmtCheckAfter.Detail 'DarkGray' }
            $stepResults['Step 11'] = 'OK'
        }
        else {
            Show-StepStatus '[Step 11/11]' 'Could not explicitly verify co-management state' 'Yellow'
            if ($coMgmtCheckAfter.Detail) { Write-Centered $coMgmtCheckAfter.Detail 'DarkGray' }
            Write-Centered 'Check: C:\Windows\CCM\Logs\CoManagementHandler.log' 'DarkGray'
            $stepResults['Step 11'] = 'Warning'
        }
        Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'CoMgmt Verify' -Result $(if ($stepResults['Step 11'] -eq 'OK') { 'OK' } else { 'FAIL' }) -Detail $stepResults['Step 11']

        # ============================================================
        # SUMMARY
        # ============================================================
        Write-Host ''
        Write-Host ''
        $summaryBorder = '=' * 50
        Write-Centered $summaryBorder 'DarkGray'
        Write-Centered "Fix Ded Computer - Summary: $ComputerName" 'White'
        Write-Centered $summaryBorder 'DarkGray'

        foreach ($entry in $stepResults.GetEnumerator()) {
            $icon = switch -Wildcard ($entry.Value) {
                'OK*'      { '[OK]' }
                'Skip*'    { '[--]' }
                'Warning*' { '[!!]' }
                'ALERT*'   { '[!!]' }
                'FAIL*'    { '[XX]' }
                default    { '[??]' }
            }
            $color = switch -Wildcard ($entry.Value) {
                'OK*'      { 'Green' }
                'Skip*'    { 'DarkGray' }
                'Warning*' { 'Yellow' }
                'ALERT*'   { 'Red' }
                'FAIL*'    { 'Red' }
                default    { 'Gray' }
            }
            $line = "$icon  $($entry.Key): $($entry.Value)"
            Write-Centered $line $color
        }

        Write-Centered $summaryBorder 'DarkGray'
        Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Summary' -Result 'OK' -Detail 'Task completed'

        Write-Host ''
        if (Show-SearchAgainPrompt) { $searchAgain = $true } else { return }

        } # end try
        catch {
            $errMsg = $_.Exception.Message

            # Handle Ctrl+N abort
            if ($errMsg -eq $abortSignal) {
                Write-Host ''
                Write-Centered '--- TASK ABORTED (Ctrl+N) ---' 'Red'
                Write-AdminTaskLog -Task $taskName -ComputerName $(if ($ComputerName) { $ComputerName } else { 'N/A' }) -Target 'Abort' -Result 'FAIL' -Detail 'User aborted with Ctrl+N'

                if ($stepResults -and $stepResults.Count -gt 0) {
                    Write-Host ''
                    $summaryBorder = '=' * 50
                    Write-Centered $summaryBorder 'DarkGray'
                    Write-Centered "Aborted - Steps completed: $ComputerName" 'Yellow'
                    Write-Centered $summaryBorder 'DarkGray'
                    foreach ($entry in $stepResults.GetEnumerator()) {
                        $icon = switch -Wildcard ($entry.Value) {
                            'OK*'      { '[OK]' }
                            'Skip*'    { '[--]' }
                            'Warning*' { '[!!]' }
                            'ALERT*'   { '[!!]' }
                            'FAIL*'    { '[XX]' }
                            default    { '[??]' }
                        }
                        $color = switch -Wildcard ($entry.Value) {
                            'OK*'      { 'Green' }
                            'Skip*'    { 'DarkGray' }
                            'Warning*' { 'Yellow' }
                            'ALERT*'   { 'Red' }
                            'FAIL*'    { 'Red' }
                            default    { 'Gray' }
                        }
                        Write-Centered "$icon  $($entry.Key): $($entry.Value)" $color
                    }
                    Write-Centered $summaryBorder 'DarkGray'
                }

                Write-Host ''
                Wait-KeyEnter
                return
            }

            # Normal error handler
            Write-AdminTaskLog -Task $taskName -ComputerName $(if ($ComputerName) { $ComputerName } else { 'N/A' }) -Target 'Task' -Result 'FAIL' -Detail $errMsg
            Write-Host ''
            $shortErr = if ($errMsg.Length -gt 120) { $errMsg.Substring(0, 120) + '...' } else { $errMsg }
            Write-Centered 'An error occurred. Details have been logged.' 'Red'
            Write-Centered $shortErr 'DarkRed'
            Write-Host ''
            $retryPrompt = 'Retry this task? (R = retry, Escape = menu) '
            $padRetry = [Math]::Max(0, [int](($width - $retryPrompt.Length) / 2))
            Write-Host (' ' * $padRetry + $retryPrompt) -ForegroundColor Cyan -NoNewline
            $retryDone = $false
            while (-not $retryDone) {
                $k = Read-KeyIncludeKeyDown; Write-Host ''
                if ($k.Key -eq 'Escape') { $retryDone = $true; break }
                $ch = Get-KeySelectionChar -KeyInfo $k
                if ($ch -eq 'R') {
                    if ($ComputerName) { $retryComputerName = $ComputerName }
                    $searchAgain = $true
                    $retryDone = $true
                }
            }
        }

    } # end while searchAgain
    } # end try
    finally {
        Restore-QuickEdit
    }
}
