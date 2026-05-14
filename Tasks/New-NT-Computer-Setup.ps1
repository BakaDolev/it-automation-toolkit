<#
    New NT Computer Setup - Ensure NT PC is in required AD groups and check/add user in SASE Users.
    AD only. Uses Get-AdminConfig, Get-AdminCredential, Show-TaskScreen from main.ps1.
#>

$RequiredComputerGroups = @(
    'AllDefenderPC',
    'AzureSyncUsers',
    'Domain Computers',
    'OneDriveGroup',
    'Proxy_Users',
    'WEFgroup'
)
$SaseUsersGroupName = 'SASE Users'

function Invoke-ComputerSetup {
    $config = Get-AdminConfig
    $credential = if (-not $script:RunningAsConfigAdmin) { Get-AdminCredential } else { $null }

    if (-not $config) {
        Write-Host 'Config not found. Run first-time setup from the main menu.' -ForegroundColor Red
        Wait-KeyEnter
        return
    }

    $searchAgain = $true
    while ($searchAgain) {
        $searchAgain = $false
        Show-TaskScreen -Title 'New NT Computer Setup' -Description 'Ensure NT PC is in required groups and check user in SASE Users.'

        $width = Get-ConsoleWidth
        $lineLen = 52
        $searchAgainPrompt = 'Search again? (Y / Enter) || Escape = menu '
        $padPrompt = [Math]::Max(0, [int](($width - 16 - 10) / 2))

        Write-Host (' ' * $padPrompt + 'Computer Name: ') -ForegroundColor Cyan -NoNewline
        $inputName = Read-LineWithEscape
        if ($null -eq $inputName) { return }
        $inputName = $inputName.Trim()
        if ([string]::IsNullOrWhiteSpace($inputName)) {
            Write-Centered 'Computer name cannot be empty.' 'Yellow'
            $padSr = [Math]::Max(0, [int](($width - $searchAgainPrompt.Length) / 2))
            Write-Host (' ' * $padSr + $searchAgainPrompt) -ForegroundColor Gray -NoNewline
            $key = Read-KeyIncludeKeyDown
            Write-Host ''
            if ($key.Key -eq 'Escape') { return }
            if (Test-KeyIsAffirmativeOrEnter -KeyInfo $key) { $searchAgain = $true; continue }
            continue
        }

        $ComputerName = ($inputName -split '\.')[0].Trim()
        if ([string]::IsNullOrWhiteSpace($ComputerName)) { $ComputerName = $inputName.Trim() }

        Write-AdminTaskLog -Task 'New NT Computer Setup' -ComputerName $ComputerName -Target 'Start' -Result 'OK' -Detail 'User entered name'

        # --- Resolve computer in AD ---
        Write-ProgressLine 'Searching AD...'
        $computer = $null
        try {
            $adParams = @{
                Identity    = $ComputerName
                Server      = $config.Domain
                ErrorAction = 'Stop'
            }
            if ($credential) { $adParams['Credential'] = $credential }
            $computer = Get-ADComputer @adParams
        }
        catch {
            # Computer not found or lookup error - treat as not found and let user retry
            $computer = $null
        }
        if (-not $computer) {
            Write-AdminTaskLog -Task 'New NT Computer Setup' -ComputerName $ComputerName -Target 'AD' -Result 'Skip' -Detail 'Computer not found'
            Write-Host ''
            Write-Centered 'Computer not found in AD.' 'Yellow'
            Write-Centered ('=' * $lineLen) 'DarkGray'
            $padSr = [Math]::Max(0, [int](($width - $searchAgainPrompt.Length) / 2))
            Write-Host (' ' * $padSr + $searchAgainPrompt) -ForegroundColor Gray -NoNewline
            $key = Read-KeyIncludeKeyDown
            Write-Host ''
            if ($key.Key -eq 'Escape') { return }
            if (Test-KeyIsAffirmativeOrEnter -KeyInfo $key) { $searchAgain = $true; continue }
            continue
        }

        Write-ProgressLine -Clear
        $employeeId = Resolve-EmployeeIdFromComputerName -ComputerName $computer.Name
        $personInfo = if ($employeeId) { Resolve-UserDisplayInfo -EmployeeId $employeeId -Config $config -Credential $credential } else { $null }
        $personDisplayName = if ($personInfo) { $personInfo.DisplayName } else { $null }

        Write-Host ''
        $headerLine = if ($personDisplayName) {
            "---  {0} ({1})  ---" -f $computer.Name, $personDisplayName
        }
        else {
            "---  {0}  ---" -f $computer.Name
        }
        $lineLen = [Math]::Max($lineLen, $headerLine.Length)
        Write-Centered $headerLine 'Cyan'
        Write-Centered ('=' * $lineLen) 'DarkGray'

        # --- Computer group membership ---
        $computerGroups = @()
        try {
            $membership = Get-ADPrincipalGroupMembership -Identity $computer -ErrorAction Stop
            $computerGroups = @($membership | ForEach-Object { $_.Name })
        }
        catch {
            Write-AdminTaskLog -Task 'New NT Computer Setup' -ComputerName $ComputerName -Target 'Groups' -Result 'FAIL' -Detail $_.Exception.Message
            Write-Centered 'Could not read computer group membership.' 'Red'
        }

        $computerGroupSet = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        foreach ($g in $computerGroups) { [void]$computerGroupSet.Add($g) }

        $missingGroups = @($RequiredComputerGroups | Where-Object { -not $computerGroupSet.Contains($_) })
        $presentCount = $RequiredComputerGroups.Count - $missingGroups.Count

        Write-Centered ("Required groups: {0} of {1}" -f $presentCount, $RequiredComputerGroups.Count) 'Cyan'
        if ($missingGroups.Count -eq 0) {
            Write-Centered 'Computer is in all required groups.' 'Green'
        }
        else {
            Write-Centered ('Missing: ' + ($missingGroups -join ', ')) 'Yellow'
            $addPrompt = 'Add computer to missing groups? (Y / N): '
            $padAdd = [Math]::Max(0, [int](($width - $addPrompt.Length) / 2))
            Write-Host (' ' * $padAdd + $addPrompt) -ForegroundColor Cyan -NoNewline
            do {
                $keyAdd = Read-KeyNoEcho
                $addCh = Get-KeySelectionChar -KeyInfo $keyAdd
                if ($keyAdd.Key -eq 'Escape') { Write-Host ''; return }
                if ($addCh -eq 'Y' -or $addCh -eq 'N') { Write-Host $addCh; break }
            } while ($true)
            if ($addCh -eq 'Y') {
                $addParams = @{ Server = $config.Domain; ErrorAction = 'Stop' }
                if ($credential) { $addParams['Credential'] = $credential }
                foreach ($groupName in $missingGroups) {
                    try {
                        $grp = Get-ADGroup -Filter "Name -eq '$($groupName -replace "'", "''")'" @addParams | Select-Object -First 1
                        if (-not $grp) {
                            Write-Centered ("Group '{0}' not found." -f $groupName) 'Red'
                            continue
                        }
                        $addMemberParams = @{ Identity = $grp; Members = $computer; ErrorAction = 'Stop' }
                        if ($credential) { $addMemberParams['Credential'] = $credential }
                        Add-ADGroupMember @addMemberParams
                        Write-AdminTaskLog -Task 'New NT Computer Setup' -ComputerName $ComputerName -Target $groupName -Result 'OK' -Detail 'Added'
                        Write-Centered ("Added to: {0}" -f $groupName) 'Green'
                    }
                    catch {
                        Write-AdminTaskLog -Task 'New NT Computer Setup' -ComputerName $ComputerName -Target $groupName -Result 'FAIL' -Detail $_.Exception.Message
                        Write-Centered ("Failed to add to '{0}': {1}" -f $groupName, $_.Exception.Message) 'Red'
                    }
                }
            }
        }

        Write-Centered ('=' * $lineLen) 'DarkGray'

        # --- Derive employee ID from computer name ---
        if (-not $employeeId) {
            Write-AdminTaskLog -Task 'New NT Computer Setup' -ComputerName $ComputerName -Target 'EmployeeId' -Result 'Skip' -Detail 'Could not derive from computer name'
            Write-Centered 'Could not derive employee ID from computer name.' 'DarkGray'
            Write-Centered ('=' * $lineLen) 'DarkGray'
            $padSr = [Math]::Max(0, [int](($width - $searchAgainPrompt.Length) / 2))
            Write-Host (' ' * $padSr + $searchAgainPrompt) -ForegroundColor Gray -NoNewline
            $key = Read-KeyIncludeKeyDown
            Write-Host ''
            if ($key.Key -eq 'Escape') { return }
            if (Test-KeyIsAffirmativeOrEnter -KeyInfo $key) { $searchAgain = $true; continue }
            continue
        }

        # --- Find user by employee ID ---
        $userParams = @{ Server = $config.Domain; ErrorAction = 'SilentlyContinue' }
        if ($credential) { $userParams['Credential'] = $credential }
        $user = Get-ADUser -Filter "samAccountName -eq '$($employeeId -replace "'", "''")'" @userParams | Select-Object -First 1
        if (-not $user) {
            $user = Get-ADUser -Filter "samAccountName -like '$($employeeId -replace "'", "''")*'" @userParams | Select-Object -First 1
        }

        if (-not $user) {
            Write-AdminTaskLog -Task 'New NT Computer Setup' -ComputerName $ComputerName -Target 'SASE Users' -Result 'Skip' -Detail "User for $employeeId not found"
            Write-Centered ("User for employee ID {0} not found." -f $employeeId) 'DarkGray'
        }
        else {
            $userGroups = @()
            try {
                $userMembership = Get-ADPrincipalGroupMembership -Identity $user -ErrorAction Stop
                $userGroups = @($userMembership | ForEach-Object { $_.Name })
            }
            catch { }

            $inSase = $userGroups | Where-Object { $_ -eq $SaseUsersGroupName }
            if ($inSase) {
                Write-AdminTaskLog -Task 'New NT Computer Setup' -ComputerName $ComputerName -Target 'SASE Users' -Result 'OK' -Detail "User $($user.samAccountName) already in group"
                Write-Centered ("User {0} is in {1}" -f $user.samAccountName, $SaseUsersGroupName) 'Green'
            }
            else {
                Write-AdminTaskLog -Task 'New NT Computer Setup' -ComputerName $ComputerName -Target 'SASE Users' -Result 'OK' -Detail "User $($user.samAccountName) not in group"
                Write-Centered ("User {0} is NOT in {1}" -f $user.samAccountName, $SaseUsersGroupName) 'Yellow'
                $sasePrompt = 'Add user to SASE Users? (Y / N): '
                $padSase = [Math]::Max(0, [int](($width - $sasePrompt.Length) / 2))
                Write-Host (' ' * $padSase + $sasePrompt) -ForegroundColor Cyan -NoNewline
                do {
                    $keySase = Read-KeyNoEcho
                    $saseCh = Get-KeySelectionChar -KeyInfo $keySase
                    if ($keySase.Key -eq 'Escape') { Write-Host ''; return }
                    if ($saseCh -eq 'Y' -or $saseCh -eq 'N') { Write-Host $saseCh; break }
                } while ($true)
                if ($saseCh -eq 'Y') {
                    try {
                        $saseGroup = Get-ADGroup -Filter "Name -eq '$($SaseUsersGroupName -replace "'", "''")'" -Server $config.Domain -ErrorAction Stop | Select-Object -First 1
                        if (-not $saseGroup) {
                            Write-Centered ("Group '{0}' not found." -f $SaseUsersGroupName) 'Red'
                        }
                        else {
                            $addUserParams = @{ Identity = $saseGroup; Members = $user; ErrorAction = 'Stop' }
                            if ($credential) { $addUserParams['Credential'] = $credential }
                            Add-ADGroupMember @addUserParams
                            Write-AdminTaskLog -Task 'New NT Computer Setup' -ComputerName $ComputerName -Target 'SASE Users' -Result 'OK' -Detail "Added $($user.samAccountName) to group"
                            Write-Centered ("Added {0} to {1}" -f $user.samAccountName, $SaseUsersGroupName) 'Green'
                        }
                    }
                    catch {
                        Write-AdminTaskLog -Task 'New NT Computer Setup' -ComputerName $ComputerName -Target 'SASE Users' -Result 'FAIL' -Detail $_.Exception.Message
                        Write-Centered ("Failed: {0}" -f $_.Exception.Message) 'Red'
                    }
                }
            }
        }

        Write-Centered ('=' * $lineLen) 'DarkGray'
        Write-AdminTaskLog -Task 'New NT Computer Setup' -ComputerName $ComputerName -Target 'End' -Result 'OK' -Detail 'Complete'
        Write-Host ''
        $padSr = [Math]::Max(0, [int](($width - $searchAgainPrompt.Length) / 2))
        Write-Host (' ' * $padSr + $searchAgainPrompt) -ForegroundColor Gray -NoNewline
        $key = Read-KeyIncludeKeyDown
        Write-Host ''
        if ($key.Key -eq 'Escape') { return }
        if (Test-KeyIsAffirmativeOrEnter -KeyInfo $key) { $searchAgain = $true }
    }
}
