<#
    New User Setup - Fix onboarding groups by applying standard configs.
    AD only. Uses Get-AdminConfig, Get-AdminCredential, Show-TaskScreen from main.ps1.
#>

function Invoke-NewUserSetup {
    $config = Get-AdminConfig
    $credential = if (-not $script:RunningAsConfigAdmin) { Get-AdminCredential } else { $null }

    if (-not $config) {
        Write-Host 'Config not found. Run first-time setup from the main menu.' -ForegroundColor Red
        Wait-KeyEnter
        return
    }

    $lineLen = 52

    # Configure the standard groups here
    $groupsToAdd = @(
        'AzureOffice365',
        'AzureSyncUsers',
        'EOUsers',
        'SASE Users'
    )
    $groupsToRemove = @(
        'AzureOffice365F3',
        'EOUsersF3'
    )

    $searchAgain = $true
    while ($searchAgain) {
        $searchAgain = $false
        $width = Get-ConsoleWidth
        Show-TaskScreen -Title 'New User Setup' -Description 'Apply standard groups for a new user (add required, remove onboarding groups).'

        Write-Centered "Groups to ADD: $($groupsToAdd -join ', ')" 'DarkGray'
        Write-Centered "Groups to REMOVE: $($groupsToRemove -join ', ')" 'DarkGray'
        Write-Host ''

        # --- Employee ID ---
        $promptText = 'Employee ID (e.g. E123456 or TC12345): '
        $padPrompt = [Math]::Max(0, [int](($width - $promptText.Length - 10) / 2))
        Write-Host (' ' * $padPrompt + $promptText) -ForegroundColor Cyan -NoNewline
        $empInput = Read-LineWithEscape
        if ($null -eq $empInput) { return }
        $empInput = $empInput.Trim()
        if ([string]::IsNullOrWhiteSpace($empInput)) {
            Write-Centered 'Employee ID cannot be empty.' 'Yellow'
            if (Read-BabylonSearchAgain -Width $width) { $searchAgain = $true }
            continue
        }
        $empId = $empInput.ToUpperInvariant()

        Write-AdminTaskLog -Task 'New User Setup' -ComputerName $empId -Target 'Start' -Result 'OK' -Detail "EmployeeId=$empId"

        # --- Resolve user(s) in AD ---
        $userParams = @{ Server = $config.Domain; Properties = @('GivenName', 'Surname', 'DisplayName', 'Name'); ErrorAction = 'SilentlyContinue' }
        if ($credential) { $userParams['Credential'] = $credential }
        $safeEmpId = $empId -replace "'", "''"
        $users = @(Get-ADUser -Filter "samAccountName -like '$safeEmpId*'" @userParams)

        if ($users.Count -eq 0) {
            Write-AdminTaskLog -Task 'New User Setup' -ComputerName $empId -Target 'AD' -Result 'Skip' -Detail 'User not found'
            Write-Centered 'User not found.' 'Yellow'
            if (Read-BabylonSearchAgain -Width $width) { $searchAgain = $true }
            continue
        }

        $user = $null
        if ($users.Count -eq 1) {
            $user = $users[0]
        }
        else {
            Write-Host ''
            Write-Centered 'Multiple users found. Select one:' 'Cyan'
            Write-Centered ('=' * $lineLen) 'DarkGray'
            for ($i = 0; $i -lt $users.Count; $i++) {
                $u = $users[$i]
                $listDisplayInfo = Resolve-UserDisplayInfo -User $u -Config $config -Credential $credential
                $listDisplayName = if ($listDisplayInfo) { $listDisplayInfo.DisplayName } else { $u.Name }
                $line = "{0}. {1} ({2})" -f ($i + 1), $u.samAccountName, $listDisplayName
                Write-Centered $line 'White'
            }
            Write-Centered ('=' * $lineLen) 'DarkGray'
            if ($users.Count -le 9) {
                $choicePrompt = "Press 1-$($users.Count) to select (Escape = menu): "
                $padChoice = [Math]::Max(0, [int](($width - $choicePrompt.Length) / 2))
                Write-Host (' ' * $padChoice + $choicePrompt) -ForegroundColor Cyan -NoNewline
                do {
                    $key = Read-KeyNoEcho
                    $ch = Get-KeySelectionChar -KeyInfo $key
                    if ($key.Key -eq 'Escape') { Write-Host ''; return }
                    $choiceNum = 0
                    if ([int]::TryParse($ch, [ref]$choiceNum) -and $choiceNum -ge 1 -and $choiceNum -le $users.Count) {
                        Write-Host $ch
                        $user = $users[$choiceNum - 1]
                        break
                    }
                } while ($true)
            }
            else {
                do {
                    $choicePrompt = "Enter number (1-$($users.Count)): "
                    $padChoice = [Math]::Max(0, [int](($width - $choicePrompt.Length) / 2))
                    Write-Host (' ' * $padChoice + $choicePrompt) -ForegroundColor Cyan -NoNewline
                    $choiceText = Read-LineWithEscape
                    if ($null -eq $choiceText) { Write-Host ''; return }
                    Write-Host ''
                    $choiceNum = 0
                    if ([int]::TryParse($choiceText.Trim(), [ref]$choiceNum) -and $choiceNum -ge 1 -and $choiceNum -le $users.Count) {
                        $user = $users[$choiceNum - 1]
                        break
                    }
                    Write-Centered 'Invalid selection.' 'Red'
                } while ($true)
            }
            Write-AdminTaskLog -Task 'New User Setup' -ComputerName $empId -Target 'AD' -Result 'OK' -Detail "User selected $($user.samAccountName) from $($users.Count) matches"
        }

        Write-Host ''
        $selectedUserInfo = Resolve-UserDisplayInfo -User $user -Config $config -Credential $credential
        $selectedDisplayName = if ($selectedUserInfo) { $selectedUserInfo.DisplayName } else { $user.Name }
        $headerLine = "---  Setup for {0} ({1})  ---" -f $user.samAccountName, $selectedDisplayName
        $lineLen = [Math]::Max($lineLen, $headerLine.Length)
        Write-Centered $headerLine 'Cyan'
        Write-Centered ('=' * $lineLen) 'DarkGray'

        Write-Host ''
        Write-Centered "Will ADD:    $($groupsToAdd -join ', ')" 'Green'
        Write-Centered "Will REMOVE: $($groupsToRemove -join ', ')" 'Yellow'
        Write-Host ''

        # --- Confirm before applying ---
        $confirmPrompt = 'Apply these changes? (Y = yes, N / Escape = cancel) '
        $padConfirm = [Math]::Max(0, [int](($width - $confirmPrompt.Length) / 2))
        Write-Host (' ' * $padConfirm + $confirmPrompt) -ForegroundColor Cyan -NoNewline
        $confirmed = $false
        do {
            $key = Read-KeyIncludeKeyDown
            $ch = Get-KeySelectionChar -KeyInfo $key
            if ($key.Key -eq 'Escape' -or $ch -eq 'N') { Write-Host 'N'; break }
            if (Test-KeyIsAffirmativeOrEnter -KeyInfo $key) { Write-Host 'Y'; $confirmed = $true; break }
        } while ($true)
        Write-Host ''

        if (-not $confirmed) {
            Write-AdminTaskLog -Task 'New User Setup' -ComputerName $empId -Target 'Confirm' -Result 'Skip' -Detail 'Cancelled by user'
            Write-Centered 'Cancelled.' 'DarkGray'
            Write-Host ''
            if (Read-BabylonSearchAgain -Width $width) { $searchAgain = $true }
            continue
        }

        $groupParamsBase = @{ Server = $config.Domain; ErrorAction = 'Stop' }
        if ($credential) { $groupParamsBase['Credential'] = $credential }

        # Get current membership for pre-check
        $currentGroups = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        try {
            $membership = Get-ADPrincipalGroupMembership -Identity $user @groupParamsBase
            foreach ($g in $membership) { [void]$currentGroups.Add($g.Name) }
        }
        catch {
            Write-Centered 'Could not read current group membership, proceeding anyway...' 'Yellow'
        }

        Write-Centered 'Processing group additions...' 'Cyan'
        foreach ($grpName in $groupsToAdd) {
            if ($currentGroups.Contains($grpName)) {
                Write-Centered "~ Already in: $grpName" 'DarkGray'
                Write-AdminTaskLog -Task 'New User Setup' -ComputerName $empId -Target 'AddGroup' -Result 'Skip' -Detail "$grpName (already member)"
                continue
            }
            try {
                $group = Get-ADGroup -Identity $grpName @groupParamsBase
                Add-ADGroupMember -Identity $group -Members $user @groupParamsBase
                Write-Centered "+ Added to: $grpName" 'Green'
                Write-AdminTaskLog -Task 'New User Setup' -ComputerName $empId -Target 'AddGroup' -Result 'OK' -Detail $grpName
            }
            catch {
                $err = $_.Exception.Message
                Write-Centered "! Failed to add ${grpName}: $err" 'Red'
                Write-AdminTaskLog -Task 'New User Setup' -ComputerName $empId -Target 'AddGroup' -Result 'FAIL' -Detail "${grpName}: $err"
            }
        }

        Write-Centered 'Processing group removals...' 'Cyan'
        foreach ($grpName in $groupsToRemove) {
            if (-not $currentGroups.Contains($grpName)) {
                Write-Centered "~ Already not in: $grpName" 'DarkGray'
                Write-AdminTaskLog -Task 'New User Setup' -ComputerName $empId -Target 'RmvGroup' -Result 'Skip' -Detail "$grpName (already not member)"
                continue
            }
            try {
                $group = Get-ADGroup -Identity $grpName @groupParamsBase
                Remove-ADGroupMember -Identity $group -Members $user -Confirm:$false @groupParamsBase
                Write-Centered "- Removed from: $grpName" 'Yellow'
                Write-AdminTaskLog -Task 'New User Setup' -ComputerName $empId -Target 'RmvGroup' -Result 'OK' -Detail $grpName
            }
            catch {
                $err = $_.Exception.Message
                Write-Centered "! Failed to remove ${grpName}: $err" 'Red'
                Write-AdminTaskLog -Task 'New User Setup' -ComputerName $empId -Target 'RmvGroup' -Result 'FAIL' -Detail "${grpName}: $err"
            }
        }

        Write-Host ''
        Write-Centered 'Setup completed.' 'Green'
        Write-Centered ('=' * $lineLen) 'DarkGray'
        Write-AdminTaskLog -Task 'New User Setup' -ComputerName $empId -Target 'End' -Result 'OK' -Detail 'Complete'

        Write-Host ''
        if (Read-BabylonSearchAgain -Width $width) { $searchAgain = $true }
    }
}
