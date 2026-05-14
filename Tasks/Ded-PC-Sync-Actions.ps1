<#
    Run Ded Sync Actions
    Triggers all major Configuration Manager client actions plus the
    CoMgmtSettingsProd and CoMgmtSettingsPilotAutoEnroll baseline evaluations.
    Best-effort verification is returned from the target when possible.
#>

function Invoke-DedPCSyncActions {
    $taskName = 'Run Ded Sync Actions'
    $config = Get-AdminConfig
    if (-not $config) {
        Write-Host 'Config not found. Run first-time setup from the main menu.' -ForegroundColor Red
        Write-AdminTaskLog -Task $taskName -ComputerName 'N/A' -Target 'Config' -Result 'FAIL' -Detail 'Config missing'
        Wait-KeyEnter
        return
    }

    $credential = if (-not $script:RunningAsConfigAdmin) { Get-AdminCredential } else { $null }
    $searchAgain = $true

    function Format-ResultLine {
        param(
            [string]$Label,
            [string]$Status,
            [string]$Color = 'Green'
        )
        Write-Centered ("{0}: {1}" -f $Label, $Status) $Color
    }

    while ($searchAgain) {
        $searchAgain = $false
        $width = Get-ConsoleWidth
        $searchAgainPrompt = 'Search again? (Y / Enter) || Escape = menu '

        Show-TaskScreen -Title 'Run Ded Sync Actions' -Description 'Run CM Actions and Co-management baseline evaluations on a Ded PC.'
        Write-Host ''

        $computerPrompt = 'Computer Name: '
        $padComputer = [Math]::Max(0, [int](($width - $computerPrompt.Length - 10) / 2))
        Write-Host (' ' * $padComputer + $computerPrompt) -ForegroundColor Cyan -NoNewline
        $inputName = Read-LineWithEscape
        if ($null -eq $inputName) { return }

        $ComputerName = ($inputName -split '\.')[0].Trim()
        if ([string]::IsNullOrWhiteSpace($ComputerName)) {
            Write-Centered 'Computer name cannot be empty.' 'Yellow'
            Write-AdminTaskLog -Task $taskName -ComputerName 'N/A' -Target 'Input' -Result 'FAIL' -Detail 'Empty computer name'
            Write-Host ''
            $padPrompt = [Math]::Max(0, [int](($width - $searchAgainPrompt.Length) / 2))
            Write-Host (' ' * $padPrompt + $searchAgainPrompt) -ForegroundColor Gray -NoNewline
            $searchKey = Read-KeyIncludeKeyDown
            Write-Host ''
            if ($searchKey.Key -eq 'Escape') { return }
            if (Test-KeyIsAffirmativeOrEnter -KeyInfo $searchKey) { $searchAgain = $true }
            continue
        }

        Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Start' -Result 'OK' -Detail 'Task started'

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

        Write-Host ''
        Write-Centered ("---  Ded Sync Actions: {0}  ---" -f $ComputerName) 'Cyan'
        Write-Centered ('=' * 56) 'DarkGray'
        Write-Host ''

        $remoteScript = @'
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
if ([string]::IsNullOrWhiteSpace($raw)) {
    $raw = 'gpupdate /force completed with no output'
}
[pscustomobject]@{
    Status = if ($LASTEXITCODE -eq 0) { 'OK' } else { 'FAIL' }
    RestartRequired = [bool]($raw -match '(?i)restart' -or $raw -match '(?i)logoff')
    Detail = $raw
} | ConvertTo-Json -Compress
'@

        Disable-QuickEdit
        $runResult = $null
        $gpupdateResult = $null
        $remoteData = $null
        $gpupdateData = $null
        try {
            Write-ProgressLine 'Running Configuration Manager actions and co-management baselines...' 'DarkGray'
            $runResult = Invoke-SccmRunScript -Command $remoteScript -ComputerName $ComputerName -Description 'DedSyncActions' -WaitForResult -TimeoutSeconds 180
        }
        finally {
            Write-ProgressLine -Clear
            Restore-QuickEdit
        }

        if (-not $runResult.Success) {
            $detail = if ($runResult.ErrorMessage) { [string]$runResult.ErrorMessage } elseif ($runResult.TimedOut) { 'SCCM command timed out' } else { 'SCCM command failed' }
            Write-Centered "Sync actions failed: $detail" 'Red'
            Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'SCCM' -Result 'FAIL' -Detail $detail
            Write-Host ''
            $padPrompt = [Math]::Max(0, [int](($width - $searchAgainPrompt.Length) / 2))
            Write-Host (' ' * $padPrompt + $searchAgainPrompt) -ForegroundColor Gray -NoNewline
            $searchKey = Read-KeyIncludeKeyDown
            Write-Host ''
            if ($searchKey.Key -eq 'Escape') { return }
            if (Test-KeyIsAffirmativeOrEnter -KeyInfo $searchKey) { $searchAgain = $true }
            continue
        }

        try {
            $remoteData = ConvertFrom-SccmJsonOutput -Raw ([string]$runResult.Output)
        }
        catch {
            Write-Centered 'Received unreadable output from SCCM.' 'Red'
            Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'SCCM' -Result 'FAIL' -Detail ([string]$runResult.Output)
            Write-Host ''
            $padPrompt = [Math]::Max(0, [int](($width - $searchAgainPrompt.Length) / 2))
            Write-Host (' ' * $padPrompt + $searchAgainPrompt) -ForegroundColor Gray -NoNewline
            $searchKey = Read-KeyIncludeKeyDown
            Write-Host ''
            if ($searchKey.Key -eq 'Escape') { return }
            if (Test-KeyIsAffirmativeOrEnter -KeyInfo $searchKey) { $searchAgain = $true }
            continue
        }

        Disable-QuickEdit
        try {
            Write-ProgressLine 'Running gpupdate /force...' 'DarkGray'
            $gpupdateResult = Invoke-SccmRunScript -Command $gpupdateScript -ComputerName $ComputerName -Description 'DedSyncGPUpdate' -WaitForResult -TimeoutSeconds 900
        }
        finally {
            Write-ProgressLine -Clear
            Restore-QuickEdit
        }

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
        elseif ($gpupdateResult -and $gpupdateResult.ErrorMessage) {
            $gpupdateData = [pscustomobject]@{
                Status = 'FAIL'
                RestartRequired = $false
                Detail = [string]$gpupdateResult.ErrorMessage
            }
        }
        else {
            $gpupdateData = [pscustomobject]@{
                Status = 'FAIL'
                RestartRequired = $false
                Detail = 'gpupdate /force failed'
            }
        }

        Write-Centered '--- CM Actions ---' 'Cyan'
        foreach ($entry in @($remoteData.CMActions)) {
            $color = if ($entry.Status -eq 'OK') { 'Green' } else { 'Yellow' }
            Format-ResultLine -Label $entry.Name -Status $entry.Status -Color $color
        }

        Write-Host ''
        Write-Centered '--- Co-management Baselines ---' 'Cyan'
        foreach ($entry in @($remoteData.CoMgmtBaselines)) {
            $color = switch ($entry.Status) {
                'OK'   { 'Green' }
                'FAIL' { 'Red' }
                default { 'Yellow' }
            }
            Format-ResultLine -Label $entry.Name -Status $entry.Status -Color $color
        }

        Write-Host ''
        Write-Centered '--- Group Policy Update ---' 'Cyan'
        $gpColor = switch ($gpupdateData.Status) {
            'OK'   { 'Green' }
            'FAIL' { 'Red' }
            default { 'Yellow' }
        }
        Format-ResultLine -Label 'gpupdate /force' -Status $gpupdateData.Status -Color $gpColor
        if ($gpupdateData.RestartRequired) {
            Write-Centered 'gpupdate reported that a restart or logoff is needed. The task declined it and did not reboot the PC.' 'Yellow'
        }
        elseif ($gpupdateData.Status -eq 'OK') {
            Write-Centered 'gpupdate did not report a restart requirement.' 'DarkGray'
        }
        else {
            Write-Centered ("gpupdate detail: {0}" -f $gpupdateData.Detail) 'Yellow'
        }

        Write-Host ''
        $summary = $remoteData.Summary
        $overallOk = (($summary.CMActionsTriggered -gt 0) -or ($summary.BaselinesTriggered -gt 0))
        $overallColor = if ($overallOk) { 'Green' } else { 'Yellow' }
        Write-Centered ("CM triggered: {0} | CM failed: {1}" -f $summary.CMActionsTriggered, $summary.CMActionsFailed) $overallColor
        Write-Centered ("Baselines triggered: {0} | skipped: {1} | failed: {2}" -f $summary.BaselinesTriggered, $summary.BaselinesSkipped, $summary.BaselinesFailed) $overallColor
        Write-Centered ("gpupdate: {0}" -f $gpupdateData.Status) $gpColor
        Write-Centered 'Verification is best-effort: CM action trigger calls can be confirmed, but full completion is not always observable immediately.' 'DarkGray'

        $logDetail = "CMTriggered=$($summary.CMActionsTriggered) CMFailed=$($summary.CMActionsFailed) BaselinesTriggered=$($summary.BaselinesTriggered) BaselinesSkipped=$($summary.BaselinesSkipped) BaselinesFailed=$($summary.BaselinesFailed) GpUpdate=$($gpupdateData.Status) RestartRequired=$($gpupdateData.RestartRequired)"
        Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Sync Actions' -Result $(if ($overallOk) { 'OK' } else { 'FAIL' }) -Detail $logDetail
        Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'GpUpdate' -Result $gpupdateData.Status -Detail ("RestartRequired={0} | {1}" -f $gpupdateData.RestartRequired, $gpupdateData.Detail)
        Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'End' -Result $(if ($overallOk) { 'OK' } else { 'FAIL' }) -Detail $logDetail

        Write-Host ''
        $padPrompt = [Math]::Max(0, [int](($width - $searchAgainPrompt.Length) / 2))
        Write-Host (' ' * $padPrompt + $searchAgainPrompt) -ForegroundColor Gray -NoNewline
        $searchKey = Read-KeyIncludeKeyDown
        Write-Host ''
        if ($searchKey.Key -eq 'Escape') { return }
        if (Test-KeyIsAffirmativeOrEnter -KeyInfo $searchKey) { $searchAgain = $true }
    }
}
