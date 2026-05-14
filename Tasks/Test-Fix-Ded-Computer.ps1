<#
    Test Fix Ded Computer: Non-destructive dry run of Fix-Ded-Computer.
    Runs the full pipeline (SCCM Run Script, Graph API, AD queries) against a working PC
    without making any changes. Validates all systems are reachable and commands execute.
    Called from main.ps1 via the hidden test menu.
#>

function Invoke-TestFixDedComputer {

    $taskName = 'Test-Fix-Ded-Computer'
    $config = Get-AdminConfig
    $credential = if (-not $script:RunningAsConfigAdmin) { Get-AdminCredential } else { $null }

    if (-not $config) {
        Write-Host 'Config not found. Run first-time setup from the main menu.' -ForegroundColor Red
        Write-AdminTaskLog -Task $taskName -ComputerName 'N/A' -Target 'N/A' -Result 'FAIL' -Detail 'Config missing'
        Wait-KeyEnter
        return
    }

    $targetOU = 'OU=WindowsDefender,OU=Windows11,OU=Computers,OU=MainOffice,DC=corp,DC=example,DC=com'

    Disable-QuickEdit
    try {
    $searchAgain = $true
    while ($searchAgain) {
        $searchAgain = $false
        try {
        Show-TaskScreen -Title 'Test Fix Ded Computer [DRY RUN]' -Description 'Non-destructive test of Fix Ded Computer pipeline. No changes will be made.'
        $width = Get-ConsoleWidth
        $searchAgainPrompt = 'Search again? (Y / Enter) || Escape = menu '
        $padPrompt = [Math]::Max(0, [int](($width - $searchAgainPrompt.Length) / 2))
        $inputPromptText = 'Computer Name (target PC to test against): '
        $padInput = [Math]::Max(0, [int](($width - $inputPromptText.Length - 10) / 2))

        Write-Host ''
        Write-Centered '*** DRY RUN MODE - NO CHANGES WILL BE MADE ***' 'Yellow'
        Write-Host ''

        Write-Host (' ' * $padInput + $inputPromptText) -ForegroundColor Cyan -NoNewline
        $inputName = Read-LineWithEscape
        if ($null -eq $inputName) { return }
        $inputName = $inputName.Trim()
        if ([string]::IsNullOrWhiteSpace($inputName)) {
            Write-Centered 'Computer name cannot be empty.' 'Yellow'
            Write-Host (' ' * $padPrompt + $searchAgainPrompt) -ForegroundColor Gray -NoNewline
            $key = Read-KeyIncludeKeyDown; Write-Host ''
            if ($key.Key -eq 'Escape') { return }
            if (Test-KeyIsAffirmativeOrEnter -KeyInfo $key) { $searchAgain = $true } else { return }
            continue
        }
        $ComputerName = ($inputName -split '\.')[0].Trim()

        Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Start' -Result 'OK' -Detail 'Dry run started'

        $stepResults = [ordered]@{}

        function Show-StepStatus {
            param([string]$StepLabel, [string]$Message, [string]$Color = 'Green')
            Write-Centered "$StepLabel $Message" $Color
        }

        # Parse SCCM JSON array output (e.g. '["","line1","line2",""]') into clean lines
        function Format-SccmOutput {
            param([string]$Raw)
            if (-not $Raw) { return $Raw }
            if ($Raw.StartsWith('[')) {
                try {
                    $arr = $Raw | ConvertFrom-Json
                    $lines = @($arr | Where-Object { $_ -and $_.Trim() })
                    return ($lines -join ' | ')
                }
                catch { return $Raw }
            }
            return $Raw
        }

        # ============================================================
        # PRE-FLIGHT: SCCM Run Script connectivity check
        # ============================================================
        Write-Host ''
        Write-Centered '--- Pre-flight: SCCM Run Script Check ---' 'Cyan'
        Write-Centered 'Testing SCCM Run Script pipeline (hostname)...' 'DarkGray'

        $preFlightResult = Invoke-SccmRunScript -Command 'hostname' -ComputerName $ComputerName -Description 'PreFlight' -TimeoutSeconds 30 -WaitForResult
        if ($preFlightResult.Success) {
            Write-Centered "SCCM pipeline OK: $($preFlightResult.Output)" 'Green'
            $stepResults['Pre-flight'] = 'OK'
            Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Pre-flight' -Result 'OK' -Detail "SCCM Run Script OK"
        }
        else {
            Write-Centered "SCCM pipeline FAILED: $($preFlightResult.ErrorMessage)" 'Red'
            $stepResults['Pre-flight'] = 'FAIL'
            Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Pre-flight' -Result 'FAIL' -Detail $preFlightResult.ErrorMessage
        }

        # ============================================================
        # STEP 1: AD Read (NOT enable)
        # ============================================================
        Write-Host ''
        Write-Centered '--- Step 1/11: AD Read Computer [DRY RUN] ---' 'Cyan'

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
            $ComputerName = $adComputer.Name

            $enabledText = if ($adComputer.Enabled) { 'Enabled' } else { 'DISABLED' }
            Show-StepStatus '[Step 1/11]' "AD: $enabledText | OS: $($adComputer.OperatingSystem)" $(if ($adComputer.Enabled) { 'Green' } else { 'Yellow' })
            if (-not $adComputer.Enabled) { Write-Centered '(Real task would Enable-ADAccount)' 'DarkGray' }
            $stepResults['Step 1 AD'] = "OK ($enabledText)"
            Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'AD Read' -Result 'OK' -Detail "Enabled=$($adComputer.Enabled)"
        }
        catch {
            Show-StepStatus '[Step 1/11]' "AD FAILED: $($_.Exception.Message)" 'Red'
            $stepResults['Step 1 AD'] = 'FAIL'
            Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'AD Read' -Result 'FAIL' -Detail $_.Exception.Message
        }

        # ============================================================
        # STEP 2: AD Check OU (NOT move)
        # ============================================================
        Write-Host ''
        Write-Centered '--- Step 2/11: AD Check OU [DRY RUN] ---' 'Cyan'

        if ($adComputer) {
            $currentOU = ($adComputer.DistinguishedName -replace '^CN=[^,]+,', '')
            Write-Centered "Current OU: $currentOU" 'DarkGray'
            Write-Centered "Target OU:  $targetOU" 'DarkGray'
            if ($currentOU -eq $targetOU) {
                Show-StepStatus '[Step 2/11]' 'Already in correct OU' 'Green'
                $stepResults['Step 2 OU'] = 'OK (correct)'
            }
            else {
                Show-StepStatus '[Step 2/11]' 'WOULD move to target OU (dry run)' 'Yellow'
                $stepResults['Step 2 OU'] = 'OK (would move)'
            }
            Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'AD OU' -Result 'OK' -Detail "Current=$currentOU"
        }
        else {
            Show-StepStatus '[Step 2/11]' 'Skipped (no AD object)' 'Yellow'
            $stepResults['Step 2 OU'] = 'Skip'
        }

        # ============================================================
        # STEP 3: OS Check + SCCM simple command test (slmgr /dli)
        # ============================================================
        Write-Host ''
        Write-Centered '--- Step 3/11: OS Check + SCCM Simple Cmd [DRY RUN] ---' 'Cyan'

        if ($adComputer -and $adComputer.OperatingSystem) {
            Write-Centered "OS from AD: $($adComputer.OperatingSystem)" 'DarkGray'
            if ($adComputer.OperatingSystem -match 'Enterprise') {
                Show-StepStatus '[Step 3/11]' 'OS: Already Enterprise' 'Green'
            }
            else {
                Show-StepStatus '[Step 3/11]' 'OS: NOT Enterprise (real task runs SLMGR /ipk + /ato)' 'Yellow'
            }
        }

        Write-Centered 'Running slmgr /dli via SCCM...' 'DarkGray'
        $slmgrResult = Invoke-SccmRunScript -Command 'cscript //nologo C:\Windows\System32\slmgr.vbs /dli' -ComputerName $ComputerName -Description 'SLMGR-DLI' -TimeoutSeconds 45 -WaitForResult
        if ($slmgrResult.Success) {
            $slmgrClean = Format-SccmOutput $slmgrResult.Output
            # Extract just edition + status from verbose slmgr output
            $edition = if ($slmgrClean -match 'Name:\s*(.+?)(\s*\||$)') { $Matches[1].Trim() } else { '' }
            $licStatus = if ($slmgrClean -match 'License Status:\s*(.+?)(\s*\||$)') { $Matches[1].Trim() } else { '' }
            $subEdition = if ($slmgrClean -match 'Subscription edition:\s*(.+?)(\s*\||$)') { $Matches[1].Trim() } else { '' }
            $subStatus = if ($slmgrClean -match 'Subscription status:\s*(.+?)(\s*\||$)') { $Matches[1].Trim() } else { '' }
            $licSummary = if ($subEdition) { "$subEdition ($subStatus)" } elseif ($edition) { "$edition ($licStatus)" } else { $slmgrClean }
            Show-StepStatus '[Step 3/11]' "SCCM OK - $licSummary" 'Green'
            $stepResults['Step 3 SCCM'] = 'OK'
        }
        else {
            Show-StepStatus '[Step 3/11]' "SCCM command FAILED: $($slmgrResult.ErrorMessage)" 'Red'
            $stepResults['Step 3 SCCM'] = 'FAIL'
        }
        Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'SCCM Simple' -Result $(if ($slmgrResult.Success) { 'OK' } else { 'FAIL' }) -Detail "slmgr /dli"

        # ============================================================
        # STEP 4: Test multi-line SCCM command (encoded)
        # ============================================================
        Write-Host ''
        Write-Centered '--- Step 4/11: SCCM Multi-line Cmd [DRY RUN] ---' 'Cyan'
        Write-Centered 'Running hostname script via encoded command...' 'DarkGray'

        $testScript = @'
$info = @()
$info += "Hostname: $env:COMPUTERNAME"
$info += "User: $env:USERNAME"
$info += "Domain: $env:USERDOMAIN"
$info -join ' | '
'@
        $complexResult = Invoke-SccmRunScript -Command $testScript -ComputerName $ComputerName -Description 'TestHostInfo' -TimeoutSeconds 60 -WaitForResult
        if ($complexResult.Success) {
            $complexClean = Format-SccmOutput $complexResult.Output
            Show-StepStatus '[Step 4/11]' $complexClean 'Green'
            $stepResults['Step 4 Complex'] = 'OK'
        }
        else {
            Show-StepStatus '[Step 4/11]' "FAILED: $($complexResult.ErrorMessage)" 'Red'
            $stepResults['Step 4 Complex'] = 'FAIL'
        }
        Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'SCCM Complex' -Result $(if ($complexResult.Success) { 'OK' } else { 'FAIL' }) -Detail "Multi-line test"

        # ============================================================
        # STEP 5: dsregcmd /status (NOT /leave)
        # ============================================================
        Write-Host ''
        Write-Centered '--- Step 5/11: dsregcmd /status [DRY RUN] ---' 'Cyan'
        Write-Centered 'Running dsregcmd /status (read-only, NOT /leave)...' 'DarkGray'

        $dsregScript = @'
$out = dsregcmd /status 2>&1
$joined = ($out | Select-String 'AzureAdJoined')
$tenant = ($out | Select-String 'TenantName')
$j = if ($joined) { $joined.ToString().Trim() } else { 'AzureAdJoined: N/A' }
$t = if ($tenant) { $tenant.ToString().Trim() } else { 'TenantName: N/A' }
Write-Output "$j | $t"
'@
        $dsregResult = Invoke-SccmRunScript -Command $dsregScript -ComputerName $ComputerName -Description 'DsregStatus' -TimeoutSeconds 45 -WaitForResult
        if ($dsregResult.Success) {
            $dsregClean = Format-SccmOutput $dsregResult.Output
            Show-StepStatus '[Step 5/11]' $dsregClean 'Green'
            $stepResults['Step 5 dsregcmd'] = 'OK'
        }
        else {
            Show-StepStatus '[Step 5/11]' "FAILED: $($dsregResult.ErrorMessage)" 'Yellow'
            $stepResults['Step 5 dsregcmd'] = 'FAIL'
        }
        Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'dsregcmd' -Result $(if ($dsregResult.Success) { 'OK' } else { 'FAIL' }) -Detail "Status check"

        # ============================================================
        # STEP 6: Entra ID Lookup (read-only Graph)
        # ============================================================
        Write-Host ''
        Write-Centered '--- Step 6/11: Entra ID Lookup [DRY RUN] ---' 'Cyan'

        $entraDeviceId = $null

        if ($Global:CloudMode -eq 'Off') {
            Show-StepStatus '[Step 6/11]' 'Skipped (Cloud mode Off)' 'Yellow'
            $stepResults['Step 6 Entra'] = 'Skip'
        }
        else {
            Write-Centered 'Querying Entra for device (single check, no polling)...' 'DarkGray'
            try {
                $graphUri = "https://graph.microsoft.com/v1.0/devices?`$filter=displayName eq '$ComputerName' and operatingSystem eq 'Windows'&`$select=id,displayName,accountEnabled,registrationDateTime"
                $graphResult = Invoke-GraphApi -Method GET -Uri $graphUri
                $devices = $graphResult.value
                if ($devices -and $devices.Count -gt 0) {
                    $d = $devices[0]
                    $entraDeviceId = $d.id
                    Write-Centered "Entra: enabled=$($d.accountEnabled), registered=$($d.registrationDateTime)" 'Green'
                    $stepResults['Step 6 Entra'] = "OK (enabled=$($d.accountEnabled))"
                }
                else {
                    Write-Centered 'Entra: Device not found' 'Yellow'
                    $stepResults['Step 6 Entra'] = 'Warning (not found)'
                }
            }
            catch {
                Write-Centered "Graph FAILED: $($_.Exception.Message)" 'Red'
                $stepResults['Step 6 Entra'] = 'FAIL'
            }
            Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Entra' -Result $(if ($stepResults['Step 6 Entra'] -match '^OK') { 'OK' } else { 'FAIL' }) -Detail "Entra lookup"
        }

        # ============================================================
        # STEP 7: Registry Read (NOT delete)
        # ============================================================
        Write-Host ''
        Write-Centered '--- Step 7/11: Registry Read [DRY RUN] ---' 'Cyan'
        Write-Centered 'Listing enrollment keys (read-only, no delete)...' 'DarkGray'

        $regReadScript = @'
$p = 'HKLM:\SOFTWARE\Microsoft\Enrollments'
if (-not (Test-Path $p)) { Write-Output 'Enrollments key not found'; return }
$all = Get-ChildItem $p
$found = @()
foreach ($k in $all) {
    $valCount = $k.GetValueNames().Count
    if ($valCount -gt 5) { $found += "$($k.PSChildName):${valCount}vals" }
}
$totalKeys = @($all).Count
Write-Output "Total=$totalKeys Enrollment(>5vals)=$($found.Count) [$($found -join ', ')]"
'@
        $regResult = Invoke-SccmRunScript -Command $regReadScript -ComputerName $ComputerName -Description 'RegistryRead' -TimeoutSeconds 60 -WaitForResult
        if ($regResult.Success) {
            $regClean = Format-SccmOutput $regResult.Output
            Show-StepStatus '[Step 7/11]' "Registry: $regClean" 'Green'
            Write-Centered '(Real task would DELETE matching keys if Entra = Disabled)' 'DarkGray'
            $stepResults['Step 7 Registry'] = 'OK (read-only)'
        }
        else {
            Write-Centered "Registry FAILED: $($regResult.ErrorMessage)" 'Red'
            $stepResults['Step 7 Registry'] = 'FAIL'
        }
        Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Registry' -Result $(if ($regResult.Success) { 'OK' } else { 'FAIL' }) -Detail "Read-only"

        # ============================================================
        # STEP 8: Ping only (NOT reboot)
        # ============================================================
        Write-Host ''
        Write-Centered '--- Step 8/11: Ping Test [DRY RUN] ---' 'Cyan'
        Write-Centered 'Pinging PC (no reboot in dry run)...' 'DarkGray'

        $pingOk = Test-Connection -ComputerName $ComputerName -Count 2 -Quiet -ErrorAction SilentlyContinue
        if ($pingOk) {
            Show-StepStatus '[Step 8/11]' 'Ping: PC is online' 'Green'
            $stepResults['Step 8 Ping'] = 'OK'
        }
        else {
            Show-StepStatus '[Step 8/11]' 'Ping: PC NOT responding' 'Red'
            $stepResults['Step 8 Ping'] = 'FAIL'
        }
        Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Ping' -Result $(if ($pingOk) { 'OK' } else { 'FAIL' }) -Detail "Ping=$pingOk"

        # ============================================================
        # STEP 9: Verify Entra (read-only)
        # ============================================================
        Write-Host ''
        Write-Centered '--- Step 9/11: Verify Entra [DRY RUN] ---' 'Cyan'

        if ($Global:CloudMode -eq 'Off') {
            Show-StepStatus '[Step 9/11]' 'Skipped (Cloud mode Off)' 'Yellow'
            $stepResults['Step 9 Entra'] = 'Skip'
        }
        elseif (-not $entraDeviceId) {
            Show-StepStatus '[Step 9/11]' 'Skipped (no device from Step 6)' 'Yellow'
            $stepResults['Step 9 Entra'] = 'Skip'
        }
        else {
            try {
                $graphUri = "https://graph.microsoft.com/v1.0/devices?`$filter=displayName eq '$ComputerName' and operatingSystem eq 'Windows'&`$select=id,displayName,accountEnabled"
                $graphResult = Invoke-GraphApi -Method GET -Uri $graphUri
                $devices = $graphResult.value
                if ($devices -and $devices.Count -gt 0 -and $devices[0].accountEnabled -eq $true) {
                    Show-StepStatus '[Step 9/11]' 'Entra: registered and enabled' 'Green'
                    $stepResults['Step 9 Entra'] = 'OK'
                }
                else {
                    $status = if ($devices -and $devices.Count -gt 0) { "enabled=$($devices[0].accountEnabled)" } else { 'not found' }
                    Show-StepStatus '[Step 9/11]' "Entra: $status" 'Yellow'
                    $stepResults['Step 9 Entra'] = 'Warning'
                }
            }
            catch {
                Show-StepStatus '[Step 9/11]' "Graph FAILED: $($_.Exception.Message)" 'Red'
                $stepResults['Step 9 Entra'] = 'FAIL'
            }
            Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Entra Verify' -Result $(if ($stepResults['Step 9 Entra'] -eq 'OK') { 'OK' } else { 'FAIL' }) -Detail $stepResults['Step 9 Entra']
        }

        # ============================================================
        # STEP 10: Sync tests
        # ============================================================
        Write-Host ''
        Write-Centered '--- Step 10/11: Sync Tests [DRY RUN] ---' 'Cyan'

        # 10a: Intune syncDevice
        if ($Global:CloudMode -ne 'Off') {
            Write-Centered '10a: Checking Intune managed device...' 'DarkGray'
            try {
                $intuneUri = "https://graph.microsoft.com/v1.0/deviceManagement/managedDevices?`$filter=deviceName eq '$ComputerName'&`$select=id,deviceName,lastSyncDateTime"
                $intuneResult = Invoke-GraphApi -Method GET -Uri $intuneUri
                if ($intuneResult.value -and $intuneResult.value.Count -gt 0) {
                    $lastSync = $intuneResult.value[0].lastSyncDateTime
                    Write-Centered "10a: Intune device found (lastSync=$lastSync)" 'Green'
                }
                else {
                    Write-Centered '10a: Device not found in Intune' 'Yellow'
                }
            }
            catch {
                Write-Centered "10a: Intune FAILED: $($_.Exception.Message)" 'Yellow'
            }
        }
        else {
            Write-Centered '10a: Skipped (Cloud mode Off)' 'Yellow'
        }

        # 10b: MDM sync
        Write-Centered '10b: Triggering MDM sync (EnterpriseMgmt)...' 'DarkGray'
        $mdmScript = @'
Get-ScheduledTask -TaskPath '\Microsoft\Windows\EnterpriseMgmt\*' -ErrorAction SilentlyContinue | Start-ScheduledTask -ErrorAction SilentlyContinue
Write-Output 'OK'
'@
        $mdmResult = Invoke-SccmRunScript -Command $mdmScript -ComputerName $ComputerName -Description 'MDMSync' -TimeoutSeconds 45 -WaitForResult
        if ($mdmResult.Success) {
            Write-Centered '10b: MDM sync triggered' 'Green'
        }
        else {
            Write-Centered "10b: MDM sync FAILED: $($mdmResult.ErrorMessage)" 'Yellow'
        }

        # 10c: CM Machine Policy (single action, not all 10)
        Write-Centered '10c: CM Machine Policy retrieval...' 'DarkGray'
        $cmResult = Invoke-SccmRunScript -Command 'Invoke-WMIMethod -Namespace root\ccm -Class SMS_Client -Name TriggerSchedule -ArgumentList "{00000000-0000-0000-0000-000000000021}" | Out-Null; Write-Output "OK"' -ComputerName $ComputerName -Description 'CMPolicy' -TimeoutSeconds 45 -WaitForResult
        if ($cmResult.Success) {
            Write-Centered '10c: CM Policy triggered' 'Green'
        }
        else {
            Write-Centered "10c: CM Policy FAILED: $($cmResult.ErrorMessage)" 'Yellow'
        }

        # 10d: List CoMgmt baselines (read-only)
        Write-Centered '10d: Listing CoMgmt baselines (read-only)...' 'DarkGray'
        $blScript = @'
$results = @()
foreach ($bl in @('CoMgmtSettingsProd','CoMgmtSettingsPilotAutoEnroll')) {
    $ci = Get-WmiObject -Namespace root\ccm\dcm -Class SMS_DesiredConfiguration -Filter "DisplayName='$bl'" -ErrorAction SilentlyContinue
    $results += if ($ci) { "FOUND:$bl" } else { "MISSING:$bl" }
}
$results -join '|'
'@
        $blResult = Invoke-SccmRunScript -Command $blScript -ComputerName $ComputerName -Description 'CoMgmtList' -TimeoutSeconds 45 -WaitForResult
        if ($blResult.Success) {
            $blClean = (Format-SccmOutput $blResult.Output) -replace 'FOUND:', '' -replace 'MISSING:', 'Missing: ' -replace '\|', ', '
            Write-Centered "10d: Baselines: $blClean" 'Green'
        }
        else {
            Write-Centered "10d: Baselines FAILED: $($blResult.ErrorMessage)" 'Yellow'
        }

        $step10Ok = $mdmResult.Success -or $cmResult.Success
        Show-StepStatus '[Step 10/11]' $(if ($step10Ok) { 'Sync tests passed' } else { 'Some syncs failed' }) $(if ($step10Ok) { 'Green' } else { 'Yellow' })
        $stepResults['Step 10 Sync'] = if ($step10Ok) { 'OK' } else { 'Warning' }
        Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Sync' -Result $(if ($step10Ok) { 'OK' } else { 'FAIL' }) -Detail "MDM=$($mdmResult.Success) CM=$($cmResult.Success) BL=$($blResult.Success)"

        # ============================================================
        # STEP 11: Final
        # ============================================================
        Write-Host ''
        Write-Centered '--- Step 11/11: Final Check [DRY RUN] ---' 'Cyan'
        Show-StepStatus '[Step 11/11]' 'All pipeline tests complete' 'Green'
        $stepResults['Step 11 Final'] = 'OK'

        # ============================================================
        # SUMMARY
        # ============================================================
        Write-Host ''
        Write-Host ''
        $summaryBorder = '=' * 55
        Write-Centered $summaryBorder 'DarkGray'
        Write-Centered "Test Fix Ded Computer [DRY RUN] - $ComputerName" 'White'
        Write-Centered $summaryBorder 'DarkGray'

        $okCount = 0; $failCount = 0
        foreach ($entry in $stepResults.GetEnumerator()) {
            $icon = switch -Wildcard ($entry.Value) {
                'OK*'      { '[OK]' }
                'Skip*'    { '[--]' }
                'Warning*' { '[!!]' }
                'FAIL*'    { '[XX]' }
                default    { '[??]' }
            }
            $color = switch -Wildcard ($entry.Value) {
                'OK*'      { 'Green' }
                'Skip*'    { 'DarkGray' }
                'Warning*' { 'Yellow' }
                'FAIL*'    { 'Red' }
                default    { 'Gray' }
            }
            Write-Centered "$icon  $($entry.Key): $($entry.Value)" $color
            if ($entry.Value -match '^OK') { $okCount++ }
            if ($entry.Value -match '^FAIL') { $failCount++ }
        }

        Write-Centered $summaryBorder 'DarkGray'
        Write-Host ''
        $total = $stepResults.Count
        Write-Centered "Pipeline: $okCount/$total passed, $failCount failed" $(if ($failCount -eq 0) { 'Green' } else { 'Yellow' })
        if ($failCount -eq 0) {
            Write-Centered 'All systems reachable - Fix Ded Computer should work!' 'Green'
        }
        else {
            Write-Centered 'Some systems failed - check logs before running real task.' 'Yellow'
        }

        Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Summary' -Result 'OK' -Detail "Passed=$okCount Failed=$failCount Total=$total"

        Write-Host ''
        Write-Host (' ' * $padPrompt + $searchAgainPrompt) -ForegroundColor Gray -NoNewline
        $key = Read-KeyIncludeKeyDown; Write-Host ''
        if ($key.Key -eq 'Escape') { return }
        if (Test-KeyIsAffirmativeOrEnter -KeyInfo $key) { $searchAgain = $true } else { return }

        } # end try
        catch {
            $errMsg = $_.Exception.Message
            Write-AdminTaskLog -Task $taskName -ComputerName $(if ($ComputerName) { $ComputerName } else { 'N/A' }) -Target 'Task' -Result 'FAIL' -Detail $errMsg
            Write-Host ''
            $shortErr = if ($errMsg.Length -gt 120) { $errMsg.Substring(0, 120) + '...' } else { $errMsg }
            Write-Centered 'An error occurred. Details have been logged.' 'Red'
            Write-Centered $shortErr 'DarkRed'
            Write-Host ''
            Write-Centered 'Retry this task (Y) or return to menu (N)?' 'Cyan'
            $key = Read-KeyNoEcho
            $ch = Get-KeySelectionChar -KeyInfo $key
            if ($ch -eq 'Y') { $searchAgain = $true }
            Write-Host ''
        }

    } # end while searchAgain
    } # end try
    finally {
        Restore-QuickEdit
    }
}
