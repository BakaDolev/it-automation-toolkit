<#
    Reset User Password - Reset AD user password and unlock account.
    AD only. Uses Get-AdminConfig, Get-AdminCredential, Show-TaskScreen from main.ps1.
#>

function Invoke-UserPasswordReset {
    $config = Get-AdminConfig
    $credential = if (-not $script:RunningAsConfigAdmin) { Get-AdminCredential } else { $null }

    if (-not $config) {
        Write-Host 'Config not found. Run first-time setup from the main menu.' -ForegroundColor Red
        Wait-KeyEnter
        return
    }

    $width = Get-ConsoleWidth
    $lineLen = 52

    function Invoke-TryAgainPrompt {
        param([string]$Message)
        Write-Centered $Message 'Yellow'
        $padPrompt = [Math]::Max(0, [int](($width - 'Try again? (Y / Enter = again, N / Escape = menu) '.Length) / 2))
        Write-Host (' ' * $padPrompt + 'Try again? (Y / Enter = again, N / Escape = menu) ') -ForegroundColor Cyan -NoNewline
        do {
            $key = Read-KeyIncludeKeyDown
            $ch = Get-KeySelectionChar -KeyInfo $key
            if ($key.Key -eq 'Escape') { Write-Host 'N'; return $false }
            if (Test-KeyIsAffirmativeOrEnter -KeyInfo $key) { Write-Host 'Y'; return $true }
            if ($ch -eq 'N') { Write-Host 'N'; return $false }
        } while ($true)
    }

    $tryAgain = $true
    while ($tryAgain) {
        $tryAgain = $false
        Show-TaskScreen -Title 'Reset User Password' -Description 'Reset user password and unlock account.'

        $padPrompt = [Math]::Max(0, [int](($width - 'Employee ID (e.g. E123456 or TC12345): '.Length) / 2))

        # --- Employee ID ---
        Write-Host (' ' * $padPrompt + 'Employee ID (e.g. E123456 or TC12345): ') -ForegroundColor Cyan -NoNewline
        $empInput = (Read-LineWithEscape)
        if ($null -eq $empInput) { return }
        $empInput = $empInput.Trim()
        if ([string]::IsNullOrWhiteSpace($empInput)) {
            if (-not (Invoke-TryAgainPrompt 'Employee ID cannot be empty.')) { return }
            $tryAgain = $true
            continue
        }
        $empId = $empInput.ToUpperInvariant()

        Write-AdminTaskLog -Task 'Reset User Password' -ComputerName $empId -Target 'Start' -Result 'OK' -Detail "EmployeeId=$empId"

        # --- Resolve user(s) in AD ---
        $userParams = @{ Server = $config.Domain; Properties = @('GivenName', 'Surname', 'DisplayName', 'Name'); ErrorAction = 'SilentlyContinue' }
        if ($credential) { $userParams['Credential'] = $credential }
        $safeEmpId = $empId -replace "'", "''"
        $users = @(Get-ADUser -Filter "samAccountName -like '$safeEmpId*'" @userParams)

        if ($users.Count -eq 0) {
            Write-AdminTaskLog -Task 'Reset User Password' -ComputerName $empId -Target 'AD' -Result 'Skip' -Detail 'User not found'
            if (-not (Invoke-TryAgainPrompt 'User not found.')) { return }
            $tryAgain = $true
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
            Write-AdminTaskLog -Task 'Reset User Password' -ComputerName $empId -Target 'AD' -Result 'OK' -Detail "User selected $($user.samAccountName) from $($users.Count) matches"
        }

        Write-Host ''
        $selectedUserInfo = Resolve-UserDisplayInfo -User $user -Config $config -Credential $credential
        $selectedDisplayName = if ($selectedUserInfo) { $selectedUserInfo.DisplayName } else { $user.Name }
        $headerLine = "---  {0} ({1})  ---" -f $user.samAccountName, $selectedDisplayName
        $lineLen = [Math]::Max($lineLen, $headerLine.Length)
        Write-Centered $headerLine 'Cyan'
        Write-Centered ('=' * $lineLen) 'DarkGray'

        # --- Password loop ---
        $passwordSet = $false
        while (-not $passwordSet) {
            Write-Host (' ' * $padPrompt + 'New password: ') -ForegroundColor Cyan -NoNewline
            $newPassword = Read-SecureStringWithEscape
            if ($null -eq $newPassword) { return }
            Write-Host ''
            Write-Host (' ' * $padPrompt + 'Confirm new password: ') -ForegroundColor Cyan -NoNewline
            $confirmPassword = Read-SecureStringWithEscape
            if ($null -eq $confirmPassword) { return }
            Write-Host ''

            # Compare passwords
            $bstr1 = [System.Runtime.InteropServices.Marshal]::SecureStringToBSTR($newPassword)
            $bstr2 = [System.Runtime.InteropServices.Marshal]::SecureStringToBSTR($confirmPassword)
            try {
                $plain1 = [System.Runtime.InteropServices.Marshal]::PtrToStringAuto($bstr1)
                $plain2 = [System.Runtime.InteropServices.Marshal]::PtrToStringAuto($bstr2)
                if ($plain1 -ne $plain2) {
                    if (-not (Invoke-TryAgainPrompt 'Passwords do not match.')) { return }
                    continue
                }
            }
            finally {
                [System.Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr1)
                [System.Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr2)
            }

            try {
                $setParams = @{
                    Identity    = $user
                    NewPassword = $newPassword
                    Reset       = $true
                    Server      = $config.Domain
                    ErrorAction = 'Stop'
                }
                if ($credential) { $setParams['Credential'] = $credential }
                Set-ADAccountPassword @setParams
                Write-AdminTaskLog -Task 'Reset User Password' -ComputerName $empId -Target 'Password' -Result 'OK' -Detail 'Reset'
                $passwordSet = $true
            }
            catch {
                Write-AdminTaskLog -Task 'Reset User Password' -ComputerName $empId -Target 'Password' -Result 'FAIL' -Detail $_.Exception.Message
                if (-not (Invoke-TryAgainPrompt 'Password does not meet requirements.')) { return }
            }
        }

        # --- Unlock ---
        try {
            $unlockParams = @{ Identity = $user; Server = $config.Domain; ErrorAction = 'Stop' }
            if ($credential) { $unlockParams['Credential'] = $credential }
            Unlock-ADAccount @unlockParams
            Write-AdminTaskLog -Task 'Reset User Password' -ComputerName $empId -Target 'Unlock' -Result 'OK' -Detail 'Unlocked'
        }
        catch {
            Write-AdminTaskLog -Task 'Reset User Password' -ComputerName $empId -Target 'Unlock' -Result 'FAIL' -Detail $_.Exception.Message
        }

        # --- Change password on next logon ---
        $changePrompt = 'Change password on next logon? (Y / N): '
        $padChange = [Math]::Max(0, [int](($width - $changePrompt.Length) / 2))
        Write-Host (' ' * $padChange + $changePrompt) -ForegroundColor Cyan -NoNewline
        $changeCh = ''
        while ($true) {
            $keyChange = Read-KeyNoEcho
            $changeCh = Get-KeySelectionChar -KeyInfo $keyChange
            if ($keyChange.Key -eq 'Escape') { Write-Host 'N'; $changeCh = 'N'; break }
            if ($changeCh -eq 'Y' -or $changeCh -eq 'N') { Write-Host $changeCh; break }
        }

        $changeAtLogon = ($changeCh -eq 'Y')
        try {
            $setUserParams = @{ Identity = $user; ChangePasswordAtLogon = $changeAtLogon; Server = $config.Domain; ErrorAction = 'Stop' }
            if ($credential) { $setUserParams['Credential'] = $credential }
            Set-ADUser @setUserParams
            Write-AdminTaskLog -Task 'Reset User Password' -ComputerName $empId -Target 'ChangeAtLogon' -Result 'OK' -Detail $(if ($changeAtLogon) { 'Yes' } else { 'No' })
        }
        catch {
            Write-AdminTaskLog -Task 'Reset User Password' -ComputerName $empId -Target 'ChangeAtLogon' -Result 'FAIL' -Detail $_.Exception.Message
        }

        Write-Host ''
        Write-Centered 'Password reset and account unlocked successfully.' 'Green'
        Write-Centered ('=' * $lineLen) 'DarkGray'
        Write-AdminTaskLog -Task 'Reset User Password' -ComputerName $empId -Target 'End' -Result 'OK' -Detail 'Complete'

        $returnMsg = 'Press any key to return to main menu'
        $padReturn = [Math]::Max(0, [int](($width - $returnMsg.Length) / 2))
        Write-Host ''
        Write-Host (' ' * $padReturn + $returnMsg) -ForegroundColor Cyan -NoNewline
        $null = Read-KeyNoEcho
        Write-Host ''
        return
    }
}
