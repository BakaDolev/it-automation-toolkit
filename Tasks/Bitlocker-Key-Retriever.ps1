<#
    Bitlocker Key Retriever - Retrieve BitLocker recovery key from a remote PC via SCCM Run Script.
    The BitLocker key is taken straight from the PC via command (not from AD/Entra backup).
#>

function Invoke-BitlockerKeyRetriever {
    $config = Get-AdminConfig
    if (-not $config) {
        Write-Host 'Config not found. Run first-time setup from the main menu.' -ForegroundColor Red
        Wait-KeyEnter
        return
    }

    $taskName = 'Bitlocker Key Retriever'
    $lineLen = 52

    # Remote command to retrieve recovery key directly from the PC
    $remoteScript = @'
$vol = Get-BitLockerVolume -MountPoint C -ErrorAction SilentlyContinue
if (-not $vol) {
    $hash = @{ "Error" = "BitLocker not found on drive C" }
    return $hash | ConvertTo-Json -Compress
}
$protectors = @($vol.KeyProtector | Where-Object { $_.KeyProtectorType -eq 'RecoveryPassword' })
if ($protectors.Count -eq 0) {
    $hash = @{ "Error" = "No recovery password protector found" }
    return $hash | ConvertTo-Json -Compress
}
$keys = @($protectors | ForEach-Object { $_.RecoveryPassword })
$hash = @{ "RecoveryKeys" = ($keys -join '|'); "KeyCount" = $protectors.Count.ToString() }
return $hash | ConvertTo-Json -Compress
'@

    $searchAgain = $true
    while ($searchAgain) {
        $searchAgain = $false
        $width = Get-ConsoleWidth
        Show-TaskScreen -Title 'Bitlocker Key Retriever' -Description 'Retrieve BitLocker recovery key directly from a remote PC via SCCM.'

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

        # --- Disable QuickEdit to prevent console freeze ---
        $quickEditWasEnabled = $false
        try {
            $quickEditWasEnabled = [CloudAutomation.ConsoleQuickEdit]::IsEnabled()
            if ($quickEditWasEnabled) { [CloudAutomation.ConsoleQuickEdit]::Disable() | Out-Null }
        }
        catch { }

        # --- Execute via SCCM ---
        Write-Centered ("---  Bitlocker Key: {0}  ---" -f $ComputerName) 'Cyan'
        Write-Centered ('=' * $lineLen) 'DarkGray'
        Write-Host ''
        Write-Centered 'Retrieving BitLocker key via SCCM Run Script...' 'Cyan'
        Write-Centered '(Key is retrieved directly from the PC, not from AD/Entra backup)' 'DarkGray'
        Write-Centered 'Do not click in the console window while waiting.' 'DarkGray'
        Write-Host ''

        $launch = Invoke-SccmRunScript -Command $remoteScript -ComputerName $ComputerName -Description 'BitlockerKeyRetrieval' -ReturnPaths -TimeoutSeconds 300

        if (-not $launch.Success) {
            try { if ($quickEditWasEnabled) { [CloudAutomation.ConsoleQuickEdit]::Enable() | Out-Null } } catch { }
            Write-Centered ('=' * $lineLen) 'DarkGray'
            Write-Centered 'Failed to send command.' 'Red'
            if ($launch.ErrorMessage) { Write-Centered $launch.ErrorMessage 'Red' }
            Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'SCCM' -Result 'FAIL' -Detail ($launch.ErrorMessage -replace "`n", ' ')
            Write-Centered ('=' * $lineLen) 'DarkGray'
            Write-Host ''
            if (Read-BabylonSearchAgain -Width $width) { $searchAgain = $true }
            continue
        }

        $resultPath = $launch.ResultPath
        $runnerPath = $launch.RunnerPath
        $debugPath  = $launch.DebugPath

        # Poll for result: initial wait ~90s (CM module load), then chunks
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

        $success = (-not $errorMsg) -and (-not $timedOut) -and ($exitCode -eq 0)

        # --- Display result ---
        Write-Host ''
        Write-Centered ('=' * $lineLen) 'DarkGray'

        if ($success -and -not [string]::IsNullOrWhiteSpace($output)) {
            $json = $null
            try { 
                $json = $output | ConvertFrom-Json 
                if ($json -is [string]) { $json = $json | ConvertFrom-Json }
            } catch { }

            if ($json -and $json.Error) {
                Write-Centered $json.Error 'Yellow'
                Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Result' -Result 'Skip' -Detail $json.Error
            }
            elseif ($json -and $json.RecoveryKeys) {
                $keys = $json.RecoveryKeys -split '\|'
                Write-Centered '[ SUCCESS ]' 'Green'
                Write-Centered 'BitLocker Recovery Key(s) Retrieved from PC' 'Green'
                Write-Host ''
                $keyIndex = 1
                foreach ($k in $keys) {
                    $keyLabel = if ($keys.Count -gt 1) { "Key ${keyIndex}:" } else { 'Recovery Key:' }
                    Write-Centered $keyLabel 'DarkGray'
                    Write-Centered $k 'White'
                    if ($keyIndex -lt $keys.Count) { Write-Host '' }
                    $keyIndex++
                }
                # Do not log the actual key for security
                Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Result' -Result 'OK' -Detail ("KeyCount={0}" -f $keys.Count)
            }
            else {
                # Unexpected output format — show raw
                Write-Centered 'Unexpected output:' 'Yellow'
                Write-Centered $output 'White'
                Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Result' -Result 'OK' -Detail "RawOutput=$output"
            }
        }
        elseif ($timedOut) {
            Write-Centered 'Timed out waiting for result. PC may be offline.' 'Yellow'
            Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Result' -Result 'Skip' -Detail "No result after ${totalElapsed}s"
        }
        elseif ($success) {
            Write-Centered 'Command returned no output.' 'Yellow'
            Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Result' -Result 'Skip' -Detail 'Empty output'
        }
        else {
            Write-Centered 'Failed to retrieve BitLocker key.' 'Red'
            if ($errorMsg) { Write-Centered $errorMsg 'Red' }
            Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Result' -Result 'FAIL' -Detail ($errorMsg -replace "`n", ' ')
        }

        Write-Centered ('=' * $lineLen) 'DarkGray'
        Write-Host ''

        # --- Search again? ---
        if (Read-BabylonSearchAgain -Width $width) { $searchAgain = $true }
    }
}
