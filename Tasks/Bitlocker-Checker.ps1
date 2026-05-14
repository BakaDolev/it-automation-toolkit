<#
    Bitlocker Checker - Check BitLocker encryption status on a remote PC via SCCM Run Script.
    Runs the corp encryption-check script remotely and reports whether the PC is compliant.
#>

function Invoke-BitlockerChecker {
    $config = Get-AdminConfig
    if (-not $config) {
        Write-Host 'Config not found. Run first-time setup from the main menu.' -ForegroundColor Red
        Wait-KeyEnter
        return
    }

    $taskName = 'Bitlocker Checker'
    $lineLen = 52

    # The remote script checks BitLocker/McAfee encryption and returns JSON: {"Encrypt":"1"} or {"Encrypt":"0"}
    # This is the exact corp encryption-check script — do not modify without verifying against IT support's version.
    $remoteScript = @'
$test = 0

            $Install_Date = $(

        try {

            # Get Install Date from registry



            (Get-ChildItem -Path HKLM:\System\Setup\Source* -ErrorAction SilentlyContinue| ForEach-Object {

                 Get-ItemProperty -Path Registry::$_ -Name "InstallDate" -ErrorAction SilentlyContinue} |

                Select-Object ProductName, ReleaseID, CurrentBuild, @{n="Install Date"; e={([DateTime]'1/1/1970').AddSeconds($_.InstallDate)}} | Sort-Object "Install Date").'Install Date'

                }





        catch {

            # Skip if errors

        }

                try {

            # Get Install date from WMI

            $(Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction SilentlyContinue).InstallDate

        }

        catch {

            # Skip if errors

        }



          ) | Sort-Object | Select-Object -First 1





          $start_256=[datetime]::ParseExact("08/01/2024", "MM/dd/yyyy", $null)



          if ($Install_Date.Date -gt $start_256)



          {

          #defender

          if ((Get-BitLockerVolume -MountPoint c -ErrorAction SilentlyContinue).EncryptionMethod -eq 'XtsAes256') {$test = 1}



          }

          else

          {

          #defender

          if ((Get-BitLockerVolume -MountPoint c).EncryptionMethod -eq 'XtsAes128' -or (Get-BitLockerVolume -MountPoint c -ErrorAction SilentlyContinue).EncryptionMethod -eq 'XtsAes256' ) {$test = 1}

          #mcafee

          if ( (Get-ItemProperty -Path 'HKLM:\SOFTWARE\WOW6432Node\McAfee EndPoint Encryption\MfeEpePc\Status' -Name 'Activated' -ErrorAction SilentlyContinue).Activated -eq 'Yes') {$test = 1}

          }



          $hash = @{"Encrypt" = $test.ToString()}

          return $hash | ConvertTo-Json -Compress
'@

    $searchAgain = $true
    while ($searchAgain) {
        $searchAgain = $false
        $width = Get-ConsoleWidth
        Show-TaskScreen -Title 'Bitlocker Checker' -Description 'Check BitLocker encryption status on a remote PC via SCCM.'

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
        Write-Centered ("---  Bitlocker Check: {0}  ---" -f $ComputerName) 'Cyan'
        Write-Centered ('=' * $lineLen) 'DarkGray'
        Write-Host ''
        Write-Centered 'Checking BitLocker status via SCCM Run Script...' 'Cyan'
        Write-Centered 'Do not click in the console window while waiting.' 'DarkGray'
        Write-Host ''

        $launch = Invoke-SccmRunScript -Command $remoteScript -ComputerName $ComputerName -Description 'BitlockerCheck' -ReturnPaths -TimeoutSeconds 300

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
            # Parse the JSON output: {"Encrypt":"1"} or {"Encrypt":"0"}
            $encrypted = $false
            try {
                $json = $output | ConvertFrom-Json
                while ($json -is [string]) {
                    $json = $json | ConvertFrom-Json
                }
                
                if ($null -ne $json -and $json.PSObject.Properties.Match('Encrypt').Count -gt 0) {
                    if ([string]$json.Encrypt -eq '1') { 
                        $encrypted = $true 
                    }
                } elseif ([string]$json -eq '1') {
                    $encrypted = $true
                }
            }
            catch { }

            # If JSON parse failed or returned unexpected schema, try raw match
            if (-not $encrypted) {
                if ($output -match '"Encrypt"\s*:\s*"?1"?' -or $output.Trim() -eq '1' -or $output.Trim() -eq '"1"') {
                    $encrypted = $true
                }
            }

            if ($encrypted) {
                Write-Centered 'BitLocker Status: ENCRYPTED' 'Green'
                Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Result' -Result 'OK' -Detail 'Encrypted=Yes'
            }
            else {
                Write-Centered 'BitLocker Status: NOT ENCRYPTED' 'Red'
                Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Result' -Result 'OK' -Detail 'Encrypted=No'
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
            Write-Centered 'Failed to check BitLocker status.' 'Red'
            if ($errorMsg) { Write-Centered $errorMsg 'Red' }
            Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Result' -Result 'FAIL' -Detail ($errorMsg -replace "`n", ' ')
        }

        Write-Centered ('=' * $lineLen) 'DarkGray'
        Write-Host ''

        # --- Search again? ---
        if (Read-BabylonSearchAgain -Width $width) { $searchAgain = $true }
    }
}
