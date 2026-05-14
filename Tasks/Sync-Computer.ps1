<#
    Sync Computer
    Triggers an Intune managedDevice sync and a device-side Work or School sync
    via SCCM Run Script by starting EnterpriseMgmt scheduled tasks on the target.
#>

function Invoke-SyncComputerRemoteStep {
    param(
        [Parameter(Mandatory)]
        [string]$ComputerName,
        [Parameter(Mandatory)]
        [string]$Command,
        [Parameter(Mandatory)]
        [string]$Description,
        [Parameter(Mandatory)]
        [string]$ProgressLabel,
        [int]$TimeoutSeconds = 120,
        [int]$InitialWaitSeconds = 90
    )

    $launch = Invoke-SccmRunScript -Command $Command -ComputerName $ComputerName -Description $Description -ReturnPaths -TimeoutSeconds $TimeoutSeconds
    if (-not $launch.Success) {
        return [pscustomobject]@{
            Success      = $false
            Output       = $null
            ErrorMessage = $launch.ErrorMessage
        }
    }

    $resultPath = $launch.ResultPath
    $runnerPath = $launch.RunnerPath
    $debugPath  = $launch.DebugPath
    $totalElapsed = 0
    $chunkWait = 60
    $keepWaiting = $true

    while ($keepWaiting -and -not (Test-Path $resultPath)) {
        $currentTarget = if ($totalElapsed -lt $InitialWaitSeconds) { $InitialWaitSeconds } else { $totalElapsed + $chunkWait }
        $chunkElapsed = 0
        while ($chunkElapsed -lt 60 -and -not (Test-Path $resultPath)) {
            $remaining = [Math]::Max(0, $currentTarget - $totalElapsed)
            $mins = [Math]::Floor($totalElapsed / 60)
            $secs = $totalElapsed % 60
            Write-ProgressLine ("{0}... {1}m {2}s elapsed | {3}s to next prompt" -f $ProgressLabel, $mins, $secs, $remaining) 'DarkGray'
            Start-Sleep -Seconds 5
            $chunkElapsed += 5
            $totalElapsed += 5
            if ($totalElapsed -ge $currentTarget) { break }
        }

        if (Test-Path $resultPath) { break }
        if ($totalElapsed -lt $InitialWaitSeconds) { continue }

        Write-ProgressLine -Clear
        Write-Host ''
        Write-Centered ("No result yet ({0}m {1}s elapsed)." -f ([Math]::Floor($totalElapsed / 60)), ($totalElapsed % 60)) 'Yellow'
        $waitPrompt = 'Keep waiting? (Y / Enter = wait 1 more minute, N / Escape = stop) '
        $width = Get-ConsoleWidth
        $padWait = [Math]::Max(0, [int](($width - $waitPrompt.Length) / 2))
        Write-Host (' ' * $padWait + $waitPrompt) -ForegroundColor Cyan -NoNewline
        $keepWaiting = $false
        do {
            $waitKey = Read-KeyIncludeKeyDown
            $waitChar = Get-KeySelectionChar -KeyInfo $waitKey
            if ($waitKey.Key -eq 'Escape' -or $waitChar -eq 'N') { Write-Host 'N'; break }
            if (Test-KeyIsAffirmativeOrEnter -KeyInfo $waitKey) { Write-Host 'Y'; $keepWaiting = $true; break }
        } while ($true)
    }

    Write-ProgressLine -Clear

    if (-not (Test-Path $resultPath)) {
        Remove-Item $runnerPath -Force -ErrorAction SilentlyContinue
        Remove-Item $debugPath -Force -ErrorAction SilentlyContinue
        return [pscustomobject]@{
            Success      = $false
            Output       = $null
            ErrorMessage = "No result after ${totalElapsed}s"
        }
    }

    $output = $null
    $exitCode = -1
    $errorMsg = $null
    $timedOutFlag = $false
    $lines = Get-Content $resultPath
    foreach ($line in $lines) {
        if ($line -match '^Output:(.*)') { $output = $Matches[1] }
        elseif ($line -match '^ExitCode:(.*)') { $exitCode = [int]$Matches[1] }
        elseif ($line -match '^TimedOut:(.*)') { $timedOutFlag = $Matches[1] -eq 'true' }
        elseif ($line -match '^ERROR:(.*)') { $errorMsg = $Matches[1] }
    }

    Remove-Item $resultPath -Force -ErrorAction SilentlyContinue
    Remove-Item $runnerPath -Force -ErrorAction SilentlyContinue
    Remove-Item $debugPath -Force -ErrorAction SilentlyContinue

    return [pscustomobject]@{
        Success      = (-not $errorMsg) -and (-not $timedOutFlag) -and ($exitCode -eq 0)
        Output       = $output
        ErrorMessage = if ($errorMsg) { $errorMsg } elseif ($timedOutFlag) { "SCCM script status timed out after ${TimeoutSeconds}s" } elseif ($exitCode -ne 0) { "Remote script returned exit code $exitCode" } else { $null }
    }
}

