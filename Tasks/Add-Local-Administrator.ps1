<#
    Add Local Administrator
    Adds a user to the local Administrators group of a remote PC via SCCM Run Script.
    After adding, verifies the user is present in the group before confirming success.
#>

function Invoke-AddLocalAdministrator {
    $config = Get-AdminConfig
    if (-not $config) {
        Write-Host 'Config not found. Run first-time setup from the main menu.' -ForegroundColor Red
        Wait-KeyEnter
        return
    }

    $credential = if (-not $script:RunningAsConfigAdmin) { Get-AdminCredential } else { $null }
    $taskName = 'Add Local Administrator'
    $lineLen = 52

    $searchAgain = $true
    while ($searchAgain) {
        $searchAgain = $false
        $width = Get-ConsoleWidth
        Show-TaskScreen -Title 'Add Local Administrator' -Description 'Add a user to the local Administrators group via SCCM.'

        # --- Computer Name ---
        $computerPrompt = 'Computer Name: '
        $padComputer = [Math]::Max(0, [int](($width - $computerPrompt.Length - 10) / 2))
        Write-Host (' ' * $padComputer + $computerPrompt) -ForegroundColor Cyan -NoNewline
        $inputName = Read-LineWithEscape
        if ($null -eq $inputName) { return }
        $ComputerName = ($inputName -split '\.')[0].Trim()
        if ([string]::IsNullOrWhiteSpace($ComputerName)) {
            Write-Centered 'No computer name entered.' 'Red'
            Write-Host ''
            if (Read-BabylonSearchAgain -Width $width) { $searchAgain = $true }
            continue
        }
        Write-Host ''
        Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Input' -Result 'OK' -Detail "Computer: $ComputerName"

        # --- Verify Computer in AD ---
        $adParams = @{
            Identity    = $ComputerName
            Server      = $config.Domain
            ErrorAction = 'Stop'
        }
        if ($credential) { $adParams['Credential'] = $credential }

        try {
            $adComputer = Get-ADComputer @adParams
            $ComputerName = $adComputer.Name
        }
        catch {
            Write-Centered "Computer '$ComputerName' not found in Active Directory." 'Yellow'
            Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'AD' -Result 'FAIL' -Detail 'Not found'
            Write-Host ''
            if (Read-BabylonSearchAgain -Width $width) { $searchAgain = $true }
            continue
        }

        Write-Centered ("---  Add Local Admin: {0}  ---" -f $ComputerName) 'Cyan'
        Write-Centered ('=' * $lineLen) 'DarkGray'
        Write-Host ''

        # --- Employee ID / Username ---
        $userPrompt = 'Employee ID or Username: '
        $padUser = [Math]::Max(0, [int](($width - $userPrompt.Length - 10) / 2))
        Write-Host (' ' * $padUser + $userPrompt) -ForegroundColor Cyan -NoNewline
        $inputUser = Read-LineWithEscape
        if ($null -eq $inputUser) { return }

        $empId = $inputUser.Trim()
        if ([string]::IsNullOrWhiteSpace($empId)) {
            Write-Centered 'No user entered.' 'Red'
            Write-Host ''
            if (Read-BabylonSearchAgain -Width $width) { $searchAgain = $true }
            continue
        }

        # --- Resolve user in AD when possible ---
        Write-Host ''
        $samAccountName = $empId
        $displayName = $null
        $empIdUpper = $empId.ToUpperInvariant()
        $looksLikeEmployeeId = ($empIdUpper -match '^(E\d{6}|TC\d{5})$')

        if ($looksLikeEmployeeId -and (Get-Command 'Get-BabylonPreferredRecordByEmployeeId' -ErrorAction SilentlyContinue)) {
            $userRecord = Get-BabylonPreferredRecordByEmployeeId -EmployeeId $empIdUpper -Config $config -Credential $credential
            if ($userRecord -and $userRecord.SamAccountName) {
                $samAccountName = $userRecord.SamAccountName
                $displayName = $userRecord.DisplayName
                Write-Centered ("Resolved: {0} ({1})" -f $displayName, $samAccountName) 'Green'
            }
        }
        else {
            $safeSam = $empId -replace "'", "''"
            $userParams = @{
                Filter      = "samAccountName -eq '$safeSam'"
                Server      = $config.Domain
                Properties  = @('GivenName', 'Surname', 'DisplayName', 'Name', 'samAccountName')
                ErrorAction = 'SilentlyContinue'
            }
            if ($credential) { $userParams['Credential'] = $credential }

            $resolvedUser = Get-ADUser @userParams | Select-Object -First 1
            if ($resolvedUser) {
                $userInfo = Resolve-UserDisplayInfo -User $resolvedUser -Config $config -Credential $credential
                if ($userInfo) {
                    $samAccountName = $resolvedUser.samAccountName
                    $displayName = $userInfo.DisplayName
                    Write-Centered ("Resolved: {0} ({1})" -f $displayName, $samAccountName) 'Green'
                }
            }
        }

        $targetUser = "{0}\{1}" -f $config.Domain, $samAccountName
        $confirmName = if ($displayName) { $displayName } else { $samAccountName }
        Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Resolve' -Result 'OK' -Detail "User=$targetUser"

        # --- Confirm ---
        Write-Host ''
        $confirmLabel = "Add {0} as local admin on {1}? (Y/N) " -f $confirmName, $ComputerName
        $padConfirm = [Math]::Max(0, [int](($width - $confirmLabel.Length) / 2))
        Write-Host (' ' * $padConfirm + $confirmLabel) -ForegroundColor Cyan -NoNewline

        $confirmed = $false
        do {
            $keyConf = Read-KeyIncludeKeyDown
            if ($keyConf.Key -eq 'Escape') { Write-Host 'N'; break }
            $chConf = Get-KeySelectionChar -KeyInfo $keyConf
            if ($chConf -eq 'Y') { Write-Host 'Y'; $confirmed = $true; break }
            if ($chConf -eq 'N') { Write-Host 'N'; break }
        } while ($true)

        if (-not $confirmed) {
            Write-Centered 'Cancelled.' 'DarkGray'
            Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Confirm' -Result 'Skip' -Detail "Cancelled for $targetUser"
            Write-Host ''
            if (Read-BabylonSearchAgain -Width $width) { $searchAgain = $true }
            continue
        }

        # --- Disable QuickEdit ---
        $quickEditWasEnabled = $false
        try {
            $quickEditWasEnabled = [CloudAutomation.ConsoleQuickEdit]::IsEnabled()
            if ($quickEditWasEnabled) { [CloudAutomation.ConsoleQuickEdit]::Disable() | Out-Null }
        }
        catch { }

        # --- Build remote script: add user + verify membership ---
        # Single SCCM execution: adds user, then checks group to confirm.
        # Returns JSON: {"Added":"OK/FAIL","Verified":"true/false","Detail":"..."}
        $escapedTarget = $targetUser -replace "'", "''"
        $escapedSam    = $samAccountName -replace "'", "''"
        $remoteScript = @"
`$result = @{ Added = 'FAIL'; Verified = 'false'; Detail = '' }
try {
    `$addOutput = net localgroup administrators "$escapedTarget" /add 2>&1
    `$addText = (`$addOutput | Out-String).Trim()
    if (`$LASTEXITCODE -eq 0) {
        `$result.Added = 'OK'
        `$result.Detail = `$addText
    }
    else {
        `$result.Detail = `$addText
        `$result | ConvertTo-Json -Compress
        return
    }
}
catch {
    `$result.Detail = `$_.Exception.Message
    `$result | ConvertTo-Json -Compress
    return
}
# Verify: check if user is now in the Administrators group
try {
    `$members = net localgroup administrators 2>&1 | Out-String
    `$expectedSam = '$escapedSam'.ToLowerInvariant()
    `$expectedTarget = '$escapedTarget'.ToLowerInvariant()
    `$memberLines = @(
        `$members -split "`r?`n" |
            ForEach-Object { $_.Trim() } |
            Where-Object {
                -not [string]::IsNullOrWhiteSpace($_) -and
                $_ -notmatch '^-+$' -and
                $_ -notmatch '^(?i)alias name|comment|members|the command completed successfully'
            }
    )
    `$matched = $false
    foreach (`$memberLine in `$memberLines) {
        `$normalizedLine = `$memberLine.ToLowerInvariant()
        `$lineSam = if (`$memberLine -match '^(?:[^\\]+\\)?(.+)$') { $Matches[1].ToLowerInvariant() } else { `$normalizedLine }
        if (`$normalizedLine -eq `$expectedTarget -or `$normalizedLine -eq `$expectedSam -or `$lineSam -eq `$expectedSam) {
            `$matched = $true
            break
        }
    }
    if (`$matched) {
        `$result.Verified = 'true'
    }
    else {
        `$result.Verified = 'false'
        `$result.Detail += ' | Verify: user not found in group after add'
    }
}
catch {
    `$result.Verified = 'false'
    `$result.Detail += ' | Verify failed: ' + `$_.Exception.Message
}
`$result | ConvertTo-Json -Compress
"@

        Write-Host ''
        Write-Centered 'Adding user via SCCM Run Script...' 'Cyan'
        Write-Centered 'Do not click in the console window while waiting.' 'DarkGray'
        Write-Host ''

        $launch = Invoke-SccmRunScript -Command $remoteScript -ComputerName $ComputerName -Description 'AddLocalAdmin' -ReturnPaths -TimeoutSeconds 300

        if (-not $launch.Success) {
            try { if ($quickEditWasEnabled) { [CloudAutomation.ConsoleQuickEdit]::Enable() | Out-Null } } catch { }
            Write-Centered ('=' * $lineLen) 'DarkGray'
            Write-Centered 'Failed to send command.' 'Red'
            if ($launch.ErrorMessage) { Write-Centered $launch.ErrorMessage 'Red' }
            Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'SCCM' -Result 'FAIL' -Detail ($launch.ErrorMessage -replace "`n", ' ')
            Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'End' -Result 'FAIL' -Detail 'Failed to send SCCM command'
            Write-Centered ('=' * $lineLen) 'DarkGray'
            Write-Host ''
            if (Read-BabylonSearchAgain -Width $width) { $searchAgain = $true }
            continue
        }

        $resultPath = $launch.ResultPath
        $runnerPath = $launch.RunnerPath
        $debugPath  = $launch.DebugPath

        # Poll for result
        $initialWait = 90
        $chunkWait   = 60
        $totalElapsed = 0

        Write-Centered 'Waiting for result...' 'DarkGray'
        $waited = 0
        while ($waited -lt $initialWait -and -not (Test-Path $resultPath)) {
            Start-Sleep -Seconds 5
            $waited += 5
            $totalElapsed += 5
        }

        while (-not (Test-Path $resultPath)) {
            $minutes = [Math]::Floor($totalElapsed / 60)
            Write-Host ''
            Write-Centered ("No result yet ({0}m {1}s elapsed)." -f $minutes, ($totalElapsed % 60)) 'Yellow'
            $waitPrompt = 'Keep waiting? (Y / Enter = wait 1 more minute, N / Escape = stop) '
            $padWait = [Math]::Max(0, [int](($width - $waitPrompt.Length) / 2))
            Write-Host (' ' * $padWait + $waitPrompt) -ForegroundColor Cyan -NoNewline
            $keepWaiting = $false
            do {
                $key = Read-KeyIncludeKeyDown
                $ch = Get-KeySelectionChar -KeyInfo $key
                if ($key.Key -eq 'Escape' -or $ch -eq 'N') { Write-Host 'N'; break }
                if (Test-KeyIsAffirmativeOrEnter -KeyInfo $key) { Write-Host 'Y'; $keepWaiting = $true; break }
            } while ($true)

            if (-not $keepWaiting) { break }

            Write-Centered 'Waiting...' 'DarkGray'
            $chunkElapsed = 0
            while ($chunkElapsed -lt $chunkWait -and -not (Test-Path $resultPath)) {
                Start-Sleep -Seconds 5
                $chunkElapsed += 5
                $totalElapsed += 5
            }
        }

        # --- Restore QuickEdit ---
        try { if ($quickEditWasEnabled) { [CloudAutomation.ConsoleQuickEdit]::Enable() | Out-Null } } catch { }

        # --- Parse result ---
        $output = $null
        $exitCode = -1
        $errorMsg = $null
        $timedOut = $false

        if (Test-Path $resultPath) {
            $lines = Get-Content $resultPath
            foreach ($line in $lines) {
                if ($line -match '^Output:(.*)') { $output = $Matches[1] }
                elseif ($line -match '^ExitCode:(.*)') { $exitCode = [int]$Matches[1] }
                elseif ($line -match '^TimedOut:(.*)') { $timedOut = $Matches[1] -eq 'true' }
                elseif ($line -match '^ERROR:(.*)') { $errorMsg = $Matches[1] }
            }
        }
        else {
            $timedOut = $true
        }

        # Cleanup temp files
        Remove-Item $resultPath -Force -ErrorAction SilentlyContinue
        Remove-Item $runnerPath -Force -ErrorAction SilentlyContinue
        Remove-Item $debugPath  -Force -ErrorAction SilentlyContinue

        $sccmSuccess = (-not $errorMsg) -and (-not $timedOut) -and ($exitCode -eq 0)

        # --- Display result ---
        Write-Host ''
        Write-Centered ('=' * $lineLen) 'DarkGray'
        $endResult = 'FAIL'
        $endDetail = 'Task ended without a final result'

        if ($sccmSuccess -and -not [string]::IsNullOrWhiteSpace($output)) {
            # Parse the JSON result: {"Added":"OK","Verified":"true","Detail":"..."}
            $json = $null
            try {
                $json = ConvertFrom-SccmJsonOutput -Raw ([string]$output)
            }
            catch { }

            if ($json -and $json.Added -eq 'OK' -and $json.Verified -eq 'true') {
                Write-Centered ("Successfully added {0} as local admin on {1}." -f $confirmName, $ComputerName) 'Green'
                Write-Centered 'Verified: user is in the Administrators group.' 'Green'
                Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Add' -Result 'OK' -Detail "$targetUser (verified)"
                $endResult = 'OK'
                $endDetail = "$targetUser (verified)"
            }
            elseif ($json -and $json.Added -eq 'OK' -and $json.Verified -ne 'true') {
                Write-Centered ("Added {0}, but verification failed." -f $confirmName) 'Yellow'
                Write-Centered 'User may not be in the group yet — check manually.' 'Yellow'
                Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Add' -Result 'OK' -Detail "$targetUser (add OK, verify failed)"
                $endResult = 'FAIL'
                $endDetail = "$targetUser (add OK, verify failed)"
            }
            elseif ($json -and $json.Added -eq 'FAIL') {
                Write-Centered 'Failed to add user.' 'Red'
                if ($json.Detail) { Write-Centered $json.Detail 'Red' }
                Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Add' -Result 'FAIL' -Detail ($json.Detail -replace "`n", ' ')
                $endResult = 'FAIL'
                $endDetail = ($json.Detail -replace "`n", ' ')
            }
            else {
                # Unexpected output — show raw
                Write-Centered 'Unexpected output:' 'Yellow'
                Write-Centered $output 'White'
                Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Add' -Result 'OK' -Detail "Raw: $output"
                $endResult = 'FAIL'
                $endDetail = "Unexpected output: $output"
            }
        }
        elseif ($timedOut) {
            Write-Centered 'Timed out waiting for result. PC may be offline.' 'Yellow'
            Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Add' -Result 'Skip' -Detail "No result after ${totalElapsed}s"
            $endResult = 'FAIL'
            $endDetail = "No result after ${totalElapsed}s"
        }
        elseif ($sccmSuccess) {
            Write-Centered 'Command returned no output.' 'Yellow'
            Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Add' -Result 'Skip' -Detail 'Empty output'
            $endResult = 'FAIL'
            $endDetail = 'Empty output'
        }
        else {
            Write-Centered 'Failed to execute command.' 'Red'
            if ($errorMsg) { Write-Centered $errorMsg 'Red' }
            Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Add' -Result 'FAIL' -Detail ($errorMsg -replace "`n", ' ')
            $endResult = 'FAIL'
            $endDetail = ($errorMsg -replace "`n", ' ')
        }

        Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'End' -Result $endResult -Detail $endDetail
        Write-Centered ('=' * $lineLen) 'DarkGray'
        Write-Host ''

        # --- Search again? ---
        if (Read-BabylonSearchAgain -Width $width) { $searchAgain = $true }
    }
}
