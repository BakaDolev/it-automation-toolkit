<#
    Manage User Groups - View and manage AD group membership for a user.
    Can be launched standalone (UserTools menu) or from Babylon profile ([G] key).
    Uses Get-AdminConfig, Get-AdminCredential, Show-TaskScreen, Write-Centered,
    Read-LineWithEscape, Read-KeyNoEcho, Get-KeySelectionChar, Wait-KeyEnter,
    Get-ConsoleWidth from main.ps1.
#>

function Invoke-ManageUserGroups {
    param([string]$Identity)

    $config = Get-AdminConfig
    if (-not $config) {
        Write-Host 'Config not found. Run first-time setup from the main menu.' -ForegroundColor Red
        Wait-KeyEnter
        return
    }
    $credential = if (-not $script:RunningAsConfigAdmin) { Get-AdminCredential } else { $null }

    $taskName = 'Manage User Groups'
    $lineLen = 52
    $launchedFromContext = -not [string]::IsNullOrWhiteSpace($Identity)

    Show-TaskScreen -Title $taskName -Description 'View and manage AD group membership for a user.'

    while ($true) {
        $width = Get-ConsoleWidth
        $resolvedUser = $null
        $empId = ''

        # ---- Resolve user ----
        if ($launchedFromContext) {
            $empId = $Identity.Trim().ToUpperInvariant()
            Write-AdminTaskLog -Task $taskName -ComputerName $empId -Target 'Start' -Result 'OK' -Detail "EmployeeId=$empId (from context)"
        }
        else {
            $promptText = 'Employee ID (e.g. E123456 or TC12345): '
            $padPrompt = [Math]::Max(0, [int](($width - $promptText.Length) / 2))
            Write-Host (' ' * $padPrompt + $promptText) -ForegroundColor Cyan -NoNewline
            $empInput = Read-LineWithEscape
            if ($null -eq $empInput) { return }
            $empInput = $empInput.Trim()
            if ([string]::IsNullOrWhiteSpace($empInput)) {
                Write-Centered 'Employee ID cannot be empty.' 'Yellow'
                Wait-KeyEnter -Prompt 'Press any key to try again'
                Show-TaskScreen -Title $taskName -Description 'View and manage AD group membership for a user.'
                continue
            }
            $empId = $empInput.ToUpperInvariant()
            Write-AdminTaskLog -Task $taskName -ComputerName $empId -Target 'Start' -Result 'OK' -Detail "EmployeeId=$empId"
        }

        $safeId = $empId -replace "'", "''"
        $adLookupParams = @{
            Filter      = "samAccountName -like '$safeId*'"
            Properties  = @('DisplayName', 'Name', 'Department', 'MemberOf')
            Server      = $config.Domain
            ErrorAction = 'SilentlyContinue'
        }
        if ($credential) { $adLookupParams['Credential'] = $credential }
        $users = @(Get-ADUser @adLookupParams)

        if ($users.Count -eq 0) {
            Write-AdminTaskLog -Task $taskName -ComputerName $empId -Target 'AD' -Result 'Skip' -Detail 'User not found'
            Write-Centered 'User not found.' 'Yellow'
            if ($launchedFromContext) { Wait-KeyEnter; return }
            Wait-KeyEnter -Prompt 'Press any key to try again'
            Show-TaskScreen -Title $taskName -Description 'View and manage AD group membership for a user.'
            continue
        }

        if ($users.Count -eq 1) {
            $resolvedUser = $users[0]
        }
        else {
            Write-Host ''
            Write-Centered 'Multiple users found. Select one:' 'Cyan'
            Write-Centered ('=' * $lineLen) 'DarkGray'
            for ($i = 0; $i -lt $users.Count; $i++) {
                $u = $users[$i]
                $uDisplay = if ($u.DisplayName) { $u.DisplayName } elseif ($u.Name) { $u.Name } else { $u.SamAccountName }
                Write-Centered ("{0}. {1} ({2})" -f ($i + 1), $u.SamAccountName, $uDisplay) 'White'
            }
            Write-Centered ('=' * $lineLen) 'DarkGray'

            if ($users.Count -le 9) {
                $choicePrompt = "Press 1-$($users.Count) to select (Escape = back): "
                $padChoice = [Math]::Max(0, [int](($width - $choicePrompt.Length) / 2))
                Write-Host (' ' * $padChoice + $choicePrompt) -ForegroundColor Cyan -NoNewline
                do {
                    $pickKey = Read-KeyNoEcho
                    $pickCh = Get-KeySelectionChar -KeyInfo $pickKey
                    if ($pickKey.Key -eq 'Escape') { Write-Host ''; return }
                    $pickNum = 0
                    if ([int]::TryParse($pickCh, [ref]$pickNum) -and $pickNum -ge 1 -and $pickNum -le $users.Count) {
                        Write-Host $pickCh
                        $resolvedUser = $users[$pickNum - 1]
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
                    if ($null -eq $choiceText) { return }
                    $pickNum = 0
                    if ([int]::TryParse($choiceText.Trim(), [ref]$pickNum) -and $pickNum -ge 1 -and $pickNum -le $users.Count) {
                        $resolvedUser = $users[$pickNum - 1]
                        break
                    }
                    Write-Centered 'Invalid selection.' 'Red'
                } while ($true)
            }
            Write-AdminTaskLog -Task $taskName -ComputerName $empId -Target 'AD' -Result 'OK' -Detail "Selected $($resolvedUser.SamAccountName) from $($users.Count) matches"
        }

        $dn = $resolvedUser.DistinguishedName
        $displayName = if ($resolvedUser.DisplayName) { $resolvedUser.DisplayName } elseif ($resolvedUser.Name) { $resolvedUser.Name } else { $resolvedUser.SamAccountName }
        $department = if ($resolvedUser.Department) { $resolvedUser.Department } else { '' }
        if ([string]::IsNullOrWhiteSpace($empId)) { $empId = $resolvedUser.SamAccountName.ToUpperInvariant() }

        # ---- Inner action loop ----
        $goNewEmployee = $false

        while (-not $goNewEmployee) {
            $width = Get-ConsoleWidth

            # Show action menu header
            Show-TaskScreen -Title $taskName -Description 'View and manage AD group membership for a user.'
            $headerParts = @($empId, $displayName)
            if (-not [string]::IsNullOrWhiteSpace($department)) { $headerParts += $department }
            $header = '---  ' + ($headerParts -join '  |  ') + '  ---'
            $sepLen = [Math]::Max($lineLen, $header.Length)
            Write-Centered $header 'Cyan'
            Write-Centered ('=' * $sepLen) 'DarkGray'
            Write-Centered '[V] View Groups' 'Cyan'
            Write-Centered '[A] Add to Group' 'Cyan'
            if (-not $launchedFromContext) {
                Write-Centered '[Enter] New Employee' 'DarkGray'
            }
            Write-Centered '[Escape] Back' 'DarkGray'
            Write-Centered ('=' * $sepLen) 'DarkGray'

            $actionKey = Read-KeyNoEcho
            $actionCh = Get-KeySelectionChar -KeyInfo $actionKey

            if ($actionKey.Key -eq 'Escape') {
                return
            }

            if (-not $launchedFromContext -and ($actionKey.Key -eq 'Enter' -or $actionKey.Key -eq 'Return' -or [int]$actionKey.Character -eq 13)) {
                $goNewEmployee = $true
                break
            }

            # ---- [V] View Groups ----
            if ($actionCh -eq 'V') {
                $width = Get-ConsoleWidth
                Show-TaskScreen -Title $taskName -Description 'View and manage AD group membership for a user.'
                $vHeader = "Groups  |  $empId  |  $displayName"
                $vSepLen = [Math]::Max($lineLen, $vHeader.Length + 4)
                Write-Centered $vHeader 'Cyan'
                Write-Centered ('=' * $vSepLen) 'DarkGray'

                try {
                    $getMembersParams = @{ Identity = $dn; Properties = @('MemberOf'); Server = $config.Domain; ErrorAction = 'Stop' }
                    if ($credential) { $getMembersParams['Credential'] = $credential }
                    $freshUser = Get-ADUser @getMembersParams
                    $memberOfDNs = @($freshUser.MemberOf)

                    if ($memberOfDNs.Count -eq 0) {
                        Write-Centered 'No group memberships found.' 'DarkGray'
                    }
                    else {
                        $getGroupParams = @{ Server = $config.Domain; ErrorAction = 'SilentlyContinue' }
                        if ($credential) { $getGroupParams['Credential'] = $credential }

                        $groupObjects = [System.Collections.Generic.List[object]]::new()
                        foreach ($groupDN in $memberOfDNs) {
                            try {
                                $g = Get-ADGroup -Identity $groupDN -Properties GroupCategory, GroupScope @getGroupParams
                                if ($g) { [void]$groupObjects.Add($g) }
                            }
                            catch { }
                        }

                        $filtered = @($groupObjects | Where-Object { $_.Name -ne 'Domain Users' })
                        $secGroups = @($filtered | Where-Object { $_.GroupCategory -eq 'Security' } | Sort-Object Name)
                        $distGroups = @($filtered | Where-Object { $_.GroupCategory -ne 'Security' } | Sort-Object Name)
                        $total = $secGroups.Count + $distGroups.Count

                        Write-Centered "Total: $total group(s)" 'White'
                        Write-Host ''

                        if ($secGroups.Count -gt 0) {
                            Write-Centered "--- Security ($($secGroups.Count)) ---" 'DarkGray'
                            foreach ($g in $secGroups) {
                                Write-Centered $g.Name 'Green'
                            }
                        }
                        if ($distGroups.Count -gt 0) {
                            if ($secGroups.Count -gt 0) { Write-Host '' }
                            Write-Centered "--- Distribution ($($distGroups.Count)) ---" 'DarkGray'
                            foreach ($g in $distGroups) {
                                Write-Centered $g.Name 'Green'
                            }
                        }
                        Write-AdminTaskLog -Task $taskName -ComputerName $empId -Target 'ViewGroups' -Result 'OK' -Detail "$total groups viewed"
                    }
                }
                catch {
                    Write-AdminTaskLog -Task $taskName -ComputerName $empId -Target 'ViewGroups' -Result 'FAIL' -Detail $_.Exception.Message
                    Write-Centered ("Failed to load groups: {0}" -f $_.Exception.Message) 'Red'
                }

                Write-Host ''
                Write-Centered ('=' * $vSepLen) 'DarkGray'
                Wait-KeyEnter -Prompt 'Press any key to return'
                continue
            }

            # ---- [A] Add to Group ----
            if ($actionCh -eq 'A') {
                $addLoop = $true
                while ($addLoop) {
                    $width = Get-ConsoleWidth
                    Show-TaskScreen -Title $taskName -Description 'View and manage AD group membership for a user.'
                    $aHeader = "Add Group  |  $empId  |  $displayName"
                    $aSepLen = [Math]::Max($lineLen, $aHeader.Length + 4)
                    Write-Centered $aHeader 'Cyan'
                    Write-Centered ('=' * $aSepLen) 'DarkGray'

                    $searchPrompt = 'Group name: '
                    $padSearch = [Math]::Max(0, [int](($width - $searchPrompt.Length) / 2))
                    Write-Host (' ' * $padSearch + $searchPrompt) -ForegroundColor Cyan -NoNewline
                    $groupQuery = Read-LineWithEscape
                    if ($null -eq $groupQuery) { $addLoop = $false; break }
                    $groupQuery = $groupQuery.Trim()
                    if ([string]::IsNullOrWhiteSpace($groupQuery)) {
                        Write-Centered 'Group name cannot be empty.' 'Yellow'
                        Wait-KeyEnter -Prompt 'Press any key to try again'
                        continue
                    }

                    $safeQuery = $groupQuery -replace "'", "''"
                    $groupSearchParams = @{
                        Filter        = "Name -like '*$safeQuery*'"
                        Properties    = @('Description', 'GroupCategory', 'GroupScope')
                        Server        = $config.Domain
                        ResultSetSize = 100
                        ErrorAction   = 'Stop'
                    }
                    if ($credential) { $groupSearchParams['Credential'] = $credential }

                    $foundGroups = $null
                    try {
                        $foundGroups = @(Get-ADGroup @groupSearchParams | Sort-Object Name)
                    }
                    catch {
                        Write-AdminTaskLog -Task $taskName -ComputerName $empId -Target 'GroupSearch' -Result 'FAIL' -Detail $_.Exception.Message
                        Write-Centered ("Search failed: {0}" -f $_.Exception.Message) 'Red'
                        Wait-KeyEnter -Prompt 'Press any key to try again'
                        continue
                    }

                    if ($foundGroups.Count -eq 0) {
                        Write-Centered 'No groups found.' 'Yellow'
                        Wait-KeyEnter -Prompt 'Press any key to try again'
                        continue
                    }

                    $selectedGroup = $null

                    if ($foundGroups.Count -eq 1) {
                        # Single match: confirm before adding
                        $g = $foundGroups[0]
                        Write-Host ''
                        $confirmLine = "Add $empId to $($g.Name)? (Y / N): "
                        $padConfirm = [Math]::Max(0, [int](($width - $confirmLine.Length) / 2))
                        Write-Host (' ' * $padConfirm + $confirmLine) -ForegroundColor Cyan -NoNewline
                        do {
                            $confirmKey = Read-KeyNoEcho
                            $confirmCh = Get-KeySelectionChar -KeyInfo $confirmKey
                            if ($confirmKey.Key -eq 'Escape') { Write-Host 'N'; break }
                            if ($confirmCh -eq 'Y') { Write-Host 'Y'; $selectedGroup = $g; break }
                            if ($confirmCh -eq 'N') { Write-Host 'N'; break }
                        } while ($true)
                    }
                    elseif ($foundGroups.Count -le 9) {
                        # Multi-match: single key pick (picking IS the confirmation)
                        Write-Host ''
                        Write-Centered ('=' * $lineLen) 'DarkGray'
                        for ($i = 0; $i -lt $foundGroups.Count; $i++) {
                            $g = $foundGroups[$i]
                            $cat = if ($g.GroupCategory) { $g.GroupCategory.ToString()[0] } else { '?' }
                            $line = "{0}. [{1}] {2}" -f ($i + 1), $cat, $g.Name
                            if ($g.Description) { $line += "  -  $($g.Description)" }
                            Write-Centered $line 'White'
                        }
                        Write-Centered ('=' * $lineLen) 'DarkGray'
                        $pickPrompt = "Press 1-$($foundGroups.Count) to add (Escape = back): "
                        $padPick = [Math]::Max(0, [int](($width - $pickPrompt.Length) / 2))
                        Write-Host (' ' * $padPick + $pickPrompt) -ForegroundColor Cyan -NoNewline
                        do {
                            $pickKey2 = Read-KeyNoEcho
                            $pickCh2 = Get-KeySelectionChar -KeyInfo $pickKey2
                            if ($pickKey2.Key -eq 'Escape') { Write-Host ''; break }
                            $pickNum2 = 0
                            if ([int]::TryParse($pickCh2, [ref]$pickNum2) -and $pickNum2 -ge 1 -and $pickNum2 -le $foundGroups.Count) {
                                Write-Host $pickCh2
                                $selectedGroup = $foundGroups[$pickNum2 - 1]
                                break
                            }
                        } while ($true)
                    }
                    else {
                        # 10+ matches: typed number pick
                        Write-Host ''
                        Write-Centered ('=' * $lineLen) 'DarkGray'
                        for ($i = 0; $i -lt $foundGroups.Count; $i++) {
                            $g = $foundGroups[$i]
                            $cat = if ($g.GroupCategory) { $g.GroupCategory.ToString()[0] } else { '?' }
                            $line = "{0,3}. [{1}] {2}" -f ($i + 1), $cat, $g.Name
                            if ($g.Description) { $line += "  -  $($g.Description)" }
                            Write-Centered $line 'White'
                        }
                        Write-Centered ('=' * $lineLen) 'DarkGray'
                        do {
                            $numPrompt = "Enter number (1-$($foundGroups.Count), Escape = back): "
                            $padNum = [Math]::Max(0, [int](($width - $numPrompt.Length) / 2))
                            Write-Host (' ' * $padNum + $numPrompt) -ForegroundColor Cyan -NoNewline
                            $numText = Read-LineWithEscape
                            if ($null -eq $numText) { break }
                            $numVal = 0
                            if ([int]::TryParse($numText.Trim(), [ref]$numVal) -and $numVal -ge 1 -and $numVal -le $foundGroups.Count) {
                                $selectedGroup = $foundGroups[$numVal - 1]
                                break
                            }
                            Write-Centered 'Invalid selection.' 'Red'
                        } while ($true)
                    }

                    if ($null -eq $selectedGroup) { continue }

                    # ---- Check membership then add ----
                    try {
                        $memberCheckParams = @{ Identity = $dn; Properties = @('MemberOf'); Server = $config.Domain; ErrorAction = 'Stop' }
                        if ($credential) { $memberCheckParams['Credential'] = $credential }
                        $freshUser2 = Get-ADUser @memberCheckParams
                        $alreadyMember = $selectedGroup.DistinguishedName -in @($freshUser2.MemberOf)

                        if ($alreadyMember) {
                            Write-AdminTaskLog -Task $taskName -ComputerName $empId -Target $selectedGroup.Name -Result 'Skip' -Detail 'Already a member'
                            Write-Host ''
                            Write-Centered "$empId is already a member of $($selectedGroup.Name)." 'Yellow'
                            Wait-KeyEnter -Prompt 'Press any key to search again'
                            continue
                        }

                        $addParams = @{ Identity = $selectedGroup.DistinguishedName; Members = $dn; Server = $config.Domain; ErrorAction = 'Stop' }
                        if ($credential) { $addParams['Credential'] = $credential }
                        Add-ADGroupMember @addParams
                        Write-AdminTaskLog -Task $taskName -ComputerName $empId -Target $selectedGroup.Name -Result 'OK' -Detail 'Added to group'
                        Write-Host ''
                        Write-Centered "Added $empId to $($selectedGroup.Name) successfully." 'Green'
                    }
                    catch {
                        $errMsg = $_.Exception.Message
                        if ($errMsg -match 'already a member|already exists') {
                            Write-AdminTaskLog -Task $taskName -ComputerName $empId -Target $selectedGroup.Name -Result 'Skip' -Detail 'Already a member'
                            Write-Host ''
                            Write-Centered "$empId is already a member of $($selectedGroup.Name)." 'Yellow'
                        }
                        else {
                            Write-AdminTaskLog -Task $taskName -ComputerName $empId -Target $selectedGroup.Name -Result 'FAIL' -Detail $errMsg
                            Write-Host ''
                            Write-Centered ("Failed to add: {0}" -f $errMsg) 'Red'
                        }
                    }

                    Wait-KeyEnter -Prompt 'Press any key to continue'
                    $addLoop = $false
                }
                continue
            }
        }

        if ($launchedFromContext) { return }
        if ($goNewEmployee) {
            Show-TaskScreen -Title $taskName -Description 'View and manage AD group membership for a user.'
        }
    }
}