function Invoke-SyncComputer {
    $taskName = 'Sync Computer'
    $config = Get-AdminConfig
    if (-not $config) {
        Write-Host 'Config not found. Run first-time setup from the main menu.' -ForegroundColor Red
        Write-AdminTaskLog -Task $taskName -ComputerName 'N/A' -Target 'N/A' -Result 'FAIL' -Detail 'Config missing'
        Wait-KeyEnter
        return
    }

    if ($Global:CloudMode -eq 'Off') {
        Write-Centered 'Cloud mode is Off. Reconnect with cloud enabled first.' 'Red'
        Write-AdminTaskLog -Task $taskName -ComputerName 'N/A' -Target 'Cloud' -Result 'FAIL' -Detail 'CloudMode=Off'
        Wait-KeyEnter
        return
    }

    $credential = if (-not $script:RunningAsConfigAdmin) { Get-AdminCredential } else { $null }
    $searchAgain = $true

    while ($searchAgain) {
        $searchAgain = $false
        $width = Get-ConsoleWidth
        $searchAgainPrompt = 'Search again? (Y / Enter) || Escape = menu '

        Show-TaskScreen -Title 'Sync Computer' -Description 'Trigger Intune sync and Work or School sync on a remote PC.'
        Write-Host ''

        $computerPrompt = 'Computer Name: '
        $padComputer = [Math]::Max(0, [int](($width - $computerPrompt.Length - 10) / 2))
        Write-Host (' ' * $padComputer + $computerPrompt) -ForegroundColor Cyan -NoNewline
        $inputName = Read-LineWithEscape
        if ($null -eq $inputName) { return }

        $ComputerName = ($inputName -split '\.')[0].Trim()
        if ([string]::IsNullOrWhiteSpace($ComputerName)) {
            Write-Centered 'Computer name cannot be empty.' 'Yellow'
            Write-Host ''
            $padPrompt = [Math]::Max(0, [int](($width - $searchAgainPrompt.Length) / 2))
            Write-Host (' ' * $padPrompt + $searchAgainPrompt) -ForegroundColor Gray -NoNewline
            $key = Read-KeyIncludeKeyDown
            Write-Host ''
            if ($key.Key -eq 'Escape') { return }
            if (Test-KeyIsAffirmativeOrEnter -KeyInfo $key) { $searchAgain = $true }
            continue
        }

        Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Start' -Result 'OK' -Detail 'Sync request started'

        $adParams = @{
            Identity    = $ComputerName
            Server      = $config.Domain
            ErrorAction = 'Stop'
        }
        if ($credential) { $adParams['Credential'] = $credential }

        try {
            $adComputer = Get-ADComputer @adParams
            if ($adComputer -and $adComputer.Name) {
                $ComputerName = $adComputer.Name
                Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'AD' -Result 'OK' -Detail 'Canonical computer name resolved'
            }
        }
        catch {
            Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'AD' -Result 'Skip' -Detail 'Computer not resolved in AD; continuing with entered name'
        }

        Write-Centered ("---  Sync Computer: {0}  ---" -f $ComputerName) 'Cyan'
        Write-Centered ('=' * 54) 'DarkGray'
        Write-Host ''

        $safeComputerName = $ComputerName -replace "'", "''"
        $intuneOk = $false
        $workSchoolOk = $false
        $gpUpdateOk = $false

        Write-Centered '--- Intune Sync ---' 'Cyan'
        Write-Centered 'Sending Intune syncDevice request...' 'DarkGray'
        try {
            $intuneUri = "https://graph.microsoft.com/v1.0/deviceManagement/managedDevices?`$filter=deviceName eq '$safeComputerName'&`$select=id,deviceName,lastSyncDateTime"
            $intuneResult = Invoke-GraphApi -Method GET -Uri $intuneUri -ErrorAction Stop
            $managedDevices = if ($intuneResult.value) { @($intuneResult.value) } else { @() }

            if ($managedDevices.Count -gt 0) {
                foreach ($managedDevice in $managedDevices) {
                    Invoke-GraphApi -Method POST -Uri ("https://graph.microsoft.com/v1.0/deviceManagement/managedDevices/{0}/syncDevice" -f $managedDevice.id) -ErrorAction Stop
                }

                $intuneOk = $true
                Write-Centered ("Intune sync triggered for {0} managed device record(s)." -f $managedDevices.Count) 'Green'
                Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Intune' -Result 'OK' -Detail ("syncDevice triggered for {0} managed device(s)" -f $managedDevices.Count)
            }
            else {
                Write-Centered 'Device not found in Intune managed devices.' 'Yellow'
                Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Intune' -Result 'Skip' -Detail 'Managed device not found'
            }
        }
        catch {
            Write-Centered ("Intune sync failed: {0}" -f $_.Exception.Message) 'Yellow'
            Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Intune' -Result 'FAIL' -Detail $_.Exception.Message
        }

        Write-Host ''
        Write-Centered '--- Work or School Sync ---' 'Cyan'
        Write-Centered 'Starting EnterpriseMgmt sync task(s) through SCCM...' 'DarkGray'

        $quickEditWasEnabled = $false
        try {
            $quickEditWasEnabled = [CloudAutomation.ConsoleQuickEdit]::IsEnabled()
            if ($quickEditWasEnabled) { [CloudAutomation.ConsoleQuickEdit]::Disable() | Out-Null }
        }
        catch { }

        $remoteSyncScript = @'
$result = [ordered]@{
    Found      = 0
    Candidates = 0
    Started    = 0
    Verified   = 0
    Detail     = ''
    Tasks      = @()
}

try {
    $allTasks = @(Get-ScheduledTask -TaskPath '\Microsoft\Windows\EnterpriseMgmt\*' -ErrorAction SilentlyContinue)
    $result.Found = $allTasks.Count

    if (-not $allTasks -or $allTasks.Count -eq 0) {
        $result.Detail = 'No EnterpriseMgmt scheduled tasks found'
        $result | ConvertTo-Json -Compress -Depth 4
        return
    }

    $targetTasks = @(
        $allTasks | Where-Object {
            $_.TaskName -match 'PushLaunch|PushRenewal|OMADM|Schedule to run OMADMClient'
        }
    )
    if (-not $targetTasks -or $targetTasks.Count -eq 0) {
        $targetTasks = $allTasks
    }

    $result.Candidates = $targetTasks.Count

    foreach ($task in $targetTasks) {
        $taskLabel = '{0}{1}' -f $task.TaskPath, $task.TaskName
        $taskState = [ordered]@{
            Name     = $taskLabel
            Start    = 'FAIL'
            Verified = 'FAIL'
            State    = ''
        }

        $beforeInfo = $null
        try { $beforeInfo = Get-ScheduledTaskInfo -TaskName $task.TaskName -TaskPath $task.TaskPath -ErrorAction SilentlyContinue } catch {}

        try {
            Start-ScheduledTask -TaskName $task.TaskName -TaskPath $task.TaskPath -ErrorAction Stop
            $result.Started++
            $taskState.Start = 'OK'
        }
        catch {
            $taskState.State = $_.Exception.Message
            $result.Tasks += [pscustomobject]$taskState
            continue
        }

        Start-Sleep -Seconds 2

        $afterTask = $null
        $afterInfo = $null
        try { $afterTask = Get-ScheduledTask -TaskName $task.TaskName -TaskPath $task.TaskPath -ErrorAction SilentlyContinue } catch {}
        try { $afterInfo = Get-ScheduledTaskInfo -TaskName $task.TaskName -TaskPath $task.TaskPath -ErrorAction SilentlyContinue } catch {}

        $verified = $false
        if ($afterTask -and ($afterTask.State -eq 'Running' -or $afterTask.State -eq 'Queued')) {
            $verified = $true
            $taskState.State = [string]$afterTask.State
        }
        elseif ($beforeInfo -and $afterInfo -and $afterInfo.LastRunTime -ne $beforeInfo.LastRunTime) {
            $verified = $true
            $taskState.State = 'LastRunTimeChanged'
        }
        elseif ($afterTask) {
            $taskState.State = [string]$afterTask.State
        }

        if ($verified) {
            $result.Verified++
            $taskState.Verified = 'OK'
        }

        $result.Tasks += [pscustomobject]$taskState
    }

    if ($result.Verified -gt 0) {
        $result.Detail = "Verified $($result.Verified) task(s) started"
    }
    elseif ($result.Started -gt 0) {
        $result.Detail = "Start requested for $($result.Started) task(s), but no start evidence was observed"
    }
    else {
        $result.Detail = 'Failed to start any EnterpriseMgmt task'
    }
}
catch {
    $result.Detail = $_.Exception.Message
}

$result | ConvertTo-Json -Compress -Depth 4
'@

        $sccmResult = $null
        try {
            $sccmResult = Invoke-SyncComputerRemoteStep -ComputerName $ComputerName -Command $remoteSyncScript -Description 'WorkSchoolSync' -ProgressLabel 'Waiting for Work or School sync result' -TimeoutSeconds 120 -InitialWaitSeconds 90
        }
        finally {
            try {
                if ($quickEditWasEnabled) { [CloudAutomation.ConsoleQuickEdit]::Enable() | Out-Null }
            }
            catch { }
        }

        if ($sccmResult.Success -and $sccmResult.Output) {
            try {
                $remoteData = ConvertFrom-SccmJsonOutput -Raw ([string]$sccmResult.Output)
                if ($remoteData.Verified -gt 0) {
                    $workSchoolOk = $true
                    Write-Centered ("Work or School sync task started on the device ({0} verified)." -f $remoteData.Verified) 'Green'
                    Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Work or School' -Result 'OK' -Detail $remoteData.Detail
                }
                else {
                    Write-Centered ("Work or School sync not confirmed: {0}" -f $remoteData.Detail) 'Yellow'
                    Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Work or School' -Result 'FAIL' -Detail $remoteData.Detail
                }
            }
            catch {
                Write-Centered 'Work or School sync returned unreadable output.' 'Yellow'
                Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Work or School' -Result 'FAIL' -Detail ([string]$sccmResult.Output)
            }
        }
        else {
            $failureDetail = if ($sccmResult -and $sccmResult.ErrorMessage) { $sccmResult.ErrorMessage } else { 'SCCM Run Script failed' }
            Write-Centered ("Work or School sync failed: {0}" -f $failureDetail) 'Yellow'
            Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Work or School' -Result 'FAIL' -Detail $failureDetail
        }

        Write-Host ''
        Write-Centered '--- Group Policy Refresh ---' 'Cyan'
        Write-Centered 'Running gpupdate /force through SCCM...' 'DarkGray'

        $gpupdateCommand = @'
$raw = (cmd.exe /c "echo N| gpupdate /force" 2>&1 | Out-String).Trim()
$status = if ($raw -match '(?i)restart.+computer|reboot.+computer|log off|restart now|do you want to restart') {
    'DECLINED_RESTART'
}
else {
    'NO_RESTART_PROMPT'
}
[pscustomobject]@{
    Status = $status
    Output = $raw
} | ConvertTo-Json -Compress
'@

        try {
            $quickEditWasEnabled = [CloudAutomation.ConsoleQuickEdit]::IsEnabled()
            if ($quickEditWasEnabled) { [CloudAutomation.ConsoleQuickEdit]::Disable() | Out-Null }
        }
        catch { $quickEditWasEnabled = $false }

        try {
            $gpupdateResult = Invoke-SyncComputerRemoteStep -ComputerName $ComputerName -Command $gpupdateCommand -Description 'GPUpdateForce' -ProgressLabel 'Waiting for gpupdate /force to finish' -TimeoutSeconds 900 -InitialWaitSeconds 120
        }
        finally {
            try {
                if ($quickEditWasEnabled) { [CloudAutomation.ConsoleQuickEdit]::Enable() | Out-Null }
            }
            catch { }
        }

        if ($gpupdateResult.Success) {
            try {
                $gpupdateData = ConvertFrom-SccmJsonOutput -Raw ([string]$gpupdateResult.Output)
                $gpUpdateOk = $true
                if ($gpupdateData.Status -eq 'DECLINED_RESTART') {
                    Write-Centered 'gpupdate /force completed. Restart prompt was shown and declined.' 'Green'
                    Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'GPUpdate' -Result 'OK' -Detail 'gpupdate /force completed; restart prompt shown and declined'
                }
                else {
                    Write-Centered 'gpupdate /force completed. No restart prompt was shown.' 'Green'
                    Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'GPUpdate' -Result 'OK' -Detail 'gpupdate /force completed; no restart prompt shown'
                }
            }
            catch {
                $gpUpdateOk = $true
                Write-Centered 'gpupdate /force completed, but restart-prompt status could not be parsed.' 'Yellow'
                Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'GPUpdate' -Result 'OK' -Detail 'gpupdate /force completed; restart prompt status unavailable'
            }
        }
        else {
            $gpFailure = if ($gpupdateResult.ErrorMessage) { $gpupdateResult.ErrorMessage } else { 'gpupdate /force failed' }
            Write-Centered ("gpupdate /force failed: {0}" -f $gpFailure) 'Yellow'
            Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'GPUpdate' -Result 'FAIL' -Detail $gpFailure
        }

        Write-Host ''
        if ($intuneOk -and $workSchoolOk -and $gpUpdateOk) {
            Write-Centered 'Intune sync, device sync, and gpupdate /force all completed.' 'Green'
            Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'End' -Result 'OK' -Detail 'Intune, Work or School sync, and gpupdate /force completed'
        }
        elseif ($intuneOk -or $workSchoolOk -or $gpUpdateOk) {
            Write-Centered 'Only some sync actions completed. Check the step results above.' 'Yellow'
            Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'End' -Result 'FAIL' -Detail ("Intune={0}; WorkOrSchool={1}; GPUpdate={2}" -f $intuneOk, $workSchoolOk, $gpUpdateOk)
        }
        else {
            Write-Centered 'No sync action could be confirmed.' 'Red'
            Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'End' -Result 'FAIL' -Detail 'Intune sync, Work or School sync, and gpupdate /force all failed'
        }

        Write-Host ''
        $padPrompt = [Math]::Max(0, [int](($width - $searchAgainPrompt.Length) / 2))
        Write-Host (' ' * $padPrompt + $searchAgainPrompt) -ForegroundColor Gray -NoNewline
        $key = Read-KeyIncludeKeyDown
        Write-Host ''
        if ($key.Key -eq 'Escape') { return }
        if (Test-KeyIsAffirmativeOrEnter -KeyInfo $key) { $searchAgain = $true }
    }
}
