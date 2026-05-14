<#
    Add Cloud Groups
    Resolve a user by employee ID or full name, then add the standard Entra groups.
    Optional prompt adds the ECIX-specific group too.
#>

function Get-CloudGroupTargetRecord {
    param(
        [string]$Query,
        $Config,
        [System.Management.Automation.PSCredential]$Credential
    )

    $width = Get-ConsoleWidth
    $queryContext = Get-BabylonQueryContext -Query $Query

    Write-ProgressLine 'Searching AD user...'
    try {
        $candidates = @(Search-BabylonUsers -Query $Query -Config $Config -Credential $Credential)
    }
    catch {
        Write-ProgressLine -Clear
        Write-Centered ("AD search failed: {0}" -f $_.Exception.Message) 'Red'
        return $null
    }
    Write-ProgressLine -Clear

    $results = foreach ($candidate in $candidates) {
        $record = Get-BabylonUserRecord -User $candidate
        $score = Get-BabylonUserScore -Record $record -QueryContext $queryContext
        if ($score -gt 0) {
            [pscustomobject]@{
                Score  = $score
                Record = $record
            }
        }
    }

    $results = @(
        $results |
            Sort-Object `
                @{ Expression = 'Score'; Descending = $true }, `
                @{ Expression = { if (Test-BabylonPreferredAccount -Record $_.Record) { 0 } else { 1 } }; Ascending = $true }, `
                @{ Expression = { $_.Record.EnglishName } }
    )

    if ($results.Count -eq 0) {
        Write-Centered 'No matching users found in AD.' 'Yellow'
        return [pscustomobject]@{
            Cancelled = $false
            Record    = $null
        }
    }

    if ($results.Count -eq 1) {
        return [pscustomobject]@{
            Cancelled = $false
            Record    = $results[0].Record
        }
    }

    Write-Centered 'Multiple users found. Select one:' 'Cyan'
    Write-Centered ('=' * 72) 'DarkGray'
    for ($i = 0; $i -lt $results.Count; $i++) {
        $record = $results[$i].Record
        $mailDisplay = if ($record.Mail) { $record.Mail } else { 'No mail' }
        $line = "{0}. {1} | {2} | {3}" -f ($i + 1), $record.EnglishName, $record.EmployeeId, $mailDisplay
        $lineColor = if (Test-BabylonPreferredAccount -Record $record) { 'Green' } else { 'White' }
        Write-Centered $line $lineColor
    }
    Write-Centered ('=' * 72) 'DarkGray'

    do {
        $selection = Read-BabylonNumberSelection -Width $width -Maximum $results.Count
        if ($null -eq $selection) {
            return [pscustomobject]@{
                Cancelled = $true
                Record    = $null
            }
        }
        if ($selection -ge 1 -and $selection -le $results.Count) {
            return [pscustomobject]@{
                Cancelled = $false
                Record    = $results[$selection - 1].Record
            }
        }

        Write-Centered 'Invalid selection.' 'Yellow'
    } while ($true)
}

function Invoke-AddCloudGroups {
    $taskName = 'Add Cloud Groups'
    $config = Get-AdminConfig
    if (-not $config) {
        Write-Host 'Config not found. Run first-time setup from the main menu.' -ForegroundColor Red
        Write-AdminTaskLog -Task $taskName -ComputerName 'N/A' -Target 'Config' -Result 'FAIL' -Detail 'Config missing'
        Wait-KeyEnter
        return
    }

    if ($Global:CloudMode -eq 'Off' -or -not $Global:CloudState.CloudOk) {
        Write-Centered 'Cloud is off or not connected. Connect via [R] Reconnect and ensure Graph is signed in.' 'Yellow'
        Write-AdminTaskLog -Task $taskName -ComputerName 'N/A' -Target 'Cloud' -Result 'FAIL' -Detail 'Cloud unavailable'
        Wait-KeyEnter
        return
    }

    if (-not (Get-Command 'Search-BabylonUsers' -ErrorAction SilentlyContinue)) {
        $babylonScript = Join-Path $PSScriptRoot 'Babylon.ps1'
        if (Test-Path -LiteralPath $babylonScript) {
            . $babylonScript
        }
    }

    if (-not (Get-Command 'Get-AEEntraUserByMailOrDisplayName' -ErrorAction SilentlyContinue)) {
        $autopilotScript = Join-Path $PSScriptRoot 'Autopilot-Enrollment.ps1'
        if (Test-Path -LiteralPath $autopilotScript) {
            . $autopilotScript
        }
    }

    if (-not (Get-Command 'Search-BabylonUsers' -ErrorAction SilentlyContinue) -or -not (Get-Command 'Get-AEEntraUserByMailOrDisplayName' -ErrorAction SilentlyContinue)) {
        Write-Centered 'Required helper functions could not be loaded.' 'Red'
        Write-AdminTaskLog -Task $taskName -ComputerName 'N/A' -Target 'LoadHelpers' -Result 'FAIL' -Detail 'Babylon or Autopilot helper missing'
        Wait-KeyEnter
        return
    }

    $credential = if (-not $script:RunningAsConfigAdmin) { Get-AdminCredential } else { $null }
    $searchAgain = $true

    function Write-AddCloudGroupsEnd {
        param(
            [string]$ComputerName = 'N/A',
            [string]$Result = 'OK',
            [string]$Detail = ''
        )

        Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'End' -Result $Result -Detail $Detail
    }

    while ($searchAgain) {
        $searchAgain = $false
        $width = Get-ConsoleWidth

        Show-TaskScreen -Title 'Add Cloud Groups' -Description 'Add standard Entra groups to a user, with optional ECIX membership.'
        Write-Host ''

        $queryPrompt = 'Employee ID or Full Name: '
        $padQuery = [Math]::Max(0, [int](($width - $queryPrompt.Length - 10) / 2))
        Write-Host (' ' * $padQuery + $queryPrompt) -ForegroundColor Cyan -NoNewline
        $query = Read-LineWithEscape
        if ($null -eq $query) { return }

        $query = $query.Trim()
        if ([string]::IsNullOrWhiteSpace($query)) {
            Write-Centered 'Employee ID or full name cannot be empty.' 'Yellow'
            Write-Host ''
            if (Read-BabylonSearchAgain -Width $width) { $searchAgain = $true }
            continue
        }

        $normalizedQuery = Get-BabylonNormalizedText -Text $query
        $digitQuery = Get-BabylonDigitsOnly -Text $query
        if ($normalizedQuery.Length -lt 2 -and $digitQuery.Length -lt 3) {
            Write-Centered 'Enter at least 2 letters or 3 digits.' 'Yellow'
            Write-Host ''
            if (Read-BabylonSearchAgain -Width $width) { $searchAgain = $true }
            continue
        }

        Write-AdminTaskLog -Task $taskName -ComputerName 'N/A' -Target 'Start' -Result 'OK' -Detail ("Query={0}" -f $query)

        $selectionResult = Get-CloudGroupTargetRecord -Query $query -Config $config -Credential $credential
        $selectedRecord = if ($selectionResult) { $selectionResult.Record } else { $null }
        if (-not $selectedRecord) {
            if ($selectionResult -and $selectionResult.Cancelled) {
                Write-AddCloudGroupsEnd -Result 'Skip' -Detail 'AD user selection cancelled'
                return
            }
            Write-AdminTaskLog -Task $taskName -ComputerName 'N/A' -Target 'AD User' -Result 'FAIL' -Detail ("No matching user for query '{0}'" -f $query)
            Write-AddCloudGroupsEnd -Result 'FAIL' -Detail ("No matching AD user for query '{0}'" -f $query)
            Write-Host ''
            if (Read-BabylonSearchAgain -Width $width) { $searchAgain = $true }
            continue
        }

        Write-AdminTaskLog -Task $taskName -ComputerName $selectedRecord.EmployeeId -Target 'AD User' -Result 'OK' -Detail ("Selected {0}" -f $selectedRecord.EnglishName)

        Show-TaskScreen -Title 'Add Cloud Groups' -Description 'Add standard Entra groups to a user, with optional ECIX membership.'
        Write-Host ''
        Write-Centered ("---  User: {0}  ---" -f $selectedRecord.EnglishName) 'Cyan'
        Write-Centered ('=' * 72) 'DarkGray'
        Write-Centered ("Employee ID: {0}" -f $selectedRecord.EmployeeId) 'Green'
        if (-not [string]::IsNullOrWhiteSpace($selectedRecord.Mail)) {
            Write-Centered ("Mail: {0}" -f $selectedRecord.Mail) 'Green'
        }
        Write-Host ''

        Write-ProgressLine 'Searching Entra user...'
        $entraLookup = $null
        try {
            $entraLookup = Get-AEEntraUserByMailOrDisplayName -Mail $selectedRecord.Mail -DisplayName $selectedRecord.EnglishName -SelectionWidth $width -SelectionPrompt 'Select the correct Entra user for cloud group assignment:'
        }
        catch {
            Write-ProgressLine -Clear
            Write-Centered ("Entra lookup failed: {0}" -f $_.Exception.Message) 'Red'
            Write-AdminTaskLog -Task $taskName -ComputerName $selectedRecord.EmployeeId -Target 'Entra User' -Result 'FAIL' -Detail $_.Exception.Message
        }
        Write-ProgressLine -Clear

        if ($entraLookup -and $entraLookup.Cancelled) {
            Write-Centered 'Entra user selection cancelled.' 'Yellow'
            Write-AdminTaskLog -Task $taskName -ComputerName $selectedRecord.EmployeeId -Target 'Entra User' -Result 'Skip' -Detail 'Operator cancelled Entra user selection'
            Write-AddCloudGroupsEnd -ComputerName $selectedRecord.EmployeeId -Result 'Skip' -Detail 'Entra user selection cancelled'
            return
        }

        $entraUser = if ($entraLookup) { $entraLookup.User } else { $null }

        if (-not $entraUser) {
            $detail = if ($script:LastEntraLookupError) { $script:LastEntraLookupError } else { 'User not found in Entra' }
            Write-Centered 'Could not find this user in Entra.' 'Yellow'
            Write-AdminTaskLog -Task $taskName -ComputerName $selectedRecord.EmployeeId -Target 'Entra User' -Result 'FAIL' -Detail $detail
            Write-AddCloudGroupsEnd -ComputerName $selectedRecord.EmployeeId -Result 'FAIL' -Detail $detail
            Write-Host ''
            if (Read-BabylonSearchAgain -Width $width) { $searchAgain = $true }
            continue
        }

        Write-AdminTaskLog -Task $taskName -ComputerName $selectedRecord.EmployeeId -Target 'Entra User' -Result 'OK' -Detail ("Id={0}; UPN={1}" -f $entraUser.Id, $entraUser.UserPrincipalName)
        Write-Centered ("Entra UPN: {0}" -f $entraUser.UserPrincipalName) 'Green'
        Write-Host ''

        $confirmPrompt = 'Use this Entra user? (Y = continue, N = search again, Escape = menu): '
        $padConfirm = [Math]::Max(0, [int](($width - $confirmPrompt.Length) / 2))
        Write-Host (' ' * $padConfirm + $confirmPrompt) -ForegroundColor Cyan -NoNewline
        do {
            $confirmKey = Read-KeyIncludeKeyDown
            $confirmChar = Get-KeySelectionChar -KeyInfo $confirmKey
            if ($confirmKey.Key -eq 'Escape') {
                Write-Host ''
                Write-AdminTaskLog -Task $taskName -ComputerName $selectedRecord.EmployeeId -Target 'Entra Confirm' -Result 'Skip' -Detail 'Operator returned to menu after reviewing Entra user'
                Write-AddCloudGroupsEnd -ComputerName $selectedRecord.EmployeeId -Result 'Skip' -Detail 'Operator exited after reviewing Entra user'
                return
            }
            if ($confirmChar -eq 'N') {
                Write-Host 'N'
                Write-AdminTaskLog -Task $taskName -ComputerName $selectedRecord.EmployeeId -Target 'Entra Confirm' -Result 'Skip' -Detail 'Operator chose search again after reviewing Entra user'
                Write-AddCloudGroupsEnd -ComputerName $selectedRecord.EmployeeId -Result 'Skip' -Detail 'Operator restarted search after reviewing Entra user'
                $searchAgain = $true
                continue 2
            }
            if ($confirmChar -eq 'Y') {
                Write-Host 'Y'
                break
            }
        } while ($true)

        $ecixPrompt = 'Is this user ECIX? (Y / N, Escape = menu): '
        $padEcix = [Math]::Max(0, [int](($width - $ecixPrompt.Length) / 2))
        $isEcix = $false
        do {
            Write-Host (' ' * $padEcix + $ecixPrompt) -ForegroundColor Cyan -NoNewline
            $ecixKey = Read-KeyIncludeKeyDown
            $ecixChar = Get-KeySelectionChar -KeyInfo $ecixKey
            if ($ecixKey.Key -eq 'Escape') {
                Write-Host ''
                Write-AdminTaskLog -Task $taskName -ComputerName $selectedRecord.EmployeeId -Target 'ECIX' -Result 'Skip' -Detail 'Operator returned to menu at ECIX prompt'
                Write-AddCloudGroupsEnd -ComputerName $selectedRecord.EmployeeId -Result 'Skip' -Detail 'Operator exited at ECIX prompt'
                return
            }
            if ($ecixChar -eq 'Y') {
                Write-Host 'Y'
                $isEcix = $true
                break
            }
            if ($ecixChar -eq 'N') {
                Write-Host 'N'
                break
            }
        } while ($true)

        $groupsToAdd = @('ADDSUsers', 'IT-Enrollment-Team')
        if ($isEcix) {
            $groupsToAdd += 'E-CIX-All'
        }

        Write-AdminTaskLog -Task $taskName -ComputerName $selectedRecord.EmployeeId -Target 'ECIX' -Result 'OK' -Detail ("Response={0}" -f $(if ($isEcix) { 'Yes' } else { 'No' }))
        Write-Host ''
        Write-Centered ("Groups to add: {0}" -f ($groupsToAdd -join ', ')) 'DarkGray'
        Write-Host ''

        $groupStatus = @()
        foreach ($groupName in $groupsToAdd) {
            Write-ProgressLine ("Adding {0}..." -f $groupName)
            $status = Add-AEUserToGroupAndVerify -UserId $entraUser.Id -GroupDisplayName $groupName -Serial $selectedRecord.EmployeeId -TaskName $taskName
            Write-ProgressLine -Clear
            if ($status) {
                $groupStatus += $status
                switch ($status.Status) {
                    'Added' { Write-Centered ("{0}: added." -f $groupName) 'Green' }
                    'AlreadyMember' { Write-Centered ("{0}: already a member." -f $groupName) 'Yellow' }
                    default { Write-Centered ("{0}: failed." -f $groupName) 'Red' }
                }
            }
            else {
                Write-Centered ("{0}: failed." -f $groupName) 'Red'
            }
        }

        $added = @($groupStatus | Where-Object { $_.Status -eq 'Added' } | ForEach-Object { $_.Group })
        $already = @($groupStatus | Where-Object { $_.Status -eq 'AlreadyMember' } | ForEach-Object { $_.Group })
        $failed = @($groupStatus | Where-Object { $_.Status -eq 'Fail' } | ForEach-Object { $_.Group })

        $summaryParts = @()
        if ($added.Count -gt 0) { $summaryParts += ('Added: ' + ($added -join ', ')) }
        if ($already.Count -gt 0) { $summaryParts += ('Already member: ' + ($already -join ', ')) }
        if ($failed.Count -gt 0) { $summaryParts += ('Failed: ' + ($failed -join ', ')) }
        if ($summaryParts.Count -eq 0) { $summaryParts += 'No groups processed' }
        $summary = $summaryParts -join '; '

        Write-Host ''
        Write-Centered ('=' * 72) 'DarkGray'
        Write-Centered $summary $(if ($failed.Count -gt 0) { 'Yellow' } else { 'Green' })
        Write-AddCloudGroupsEnd -ComputerName $selectedRecord.EmployeeId -Result $(if ($failed.Count -gt 0) { 'FAIL' } else { 'OK' }) -Detail $summary

        Write-Host ''
        if (Read-BabylonSearchAgain -Width $width) { $searchAgain = $true }
    }
}
