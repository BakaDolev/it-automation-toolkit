<#
    Remote Command - Run a PowerShell command on a remote PC via SCCM Run Script and display the output.
    Uses Invoke-SccmRunScript from main.ps1 with -WaitForResult.
#>

function Invoke-RemoteCommand {
    $config = Get-AdminConfig
    if (-not $config) {
        Write-Host 'Config not found. Run first-time setup from the main menu.' -ForegroundColor Red
        Wait-KeyEnter
        return
    }

    $taskName = 'Remote Command'
    $lineLen = 52

    # Flush any buffered keypresses so stale input doesn't skip prompts
    function Clear-InputBuffer {
        try { while ([Console]::KeyAvailable) { [Console]::ReadKey($true) | Out-Null } } catch { }
    }

    $searchAgain = $true
    while ($searchAgain) {
        $searchAgain = $false
        $width = Get-ConsoleWidth
        Show-TaskScreen -Title 'Remote Command' -Description 'Run a PowerShell command on a remote PC via SCCM and view output.'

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

        # --- Command loop (run multiple commands on the same PC) ---
        $commandLoop = $true
        while ($commandLoop) {
            $commandLoop = $false
            $width = Get-ConsoleWidth

            # --- Command Input ---
            Write-Centered ("---  Remote Command on {0}  ---" -f $ComputerName) 'Cyan'
            Write-Centered ('=' * $lineLen) 'DarkGray'
            Write-Host ''
            Write-Centered 'Enter the PowerShell command to run remotely.' 'DarkGray'
            Write-Centered 'Paste multi-line scripts directly, then press Enter.' 'DarkGray'
            Write-Centered 'Escape at any point = back to menu.' 'DarkGray'
            Write-Host ''

            # Command input: supports paste of multi-line scripts.
            # After each line, if more input is buffered (paste), keep reading automatically.
            # If no buffered input, the user typed Enter manually = submit.
            $commandLines = [System.Collections.Generic.List[string]]::new()
            $lineNum = 1
            while ($true) {
                $linePrompt = if ($lineNum -eq 1) { 'Command: ' } else { "    ...: " }
                $padCmd = [Math]::Max(0, [int](($width - $linePrompt.Length - 10) / 2))
                Write-Host (' ' * $padCmd + $linePrompt) -ForegroundColor Cyan -NoNewline
                $lineInput = Read-LineWithEscape
                if ($null -eq $lineInput) { return }
                if (-not [string]::IsNullOrWhiteSpace($lineInput)) {
                    $commandLines.Add($lineInput)
                }
                $lineNum++
                # If no more input buffered, user pressed Enter manually = done
                Start-Sleep -Milliseconds 50
                $hasMore = $false
                try { $hasMore = [Console]::KeyAvailable } catch { }
                if (-not $hasMore) { break }
            }

            if ($commandLines.Count -eq 0) {
                Write-Centered 'No command entered.' 'Red'
                Write-Host ''
                $retryPrompt = 'Enter another command? (Y / Enter) || Escape = menu '
                $padRetry = [Math]::Max(0, [int](($width - $retryPrompt.Length) / 2))
                Write-Host (' ' * $padRetry + $retryPrompt) -ForegroundColor DarkGray -NoNewline
                Clear-InputBuffer
                $key = Read-KeyIncludeKeyDown
                if ($key.Key -eq 'Escape') { return }
                if (Test-KeyIsAffirmativeOrEnter -KeyInfo $key) { Write-Host ''; $commandLoop = $true; continue }
                return
            }

            # Join lines: single line stays as-is, multiple lines joined with newlines
            if ($commandLines.Count -eq 1) {
                $command = $commandLines[0].Trim()
            }
            else {
                $command = ($commandLines -join "`n").Trim()
            }

            Write-Host ''
            # Log first 200 chars of command for the log
            $logDetail = if ($command.Length -gt 200) { $command.Substring(0, 200) + '...' } else { $command }
            Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Command' -Result 'OK' -Detail ($logDetail -replace "`n", ' | ')

            # --- Confirm before running ---
            Write-Centered 'Command to execute:' 'Cyan'
            # Show the command lines
            $displayLines = $command -split "`n"
            foreach ($dLine in $displayLines) {
                $trimLine = $dLine.TrimEnd()
                if ($trimLine.Length -gt 100) { $trimLine = $trimLine.Substring(0, 97) + '...' }
                Write-Centered $trimLine 'White'
            }
            Write-Host ''

            $confirmPrompt = 'Run this command? (Y = yes, N / Escape = cancel) '
            $padConfirm = [Math]::Max(0, [int](($width - $confirmPrompt.Length) / 2))
            Write-Host (' ' * $padConfirm + $confirmPrompt) -ForegroundColor Cyan -NoNewline
            Clear-InputBuffer
            $confirmed = $false
            do {
                $key = Read-KeyIncludeKeyDown
                $ch = Get-KeySelectionChar -KeyInfo $key
                if ($key.Key -eq 'Escape' -or $ch -eq 'N') { Write-Host 'N'; break }
                if (Test-KeyIsAffirmativeOrEnter -KeyInfo $key) { Write-Host 'Y'; $confirmed = $true; break }
            } while ($true)
            Write-Host ''

            if (-not $confirmed) {
                Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Confirm' -Result 'Skip' -Detail 'Cancelled by user'
                Write-Centered 'Cancelled.' 'DarkGray'
                Write-Host ''
                $retryPrompt = 'Enter another command? (Y / Enter) || Escape = menu '
                $padRetry = [Math]::Max(0, [int](($width - $retryPrompt.Length) / 2))
                Write-Host (' ' * $padRetry + $retryPrompt) -ForegroundColor DarkGray -NoNewline
                Clear-InputBuffer
                $key = Read-KeyIncludeKeyDown
                if ($key.Key -eq 'Escape') { return }
                if (Test-KeyIsAffirmativeOrEnter -KeyInfo $key) { Write-Host ''; $commandLoop = $true; continue }
                return
            }

            # --- Disable QuickEdit to prevent console freeze ---
            $quickEditWasEnabled = $false
            try {
                $quickEditWasEnabled = [CloudAutomation.ConsoleQuickEdit]::IsEnabled()
                if ($quickEditWasEnabled) { [CloudAutomation.ConsoleQuickEdit]::Disable() | Out-Null }
            }
            catch { }

            # --- Execute via SCCM (fire command, poll for result ourselves) ---
            Write-Centered 'Sending command via SCCM Run Script...' 'Cyan'
            Write-Centered 'Do not click in the console window while waiting.' 'DarkGray'
            Write-Host ''

            # Fire the command with -ReturnPaths so we can poll the result file ourselves
            # Runner internally polls SCCM for up to 600s (10 min) — plenty of headroom
            $launch = Invoke-SccmRunScript -Command $command -ComputerName $ComputerName -Description "RemoteCmd" -ReturnPaths -TimeoutSeconds 600

            if (-not $launch.Success) {
                # Failed to even launch the runner
                try { if ($quickEditWasEnabled) { [CloudAutomation.ConsoleQuickEdit]::Enable() | Out-Null } } catch { }
                Write-Centered ('=' * $lineLen) 'DarkGray'
                Write-Centered 'Failed to send command.' 'Red'
                if ($launch.ErrorMessage) { Write-Centered $launch.ErrorMessage 'Red' }
                Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Execute' -Result 'FAIL' -Detail ($launch.ErrorMessage -replace "`n", ' ')
                Write-Centered ('=' * $lineLen) 'DarkGray'
                Write-Host ''
                $anotherPrompt = 'Run another command on this PC? (Y / Enter) || Escape = menu '
                $padAnother = [Math]::Max(0, [int](($width - $anotherPrompt.Length) / 2))
                Write-Host (' ' * $padAnother + $anotherPrompt) -ForegroundColor DarkGray -NoNewline
                Clear-InputBuffer
                $key = Read-KeyIncludeKeyDown
                Write-Host ''
                if ($key.Key -eq 'Escape') { return }
                if (Test-KeyIsAffirmativeOrEnter -KeyInfo $key) { $commandLoop = $true; Write-Host ''; continue }
                # Fall through to search-again
                Write-Host ''
                if (Read-BabylonSearchAgain -Width $width) { $searchAgain = $true }
                continue
            }

            $resultPath = $launch.ResultPath
            $runnerPath = $launch.RunnerPath
            $debugPath  = $launch.DebugPath

            # Poll for result file: first wait ~90s (CM module load + initial SCCM poll),
            # then check every 5s for 1 minute, then ask to keep waiting
            $initialWait = 90   # CM module + PSDrive + first few polls
            $chunkWait   = 60   # each subsequent "keep waiting?" chunk
            $totalElapsed = 0

            # Initial wait with countdown
            Write-Centered 'Waiting for result...' 'DarkGray'
            $waited = 0
            while ($waited -lt $initialWait -and -not (Test-Path $resultPath)) {
                Start-Sleep -Seconds 5
                $waited += 5
                $totalElapsed += 5
            }

            # Poll in 1-minute chunks, asking the user each time
            while (-not (Test-Path $resultPath)) {
                $minutes = [Math]::Floor($totalElapsed / 60)
                Write-Host ''
                Write-Centered ("No result yet ({0}m {1}s elapsed). Command may still be running." -f $minutes, ($totalElapsed % 60)) 'Yellow'
                $waitPrompt = 'Keep waiting? (Y / Enter = wait 1 more minute, N / Escape = stop) '
                $padWait = [Math]::Max(0, [int](($width - $waitPrompt.Length) / 2))
                Write-Host (' ' * $padWait + $waitPrompt) -ForegroundColor Cyan -NoNewline
                Clear-InputBuffer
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
            if ($success) {
                Write-Centered 'Command executed successfully.' 'Green'
                Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Execute' -Result 'OK' -Detail "ExitCode: $exitCode"

                if (-not [string]::IsNullOrWhiteSpace($output)) {
                    Write-Host ''
                    Write-Centered '--- Output ---' 'Cyan'
                    Write-Host ''
                    $outputIndent = '    '
                    $outputLines = $output -split "`n"
                    foreach ($line in $outputLines) {
                        Write-Host ($outputIndent + $line.TrimEnd()) -ForegroundColor White
                    }
                    Write-Host ''
                    Write-Centered '--- End of Output ---' 'Cyan'
                }
                else {
                    Write-Centered '(No output returned)' 'DarkGray'
                }

                if ($exitCode -ne 0) {
                    Write-Centered ("Exit code: {0}" -f $exitCode) 'Yellow'
                }
            }
            elseif ($timedOut) {
                Write-Centered 'Gave up waiting. Command may still be running on the remote PC.' 'Yellow'
                Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Execute' -Result 'Skip' -Detail "No result after ${totalElapsed}s"
            }
            else {
                # Real error -- log to task log and dedicated error log
                $errorDetail = if ($errorMsg) { $errorMsg -replace "`n", ' ' } else { "ExitCode: $exitCode" }
                Write-Centered 'Command failed.' 'Red'
                if ($errorMsg) { Write-Centered $errorMsg 'Red' }
                Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Execute' -Result 'FAIL' -Detail $errorDetail

                $errorLogDir = Join-Path $PSScriptRoot 'Logs'
                if (-not (Test-Path $errorLogDir)) { New-Item -Path $errorLogDir -ItemType Directory -Force | Out-Null }
                $errorLogFile = Join-Path $errorLogDir ("RemoteCommand Errors {0}.log" -f (Get-Date -Format 'dd-MM-yyyy'))
                $errorEntry = "[{0}] Computer={1} Command={2} Error={3}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $ComputerName, ($command -replace "`n", ' | '), $errorDetail
                Add-Content -Path $errorLogFile -Value $errorEntry -Encoding UTF8
            }

            Write-Centered ('=' * $lineLen) 'DarkGray'
            Write-Host ''

            # --- Another command on same PC? ---
            $anotherPrompt = 'Run another command on this PC? (Y / Enter) || Escape = menu '
            $padAnother = [Math]::Max(0, [int](($width - $anotherPrompt.Length) / 2))
            Write-Host (' ' * $padAnother + $anotherPrompt) -ForegroundColor DarkGray -NoNewline
            Clear-InputBuffer
            $key = Read-KeyIncludeKeyDown
            Write-Host ''
            if ($key.Key -eq 'Escape') { return }
            if (Test-KeyIsAffirmativeOrEnter -KeyInfo $key) {
                $commandLoop = $true
                Write-Host ''
                continue
            }
        }

        # --- Search again (different PC)? ---
        Write-Host ''
        if (Read-BabylonSearchAgain -Width $width) { $searchAgain = $true }
    }
}
