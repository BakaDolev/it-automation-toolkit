<#
    Delete a Computer (AD, SCCM, optionally Entra/Intune/Autopilot).
    Accepts computer name, employee ID, or serial number. Serial number is auto-detected
    as fallback when name lookup finds nothing — queries SCCM (PC_BIOS) and Intune by serial,
    then batch-deletes all computers found under that serial.
    Called from main.ps1 when user selects Computer Tools then [4] Delete a Computer.
    Uses Get-AdminConfig, Get-AdminCredential, $Global:CloudMode, Write-AdminTaskLog from parent scope.
#>

# Searches SCCM (PC_BIOS) and Intune by serial number, returns ordered dictionary of computer names + sources.
function Search-SerialNumber {
    param(
        [string]$Serial,
        [string]$TaskName,
        [pscredential]$Credential
    )
    $safeSerial = $Serial -replace "'", "''"
    $results = [ordered]@{} # key=name(upper), value=@{ Name=canonical; Sources=@() }

    # SCCM serial search via SMS_G_System_PC_BIOS
    Write-ProgressLine 'Searching serial in SCCM...'
    $srSiteCode = $Global:SccmSiteCode
    $srSccmServer = $Global:SccmSiteServer
    if ($srSiteCode -and $srSccmServer) {
        try {
            $biosQuery = "SELECT ResourceID FROM SMS_G_System_PC_BIOS WHERE SerialNumber0 = '$safeSerial'"
            $biosParams = @{
                Namespace    = "root\sms\site_$srSiteCode"
                Query        = $biosQuery
                ComputerName = $srSccmServer
                ErrorAction  = 'Stop'
            }
            if ($Credential) { $biosParams['Credential'] = $Credential }
            $biosHits = @(Get-WmiObject @biosParams)
            foreach ($bios in $biosHits) {
                if ($bios.ResourceID) {
                    $sysQuery = "SELECT Name FROM SMS_R_System WHERE ResourceId = $($bios.ResourceID)"
                    $sysParams = @{
                        Namespace    = "root\sms\site_$srSiteCode"
                        Query        = $sysQuery
                        ComputerName = $srSccmServer
                        ErrorAction  = 'Stop'
                    }
                    if ($Credential) { $sysParams['Credential'] = $Credential }
                    $sysHits = @(Get-WmiObject @sysParams)
                    foreach ($sys in $sysHits) {
                        if ($sys.Name) {
                            $key = $sys.Name.ToUpperInvariant()
                            if (-not $results.Contains($key)) {
                                $results[$key] = @{ Name = $sys.Name; Sources = [System.Collections.Generic.List[string]]::new() }
                            }
                            if (-not $results[$key].Sources.Contains('SCCM')) { $results[$key].Sources.Add('SCCM') }
                        }
                    }
                }
            }
        }
        catch {
            Write-AdminTaskLog -Task $TaskName -ComputerName $Serial -Target 'SCCM serial' -Result 'FAIL' -Detail $_.Exception.Message
        }
    }

    # Intune serial search
    Write-ProgressLine 'Searching serial in Intune...'
    if ($Global:CloudMode -ne 'Off' -and $Global:CloudState.CloudOk) {
        try {
            $mdFilter = [uri]::EscapeDataString("serialNumber eq '$safeSerial' and operatingSystem eq 'Windows'")
            $mdRes = Invoke-GraphApi -Method GET -Uri "https://graph.microsoft.com/v1.0/deviceManagement/managedDevices?`$filter=$mdFilter&`$select=id,deviceName,serialNumber" -ErrorAction SilentlyContinue
            if ($mdRes.value) {
                foreach ($md in @($mdRes.value)) {
                    if ($md.deviceName) {
                        $key = $md.deviceName.ToUpperInvariant()
                        if (-not $results.Contains($key)) {
                            $results[$key] = @{ Name = $md.deviceName; Sources = [System.Collections.Generic.List[string]]::new() }
                        }
                        if (-not $results[$key].Sources.Contains('Intune')) { $results[$key].Sources.Add('Intune') }
                    }
                }
            }
        }
        catch {
            Write-AdminTaskLog -Task $TaskName -ComputerName $Serial -Target 'Intune serial' -Result 'FAIL' -Detail $_.Exception.Message
        }
    }

    Write-ProgressLine -Clear
    return $results
}

function Find-AutopilotDeviceBySerial {
    param(
        [Parameter(Mandatory)]
        [string]$Serial,
        [string]$TaskName = 'Delete-a-Computer',
        [string]$ComputerName = 'N/A'
    )

    $trimmedSerial = $Serial.Trim()
    if ([string]::IsNullOrWhiteSpace($trimmedSerial)) { return $null }

    $safeSerial = $trimmedSerial -replace "'", "''"
    $filter = [uri]::EscapeDataString("serialNumber eq '$safeSerial'")
    $primaryUri = "https://graph.microsoft.com/v1.0/deviceManagement/windowsAutopilotDeviceIdentities?`$filter=$filter&`$select=id,serialNumber"

    try {
        $primaryResult = Invoke-GraphApi -Method GET -Uri $primaryUri
        $primaryMatch = @($primaryResult.value) | Where-Object { [string]$_.serialNumber -eq $trimmedSerial } | Select-Object -First 1
        if ($primaryMatch -and $primaryMatch.id) {
            return $primaryMatch
        }
    }
    catch {
        $primaryError = $_.Exception.Message
        Write-AdminTaskLog -Task $TaskName -ComputerName $ComputerName -Target 'Autopilot Lookup' -Result 'FAIL' -Detail ("Primary serial lookup failed: {0}" -f $primaryError)

        if ($primaryError -notmatch '500|InternalServerError') {
            return $null
        }

        Write-AdminTaskLog -Task $TaskName -ComputerName $ComputerName -Target 'Autopilot Lookup' -Result 'Skip' -Detail 'Retrying with unfiltered page scan after Graph 500'
    }

    $pageUri = "https://graph.microsoft.com/v1.0/deviceManagement/windowsAutopilotDeviceIdentities?`$select=id,serialNumber&`$top=200"
    $pageCount = 0
    $maxPages = 25

    while (-not [string]::IsNullOrWhiteSpace($pageUri) -and $pageCount -lt $maxPages) {
        $pageCount++
        try {
            $pageResult = Invoke-GraphApi -Method GET -Uri $pageUri
        }
        catch {
            Write-AdminTaskLog -Task $TaskName -ComputerName $ComputerName -Target 'Autopilot Lookup' -Result 'FAIL' -Detail ("Fallback page scan failed on page {0}: {1}" -f $pageCount, $_.Exception.Message)
            return $null
        }

        $pageMatch = @($pageResult.value) | Where-Object { [string]$_.serialNumber -eq $trimmedSerial } | Select-Object -First 1
        if ($pageMatch -and $pageMatch.id) {
            Write-AdminTaskLog -Task $TaskName -ComputerName $ComputerName -Target 'Autopilot Lookup' -Result 'OK' -Detail ("Matched by fallback page scan on page {0}" -f $pageCount)
            return $pageMatch
        }

        $pageUri = $pageResult.'@odata.nextLink'
    }

    if ($pageCount -ge $maxPages -and -not [string]::IsNullOrWhiteSpace($pageUri)) {
        Write-AdminTaskLog -Task $TaskName -ComputerName $ComputerName -Target 'Autopilot Lookup' -Result 'FAIL' -Detail ("Fallback page scan hit the {0}-page limit before finding serial {1}" -f $maxPages, $trimmedSerial)
    }

    return $null
}

function Invoke-ComputerDeletion {
    param([string]$ComputerName, [switch]$BatchMode)

    $taskName = 'Delete-a-Computer'
    $config = Get-AdminConfig
    $credential = if (-not $script:RunningAsConfigAdmin) { Get-AdminCredential } else { $null }
    $pendingComputerName = if ([string]::IsNullOrWhiteSpace($ComputerName)) { $null } else { $ComputerName }

    if (-not $config) {
        Write-Host 'Config not found. Run first-time setup from the main menu.' -ForegroundColor Red
        Write-AdminTaskLog -Task $taskName -ComputerName 'N/A' -Target 'N/A' -Result 'FAIL' -Detail 'Config missing'
        Wait-KeyEnter
        return
    }

    $searchAgain = $true
    while ($searchAgain) {
        $searchAgain = $false
        $serialAlreadySearched = $false
        Show-TaskScreen -Title 'Delete a Computer' -Description 'Remove the computer from AD, SCCM, and optionally Entra/Intune/Autopilot.'
        $width = Get-ConsoleWidth
        $searchAgainPrompt = 'Search again? (Y / Enter) || Escape = menu '
        $padPrompt = [Math]::Max(0, [int](($width - $searchAgainPrompt.Length) / 2))
        $inputPromptText = 'Computer Name, Employee ID, or Serial: '
        $padComputerName = [Math]::Max(0, [int](($width - $inputPromptText.Length - 10) / 2))

        $preSelected = -not [string]::IsNullOrWhiteSpace($pendingComputerName)
        if (-not $preSelected) {
            Write-Host (' ' * $padComputerName + $inputPromptText) -ForegroundColor Cyan -NoNewline
            $inputName = Read-LineWithEscape
            if ($null -eq $inputName) { return }
            $inputName = $inputName.Trim()
            if ([string]::IsNullOrWhiteSpace($inputName)) {
                Write-Centered 'Computer name cannot be empty.' 'Yellow'
                Write-AdminTaskLog -Task $taskName -ComputerName 'N/A' -Target 'N/A' -Result 'FAIL' -Detail 'Empty computer name'
                Write-Host (' ' * $padPrompt + $searchAgainPrompt) -ForegroundColor Gray -NoNewline
                $key = Read-KeyIncludeKeyDown; Write-Host ''
                if ($key.Key -eq 'Escape') { return }
                if (Test-KeyIsAffirmativeOrEnter -KeyInfo $key) { $searchAgain = $true } else { return }
                continue
            }
            $ComputerName = ($inputName -split '\.')[0].Trim()
            if ([string]::IsNullOrWhiteSpace($ComputerName)) {
                $ComputerName = $inputName.Trim()
            }
        }
        else {
            $inputPart = $pendingComputerName
            $pendingComputerName = $null
            $ComputerName = ($inputPart -split '\.')[0].Trim()
            if ([string]::IsNullOrWhiteSpace($ComputerName)) {
                $ComputerName = $inputPart.Trim()
            }
        }

    # --- Employee ID detection: search all systems by prefix ---
    if (-not $preSelected -and $ComputerName -match '^([Ee]\d{6}|[Tt][Cc]\d{5})$') {
        $empIdUpper = $Matches[1].ToUpperInvariant()
        $safeEmpId = $empIdUpper -replace "'", "''"
        Write-AdminTaskLog -Task $taskName -ComputerName $empIdUpper -Target 'Start' -Result 'OK' -Detail 'Employee ID search'

        # Collect computer names from all systems, track sources
        $empIdResults = [ordered]@{} # key=name(upper), value=@{ Name=canonical; Sources=@() }
        $searchPrefixes = @($safeEmpId, ('DBGW' + $safeEmpId))

        # AD prefix search
        Write-ProgressLine 'Searching AD...'
        foreach ($sp in $searchPrefixes) {
            try {
                $adParams = @{
                    Filter      = "Name -like '$sp*'"
                    Server      = $config.Domain
                    Properties  = 'Name'
                    ErrorAction = 'SilentlyContinue'
                }
                if ($credential) { $adParams['Credential'] = $credential }
                $adResults = @(Get-ADComputer @adParams)
                foreach ($c in $adResults) {
                    $key = $c.Name.ToUpperInvariant()
                    if (-not $empIdResults.Contains($key)) { $empIdResults[$key] = @{ Name = $c.Name; Sources = [System.Collections.Generic.List[string]]::new() } }
                    if (-not $empIdResults[$key].Sources.Contains('AD')) { $empIdResults[$key].Sources.Add('AD') }
                }
            }
            catch {
                Write-AdminTaskLog -Task $taskName -ComputerName $empIdUpper -Target 'AD prefix' -Result 'FAIL' -Detail $_.Exception.Message
            }
        }

        # SCCM prefix search
        Write-ProgressLine 'Searching SCCM...'
        $siteCode = $Global:SccmSiteCode
        $sccmServer = $Global:SccmSiteServer
        if ($siteCode -and $sccmServer) {
            foreach ($sp in $searchPrefixes) {
                try {
                    $wql = "SELECT Name FROM SMS_R_System WHERE Name LIKE '$sp%'"
                    $wmiParams = @{
                        Namespace    = "root\sms\site_$siteCode"
                        Query        = $wql
                        ComputerName = $sccmServer
                        ErrorAction  = 'Stop'
                    }
                    if ($credential) { $wmiParams['Credential'] = $credential }
                    $sccmResults = @(Get-WmiObject @wmiParams)
                    foreach ($d in $sccmResults) {
                        if ($d.Name) {
                            $key = $d.Name.ToUpperInvariant()
                            if (-not $empIdResults.Contains($key)) { $empIdResults[$key] = @{ Name = $d.Name; Sources = [System.Collections.Generic.List[string]]::new() } }
                            if (-not $empIdResults[$key].Sources.Contains('SCCM')) { $empIdResults[$key].Sources.Add('SCCM') }
                        }
                    }
                }
                catch {
                    Write-AdminTaskLog -Task $taskName -ComputerName $empIdUpper -Target 'SCCM prefix' -Result 'FAIL' -Detail $_.Exception.Message
                }
            }
        }

        # Entra prefix search (when cloud on)
        Write-ProgressLine 'Searching Entra / Intune...'
        if ($Global:CloudMode -ne 'Off' -and $Global:CloudState.CloudOk) {
            foreach ($sp in $searchPrefixes) {
                try {
                    $entraFilter = [uri]::EscapeDataString("startsWith(displayName,'$sp') and operatingSystem eq 'Windows'")
                    $entraRes = Invoke-GraphApi -Method GET -Uri "https://graph.microsoft.com/v1.0/devices?`$filter=$entraFilter&`$select=id,displayName" -ErrorAction SilentlyContinue
                    if ($entraRes.value) {
                        foreach ($ed in @($entraRes.value)) {
                            if ($ed.displayName) {
                                $key = $ed.displayName.ToUpperInvariant()
                                if (-not $empIdResults.Contains($key)) { $empIdResults[$key] = @{ Name = $ed.displayName; Sources = [System.Collections.Generic.List[string]]::new() } }
                                if (-not $empIdResults[$key].Sources.Contains('Entra')) { $empIdResults[$key].Sources.Add('Entra') }
                            }
                        }
                    }
                }
                catch {
                    Write-AdminTaskLog -Task $taskName -ComputerName $empIdUpper -Target 'Entra prefix' -Result 'FAIL' -Detail $_.Exception.Message
                }
            }

            # Intune prefix search
            foreach ($sp in $searchPrefixes) {
                try {
                    $mdFilter = [uri]::EscapeDataString("startsWith(deviceName,'$sp') and (operatingSystem eq 'Windows')")
                    $mdRes = Invoke-GraphApi -Method GET -Uri "https://graph.microsoft.com/v1.0/deviceManagement/managedDevices?`$filter=$mdFilter&`$select=id,deviceName" -ErrorAction SilentlyContinue
                    if ($mdRes.value) {
                        foreach ($md in @($mdRes.value)) {
                            if ($md.deviceName) {
                                $key = $md.deviceName.ToUpperInvariant()
                                if (-not $empIdResults.Contains($key)) { $empIdResults[$key] = @{ Name = $md.deviceName; Sources = [System.Collections.Generic.List[string]]::new() } }
                                if (-not $empIdResults[$key].Sources.Contains('Intune')) { $empIdResults[$key].Sources.Add('Intune') }
                            }
                        }
                    }
                }
                catch {
                    Write-AdminTaskLog -Task $taskName -ComputerName $empIdUpper -Target 'Intune prefix' -Result 'FAIL' -Detail $_.Exception.Message
                }
            }
        }

        Write-ProgressLine -Clear
        # Resolve user display name for header
        $empPersonInfo = Resolve-UserDisplayInfo -EmployeeId $empIdUpper -Config $config -Credential $credential
        $empPersonName = if ($empPersonInfo) { $empPersonInfo.DisplayName } else { $null }

        if ($empIdResults.Count -eq 0) {
            Write-Host ''
            $noResultMsg = "No computers found for employee ID $empIdUpper."
            if ($empPersonName) { $noResultMsg = "No computers found for $empPersonName ($empIdUpper)." }
            Write-Centered $noResultMsg 'Yellow'
            Write-AdminTaskLog -Task $taskName -ComputerName $empIdUpper -Target 'EmpId Search' -Result 'Skip' -Detail 'No computers found'
            Write-Host (' ' * $padPrompt + $searchAgainPrompt) -ForegroundColor Gray -NoNewline
            $key = Read-KeyIncludeKeyDown; Write-Host ''
            if ($key.Key -eq 'Escape') { return }
            if (Test-KeyIsAffirmativeOrEnter -KeyInfo $key) { $searchAgain = $true } else { return }
            continue
        }

        $empIdList = @($empIdResults.Values | Sort-Object { $_.Name })

        if ($empIdList.Count -eq 1) {
            $ComputerName = $empIdList[0].Name
            Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'EmpId Search' -Result 'OK' -Detail ("Auto-selected single match for $empIdUpper")
        }
        else {
            # Show selection list with source tags
            Write-Host ''
            $headerText = if ($empPersonName) { "---  $empIdUpper ($empPersonName)  ---" } else { "---  $empIdUpper  ---" }
            Write-Centered $headerText 'Cyan'
            Write-Centered 'Select a computer to delete:' 'Cyan'
            $lineLen = [Math]::Max(52, $headerText.Length)
            Write-Centered ('=' * $lineLen) 'DarkGray'
            for ($i = 0; $i -lt $empIdList.Count; $i++) {
                $entry = $empIdList[$i]
                $sourcesText = $entry.Sources -join ', '
                $line = "{0}. {1}  ({2})" -f ($i + 1), $entry.Name, $sourcesText
                Write-Centered $line 'White'
            }
            Write-Centered ('=' * $lineLen) 'DarkGray'

            if ($empIdList.Count -le 9) {
                $choicePrompt = "Press 1-$($empIdList.Count) to select (Escape = menu): "
                $padChoice = [Math]::Max(0, [int](($width - $choicePrompt.Length) / 2))
                Write-Host (' ' * $padChoice + $choicePrompt) -ForegroundColor Cyan -NoNewline
                do {
                    $key = Read-KeyNoEcho
                    $ch = Get-KeySelectionChar -KeyInfo $key
                    if ($key.Key -eq 'Escape') { Write-Host ''; return }
                    $choiceNum = 0
                    if ([int]::TryParse($ch, [ref]$choiceNum) -and $choiceNum -ge 1 -and $choiceNum -le $empIdList.Count) {
                        Write-Host $ch
                        $ComputerName = $empIdList[$choiceNum - 1].Name
                        break
                    }
                } while ($true)
            }
            else {
                do {
                    $choicePrompt = "Enter number (1-$($empIdList.Count)): "
                    $padChoice = [Math]::Max(0, [int](($width - $choicePrompt.Length) / 2))
                    Write-Host (' ' * $padChoice + $choicePrompt) -ForegroundColor Cyan -NoNewline
                    $choiceText = Read-LineWithEscape
                    if ($null -eq $choiceText) { Write-Host ''; return }
                    Write-Host ''
                    $choiceNum = 0
                    if ([int]::TryParse($choiceText.Trim(), [ref]$choiceNum) -and $choiceNum -ge 1 -and $choiceNum -le $empIdList.Count) {
                        $ComputerName = $empIdList[$choiceNum - 1].Name
                        break
                    }
                    Write-Centered 'Invalid selection.' 'Red'
                } while ($true)
            }
            Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'EmpId Search' -Result 'OK' -Detail ("Selected from {0} matches for {1}" -f $empIdList.Count, $empIdUpper)
        }
    }
    # --- Serial-first: input doesn't match known hostname formats → try serial before name ---
    elseif (-not $preSelected -and -not $BatchMode -and $ComputerName -notmatch '^(DBGW)?(E\d{6}|TC\d{5})') {
        $serialAlreadySearched = $true
        Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Start' -Result 'OK' -Detail 'Unknown format — trying serial first'

        $serialResults = Search-SerialNumber -Serial $ComputerName -TaskName $taskName -Credential $credential

        if ($serialResults.Count -gt 0) {
            $serialList = @($serialResults.Values | Sort-Object { $_.Name })
            Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Serial Search' -Result 'OK' -Detail ("Found {0} computer(s) by serial" -f $serialList.Count)

            Write-Host ''
            $serialHeader = "---  Serial: $ComputerName  ---"
            Write-Centered $serialHeader 'Cyan'
            Write-Centered ("Found {0} computer(s) under this serial number:" -f $serialList.Count) 'Cyan'
            $lineLen = [Math]::Max(52, $serialHeader.Length)
            Write-Centered ('=' * $lineLen) 'DarkGray'
            for ($i = 0; $i -lt $serialList.Count; $i++) {
                $entry = $serialList[$i]
                $sourcesText = $entry.Sources -join ', '
                $line = "{0}. {1}  ({2})" -f ($i + 1), $entry.Name, $sourcesText
                Write-Centered $line 'White'
            }
            Write-Centered ('=' * $lineLen) 'DarkGray'
            Write-Host ''
            Write-Centered 'ALL computers listed above will be deleted from all systems.' 'Yellow'

            $serialConfirmPrompt = 'Type the serial number to confirm deletion of all: '
            Write-Host (' ' * [Math]::Max(0, [int](($width - $serialConfirmPrompt.Length) / 2)) + $serialConfirmPrompt) -ForegroundColor Cyan -NoNewline
            $serialConfirm = Read-LineWithEscape
            if ($null -eq $serialConfirm) { return }
            if ($serialConfirm.Trim() -ine $ComputerName) {
                Write-Centered 'Confirmation failed. No changes made.' 'Red'
                Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Serial Confirm' -Result 'FAIL' -Detail 'Serial mismatch'
                Write-Host (' ' * $padPrompt + $searchAgainPrompt) -ForegroundColor Gray -NoNewline
                $key = Read-KeyIncludeKeyDown; Write-Host ''
                if ($key.Key -eq 'Escape') { return }
                if (Test-KeyIsAffirmativeOrEnter -KeyInfo $key) { $searchAgain = $true } else { return }
                continue
            }

            Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Serial Confirm' -Result 'OK' -Detail ("Confirmed deletion of {0} computer(s)" -f $serialList.Count)

            $batchErrors = 0
            foreach ($entry in $serialList) {
                Write-Host ''
                Write-Centered ("--- Deleting: {0} ---" -f $entry.Name) 'Cyan'
                try {
                    Invoke-ComputerDeletion -ComputerName $entry.Name -BatchMode
                }
                catch {
                    $batchErrors++
                    Write-Centered ("Failed to process {0}: {1}" -f $entry.Name, $_.Exception.Message) 'Red'
                    Write-AdminTaskLog -Task $taskName -ComputerName $entry.Name -Target 'Serial Batch' -Result 'FAIL' -Detail $_.Exception.Message
                }
            }

            Write-Host ''
            $batchSummary = if ($batchErrors -gt 0) {
                "Serial {0}: Finished with {1} error(s) across {2} computer(s)." -f $ComputerName, $batchErrors, $serialList.Count
            } else {
                "Serial {0}: Finished deleting {1} computer(s)." -f $ComputerName, $serialList.Count
            }
            Write-Centered $batchSummary $(if ($batchErrors -gt 0) { 'Yellow' } else { 'Green' })
            Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Serial End' -Result 'OK' -Detail $batchSummary

            Write-Host (' ' * $padPrompt + $searchAgainPrompt) -ForegroundColor Gray -NoNewline
            $key = Read-KeyIncludeKeyDown; Write-Host ''
            if ($key.Key -eq 'Escape') { return }
            if (Test-KeyIsAffirmativeOrEnter -KeyInfo $key) { $searchAgain = $true } else { return }
            continue
        }
        # Serial found nothing — fall through to name-based resolution
        Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Serial Search' -Result 'Skip' -Detail 'No results by serial, trying as name'
    }
    else {
        Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Start' -Result 'OK' -Detail $(if ($preSelected) { 'Pre-selected from PC Information' } else { 'User entered name' })
    }

    # --- Resolve exact targets in each system (no changes yet) ---
    $foundInAd = $false
    $foundInSccm = $false
    $foundInEntra = $false
    $foundInIntune = $false
    $adComputer = $null
    $adChildObjects = @()
    $adChildLookupFailed = $false
    $adChildLookupError = $null
    $sccmDeleteTargets = @()
    $entraDevices = @()
    $autopilotDeviceId = $null
    $autopilotSerial = $null
    $foundInAutopilot = $false

    Write-ProgressLine 'Searching AD...'
    try {
        $params = @{
            Identity    = $ComputerName
            Server      = $config.Domain
            Properties  = 'DistinguishedName', 'ProtectedFromAccidentalDeletion'
            ErrorAction = 'Stop'
        }
        if ($credential) { $params['Credential'] = $credential }
        $adComputer = Get-ADComputer @params
        $foundInAd = $true

        try {
            $childParams = @{
                SearchBase  = $adComputer.DistinguishedName
                SearchScope = 'OneLevel'
                Filter      = '*'
                Server      = $config.Domain
                ErrorAction = 'Stop'
            }
            if ($credential) { $childParams['Credential'] = $credential }
            $adChildObjects = @(Get-ADObject @childParams | Sort-Object objectClass, Name)
        }
        catch {
            $adChildLookupFailed = $true
            $adChildLookupError = $_.Exception.Message
        }
    }
    catch { }

    Write-ProgressLine 'Searching SCCM...'
    $siteCode = $Global:SccmSiteCode
    $sccmServer = $Global:SccmSiteServer
    $adminUser = [string]$config.AdminUserName
    if ($adminUser -match '^.+\\(.+)$') { $adminUser = $Matches[1] }
    $runningAsP = ($env:USERNAME -ieq $adminUser)
    $savedLocation = (Get-Location).Path
    if ($runningAsP) {
        try {
            Set-Location "$siteCode`:"
            $cmDevices = @(Get-CMDevice -Name $ComputerName -Fast -ErrorAction SilentlyContinue)
            if ($cmDevices.Count -gt 0) {
                foreach ($cmDevice in $cmDevices) {
                    if ($null -eq $cmDevice.ResourceId) { continue }
                    $sccmDeleteTargets += [pscustomobject]@{
                        Name       = [string]$cmDevice.Name
                        ResourceId = [string]$cmDevice.ResourceId
                        Source     = 'ConfigurationManager'
                        Client     = if ($null -ne $cmDevice.Client) { [string]$cmDevice.Client } else { '' }
                        Active     = if ($null -ne $cmDevice.Active) { [string]$cmDevice.Active } else { '' }
                        Obsolete   = if ($null -ne $cmDevice.Obsolete) { [string]$cmDevice.Obsolete } else { '' }
                    }
                }
            }
        }
        catch { }
        finally {
            if ($savedLocation) { Set-Location -Path $savedLocation -ErrorAction SilentlyContinue }
        }
    }
    if ($sccmDeleteTargets.Count -eq 0 -and $siteCode -and $sccmServer) {
        try {
            $safeName = $ComputerName -replace "'", "''"
            $wmiParams = @{
                Namespace    = "root\sms\site_$siteCode"
                Query        = "SELECT * FROM SMS_R_System WHERE Name = '$safeName'"
                ComputerName = $sccmServer
                ErrorAction  = 'Stop'
            }
            if ($credential) { $wmiParams['Credential'] = $credential }
            $wmiDevices = @(Get-WmiObject @wmiParams)
            foreach ($wmi in $wmiDevices) {
                if ($null -eq $wmi.ResourceId) { continue }
                $sccmDeleteTargets += [pscustomobject]@{
                    Name       = [string]$wmi.Name
                    ResourceId = [string]$wmi.ResourceId
                    Source     = 'WMI'
                    Client     = if ($null -ne $wmi.Client) { [string]$wmi.Client } else { '' }
                    Active     = if ($null -ne $wmi.Active) { [string]$wmi.Active } else { '' }
                    Obsolete   = if ($null -ne $wmi.Obsolete) { [string]$wmi.Obsolete } else { '' }
                }
            }
        }
        catch { }
    }
    if ($sccmDeleteTargets.Count -gt 0) {
        $sccmDeleteTargets = @($sccmDeleteTargets | Sort-Object ResourceId -Unique)
        $foundInSccm = $true
    }

    if ($Global:CloudMode -ne 'Off' -and $Global:CloudState.CloudOk) {
        Write-ProgressLine 'Searching Entra...'
        try {
            $filter = [uri]::EscapeDataString("displayName eq '$($ComputerName)' and operatingSystem eq 'Windows'")
            $devices = Invoke-GraphApi -Method GET -Uri "https://graph.microsoft.com/v1.0/devices?`$filter=$filter&`$select=id,displayName,enrollmentType" -ErrorAction Stop
            if ($devices.value -and @($devices.value).Count -gt 0) {
                $entraDevices = @($devices.value)
                $foundInEntra = $true
            }
        }
        catch {
            if ($_.Exception.Message -match '403|Forbidden|Insufficient privileges') {
                Write-Centered 'Entra delete failed: admin must consent Device.ReadWrite.All for this app (Azure AD > Enterprise apps > Permissions).' 'Yellow'
            }
        }
        Write-ProgressLine 'Searching Intune...'
        try {
            $mdFilter = [uri]::EscapeDataString("deviceName eq '$($ComputerName)' and (operatingSystem eq 'Windows')")
            $mdRes = Invoke-GraphApi -Method GET -Uri "https://graph.microsoft.com/v1.0/deviceManagement/managedDevices?`$filter=$mdFilter&`$select=id,deviceName,serialNumber" -ErrorAction SilentlyContinue
            if ($mdRes.value -and @($mdRes.value).Count -gt 0) {
                $foundInIntune = $true
                $autopilotSerial = @($mdRes.value) | ForEach-Object { $_.serialNumber } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Select-Object -First 1
            }
        }
        catch { }

        # Autopilot lookup by serial number
        if (-not [string]::IsNullOrWhiteSpace($autopilotSerial)) {
            Write-ProgressLine 'Searching Autopilot...'
            try {
                $apDev = Find-AutopilotDeviceBySerial -Serial $autopilotSerial -TaskName $taskName -ComputerName $ComputerName
                if ($apDev -and $apDev.id) {
                    $autopilotDeviceId = [string]$apDev.id
                    $foundInAutopilot = $true
                }
            }
            catch {
                Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Autopilot Lookup' -Result 'FAIL' -Detail $_.Exception.Message
            }
        }
    }

    Write-ProgressLine -Clear

    $found = @()
    if ($foundInAd) { $found += 'AD' }
    if ($foundInSccm) { $found += 'SCCM' }
    if ($foundInEntra) { $found += 'Entra' }
    if ($foundInIntune) { $found += 'Intune' }
    if ($foundInAutopilot) { $found += 'Autopilot' }
    $notFound = @()
    if (-not $foundInAd) { $notFound += 'AD' }
    if (-not $foundInSccm) { $notFound += 'SCCM' }
    if ($Global:CloudMode -eq 'Off') { $notFound += 'Entra/Intune/Autopilot (cloud off)' }
    elseif (-not $Global:CloudState.CloudOk) { $notFound += 'Entra/Intune/Autopilot (offline)' }
    else {
        if (-not $foundInEntra) { $notFound += 'Entra' }
        if (-not $foundInIntune) { $notFound += 'Intune' }
        if (-not $foundInAutopilot) {
            if ([string]::IsNullOrWhiteSpace($autopilotSerial)) {
                $notFound += 'Autopilot (no serial)'
            }
            else {
                $notFound += 'Autopilot'
            }
        }
    }

    Write-Host ''
    if ($found.Count -gt 0) {
        Write-Centered ('Found in: {0}' -f ($found -join ', ')) 'Green'
    }
    if ($notFound.Count -gt 0) {
        Write-Centered ('Not found in: {0}' -f ($notFound -join ', ')) 'DarkGray'
    }
    if ($found.Count -eq 0) {
        # --- Serial number fallback for known-format names that weren't found ---
        # (skip if serial-first path already ran for this input)
        if (-not $preSelected -and -not $BatchMode -and -not $serialAlreadySearched) {
            $serialResults = Search-SerialNumber -Serial $ComputerName -TaskName $taskName -Credential $credential

            if ($serialResults.Count -gt 0) {
                $serialList = @($serialResults.Values | Sort-Object { $_.Name })
                Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Serial Search' -Result 'OK' -Detail ("Fallback: found {0} computer(s) by serial" -f $serialList.Count)

                Write-Host ''
                $serialHeader = "---  Serial: $ComputerName  ---"
                Write-Centered $serialHeader 'Cyan'
                Write-Centered ("Found {0} computer(s) under this serial number:" -f $serialList.Count) 'Cyan'
                $lineLen = [Math]::Max(52, $serialHeader.Length)
                Write-Centered ('=' * $lineLen) 'DarkGray'
                for ($i = 0; $i -lt $serialList.Count; $i++) {
                    $entry = $serialList[$i]
                    $sourcesText = $entry.Sources -join ', '
                    $line = "{0}. {1}  ({2})" -f ($i + 1), $entry.Name, $sourcesText
                    Write-Centered $line 'White'
                }
                Write-Centered ('=' * $lineLen) 'DarkGray'
                Write-Host ''
                Write-Centered 'ALL computers listed above will be deleted from all systems.' 'Yellow'

                $serialConfirmPrompt = 'Type the serial number to confirm deletion of all: '
                Write-Host (' ' * [Math]::Max(0, [int](($width - $serialConfirmPrompt.Length) / 2)) + $serialConfirmPrompt) -ForegroundColor Cyan -NoNewline
                $serialConfirm = Read-LineWithEscape
                if ($null -eq $serialConfirm) { return }
                if ($serialConfirm.Trim() -ine $ComputerName) {
                    Write-Centered 'Confirmation failed. No changes made.' 'Red'
                    Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Serial Confirm' -Result 'FAIL' -Detail 'Serial mismatch'
                    Write-Host (' ' * $padPrompt + $searchAgainPrompt) -ForegroundColor Gray -NoNewline
                    $key = Read-KeyIncludeKeyDown; Write-Host ''
                    if ($key.Key -eq 'Escape') { return }
                    if (Test-KeyIsAffirmativeOrEnter -KeyInfo $key) { $searchAgain = $true } else { return }
                    continue
                }

                Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Serial Confirm' -Result 'OK' -Detail ("Confirmed deletion of {0} computer(s)" -f $serialList.Count)

                $batchErrors = 0
                foreach ($entry in $serialList) {
                    Write-Host ''
                    Write-Centered ("--- Deleting: {0} ---" -f $entry.Name) 'Cyan'
                    try {
                        Invoke-ComputerDeletion -ComputerName $entry.Name -BatchMode
                    }
                    catch {
                        $batchErrors++
                        Write-Centered ("Failed to process {0}: {1}" -f $entry.Name, $_.Exception.Message) 'Red'
                        Write-AdminTaskLog -Task $taskName -ComputerName $entry.Name -Target 'Serial Batch' -Result 'FAIL' -Detail $_.Exception.Message
                    }
                }

                Write-Host ''
                $batchSummary = if ($batchErrors -gt 0) {
                    "Serial {0}: Finished with {1} error(s) across {2} computer(s)." -f $ComputerName, $batchErrors, $serialList.Count
                } else {
                    "Serial {0}: Finished deleting {1} computer(s)." -f $ComputerName, $serialList.Count
                }
                Write-Centered $batchSummary $(if ($batchErrors -gt 0) { 'Yellow' } else { 'Green' })
                Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Serial End' -Result 'OK' -Detail $batchSummary

                Write-Host (' ' * $padPrompt + $searchAgainPrompt) -ForegroundColor Gray -NoNewline
                $key = Read-KeyIncludeKeyDown; Write-Host ''
                if ($key.Key -eq 'Escape') { return }
                if (Test-KeyIsAffirmativeOrEnter -KeyInfo $key) { $searchAgain = $true } else { return }
                continue
            }
        }

        Write-Centered 'Computer not found in any system. No action taken.' 'Yellow'
        Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Check' -Result 'Skip' -Detail 'Not found anywhere'
        Write-Host (' ' * $padPrompt + $searchAgainPrompt) -ForegroundColor Gray -NoNewline
        $key = Read-KeyIncludeKeyDown; Write-Host ''
        if ($key.Key -eq 'Escape') { return }
        if (Test-KeyIsAffirmativeOrEnter -KeyInfo $key) { $searchAgain = $true } else { return }
        continue
    }

    $displayComputerName = if ($adComputer -and $adComputer.Name) { [string]$adComputer.Name } else { $ComputerName }
    $employeeId = Resolve-EmployeeIdFromComputerName -ComputerName $displayComputerName
    $personInfo = if ($employeeId) { Resolve-UserDisplayInfo -EmployeeId $employeeId -Config $config -Credential $credential } else { $null }
    $personDisplayName = if ($personInfo) { $personInfo.DisplayName } else { $null }

    $targets = $found -join ', '
    Write-Host ''
    if ($personDisplayName) {
        Write-Centered ("---  {0} ({1})  ---" -f $displayComputerName, $personDisplayName) 'Cyan'
    }
    else {
        Write-Centered ("---  {0}  ---" -f $displayComputerName) 'Cyan'
    }
    Write-Centered ("You are about to delete ""{0}"" from {1}." -f $displayComputerName, $targets) 'White'
    $hasPreviewContent = ($foundInAd -and $adComputer) -or ($foundInSccm -and $sccmDeleteTargets.Count -gt 0) -or ($entraDevices.Count -gt 0) -or $foundInAutopilot
    if ($hasPreviewContent) {
        Write-Centered ('=' * [Math]::Min(90, [Math]::Max(36, $displayComputerName.Length + 28))) 'DarkGray'
        Write-Centered 'Deletion preview' 'Cyan'
    }

    if ($foundInAd -and $adComputer) {
        Write-Centered ("[AD] Distinguished Name: {0}" -f $adComputer.DistinguishedName) 'White'
        Write-Centered ("[AD] Protected from accidental deletion: {0}" -f $(if ($adComputer.ProtectedFromAccidentalDeletion) { 'Yes' } else { 'No' })) 'DarkGray'
        if ($adChildLookupFailed) {
            Write-Centered ("[AD] Could not verify child objects: {0}" -f $adChildLookupError) 'Yellow'
            Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'AD Preview' -Result 'FAIL' -Detail ("Child enumeration failed: {0}" -f $adChildLookupError)
        }
        elseif ($adChildObjects.Count -eq 0) {
            Write-Centered '[AD] Child objects: none' 'DarkGray'
            Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'AD Preview' -Result 'OK' -Detail ("DN={0}; ChildObjects=0" -f $adComputer.DistinguishedName)
        }
        else {
            Write-Centered ("[AD] Child objects that will also be removed: {0}" -f $adChildObjects.Count) 'Yellow'
            foreach ($child in ($adChildObjects | Select-Object -First 8)) {
                $childName = if ([string]::IsNullOrWhiteSpace([string]$child.Name)) { $child.DistinguishedName } else { [string]$child.Name }
                Write-Centered ("[AD]  - {0}: {1}" -f [string]$child.objectClass, $childName) 'Yellow'
            }
            if ($adChildObjects.Count -gt 8) {
                Write-Centered ("[AD]  ... and {0} more child object(s)" -f ($adChildObjects.Count - 8)) 'Yellow'
            }
            Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'AD Preview' -Result 'OK' -Detail ("DN={0}; ChildObjects={1}" -f $adComputer.DistinguishedName, $adChildObjects.Count)
        }
    }

    if ($foundInSccm -and $sccmDeleteTargets.Count -gt 0) {
        Write-Centered ("[SCCM] Device record(s) that will be removed: {0}" -f $sccmDeleteTargets.Count) 'White'
        foreach ($target in ($sccmDeleteTargets | Select-Object -First 8)) {
            $extra = @()
            if (-not [string]::IsNullOrWhiteSpace($target.Client)) { $extra += ("Client={0}" -f $target.Client) }
            if (-not [string]::IsNullOrWhiteSpace($target.Active)) { $extra += ("Active={0}" -f $target.Active) }
            if (-not [string]::IsNullOrWhiteSpace($target.Obsolete)) { $extra += ("Obsolete={0}" -f $target.Obsolete) }
            $extraText = if ($extra.Count -gt 0) { '; ' + ($extra -join '; ') } else { '' }
            Write-Centered ("[SCCM]  - ResourceId={0}; Name={1}; Source={2}{3}" -f $target.ResourceId, $target.Name, $target.Source, $extraText) 'White'
        }
        if ($sccmDeleteTargets.Count -gt 8) {
            Write-Centered ("[SCCM]  ... and {0} more device record(s)" -f ($sccmDeleteTargets.Count - 8)) 'White'
        }
        Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'SCCM Preview' -Result 'OK' -Detail ("Targets={0}" -f (($sccmDeleteTargets | ForEach-Object { $_.ResourceId }) -join ','))
    }

    if ($entraDevices.Count -gt 0) {
        Write-Centered ("[Entra] Device record(s) that will be removed: {0}" -f $entraDevices.Count) 'White'
        $entraPreviewLimit = 8
        foreach ($entra in ($entraDevices | Select-Object -First $entraPreviewLimit)) {
            $entraId = [string]$entra.id
            $entraDisplay = [string]$entra.displayName
            $entraEnroll = [string]$entra.enrollmentType
            if ([string]::IsNullOrWhiteSpace($entraDisplay)) { $entraDisplay = $entraId }
            $shortId = if ($entraId.Length -gt 36) { $entraId.Substring(0, 36) + '...' } else { $entraId }
            Write-Centered ("[Entra]  - displayName={0}; id={1}; enrollmentType={2}" -f $entraDisplay, $shortId, $entraEnroll) 'White'
        }
        if ($entraDevices.Count -gt $entraPreviewLimit) {
            Write-Centered ("[Entra]  ... and {0} more device(s)" -f ($entraDevices.Count - $entraPreviewLimit)) 'White'
        }
        $entraIdsDetail = (($entraDevices | ForEach-Object { [string]$_.id }) -join ',')
        if ($entraIdsDetail.Length -gt 200) { $entraIdsDetail = $entraIdsDetail.Substring(0, 200) + '...' }
        Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Entra Preview' -Result 'OK' -Detail ("Count={0}; ids={1}" -f $entraDevices.Count, $entraIdsDetail)
    }

    if ($foundInAutopilot) {
        $shortApId = if ($autopilotDeviceId.Length -gt 36) { $autopilotDeviceId.Substring(0, 36) + '...' } else { $autopilotDeviceId }
        Write-Centered ("[Autopilot] Registration will be removed: serialNumber={0}; id={1}" -f $autopilotSerial, $shortApId) 'White'
        Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Autopilot Preview' -Result 'OK' -Detail ("serial={0}; id={1}" -f $autopilotSerial, $autopilotDeviceId)
    }

    if ($hasPreviewContent) {
        Write-Centered ('=' * [Math]::Min(90, [Math]::Max(36, $displayComputerName.Length + 28))) 'DarkGray'
    }

    if ($foundInAd -and $adChildLookupFailed) {
        Write-Centered 'AD child objects could not be verified. No changes made.' 'Red'
        Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Confirm' -Result 'FAIL' -Detail 'AD child object verification failed'
        Write-Host (' ' * $padPrompt + $searchAgainPrompt) -ForegroundColor Gray -NoNewline
        $key = Read-KeyIncludeKeyDown; Write-Host ''
        if ($key.Key -eq 'Escape') { return }
        if (Test-KeyIsAffirmativeOrEnter -KeyInfo $key) { $searchAgain = $true } else { return }
        continue
    }

    if (-not $BatchMode) {
        $confirmPrompt = 'Type the computer name again to confirm deletion: '
        Write-Host (' ' * [Math]::Max(0, [int](($width - $confirmPrompt.Length) / 2)) + $confirmPrompt) -ForegroundColor Cyan -NoNewline
        $confirm = Read-LineWithEscape
        if ($null -eq $confirm) { return }
        $confirm = $confirm.Trim()
        if ($confirm -ine $ComputerName) {
            Write-Centered 'Confirmation failed. No changes made.' 'Red'
            Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Confirm' -Result 'FAIL' -Detail 'Name mismatch'
            Write-Host (' ' * $padPrompt + $searchAgainPrompt) -ForegroundColor Gray -NoNewline
            $key = Read-KeyIncludeKeyDown; Write-Host ''
            if ($key.Key -eq 'Escape') { return }
            if (Test-KeyIsAffirmativeOrEnter -KeyInfo $key) { $searchAgain = $true } else { return }
            continue
        }
    }

    Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Confirm' -Result 'OK' -Detail $(if ($BatchMode) { 'Batch mode (serial)' } else { 'Confirmed' })

    $deleteFailed = $false

    # --- Entra (only if cloud on); do not delete if MDM is Microsoft Configuration Manager ---
    if ($Global:CloudMode -ne 'Off') {
        if (-not $Global:CloudState.CloudOk) {
            Write-Centered '[Entra] (offline)' 'DarkGray'
            Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Entra' -Result 'Skip' -Detail 'Cloud offline'
        }
        else {
            if ($entraDevices.Count -eq 0) {
                Write-Centered '[Entra] Device not found in Azure AD.' 'DarkGray'
                Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Entra' -Result 'Skip' -Detail 'Not found in AAD'
            }
            else {
                $entraRemovedCount = 0
                $entraSkippedConfigMgr = 0
                foreach ($entra in $entraDevices) {
                    $deviceId = [string]$entra.id
                    $enrollmentType = [string]$entra.enrollmentType
                    if ($enrollmentType -match 'ConfigurationManager|configurationManager|windowsCoManagement') {
                        Write-Centered ("[Entra] Skipping device id {0} (MDM is Config Manager)." -f $deviceId) 'DarkGray'
                        Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Entra' -Result 'Skip' -Detail ("id={0}; MDM is Config Manager" -f $deviceId)
                        $entraSkippedConfigMgr++
                    }
                    else {
                        try {
                            Invoke-GraphApi -Method DELETE -Uri "https://graph.microsoft.com/v1.0/devices/$deviceId" -ErrorAction Stop
                            $entraRemovedCount++
                            Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Entra' -Result 'OK' -Detail ("Deleted id={0}" -f $deviceId)
                        }
                        catch {
                            if ($_.Exception.Message -match '403|Forbidden|Insufficient privileges') {
                                Write-Centered 'Entra delete failed: admin must consent Device.ReadWrite.All for this app (Azure AD > Enterprise apps > Permissions).' 'Yellow'
                            }
                            $deleteFailed = $true
                            Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Entra' -Result 'FAIL' -Detail ("id={0}; {1}" -f $deviceId, $_.Exception.Message)
                        }
                    }
                }
                if ($entraRemovedCount -eq $entraDevices.Count) {
                    Write-Centered ("[Entra] Removed {0} device(s) from Azure AD." -f $entraRemovedCount) 'Green'
                }
                elseif ($entraRemovedCount -gt 0) {
                    Write-Centered ("[Entra] Removed {0} of {1} matching device(s)." -f $entraRemovedCount, $entraDevices.Count) 'Yellow'
                }
                else {
                    if ($entraSkippedConfigMgr -eq $entraDevices.Count) {
                        Write-Centered '[Entra] All matching devices are MDM Config Manager; none removed.' 'DarkGray'
                    }
                    else {
                        Write-Centered '[Entra] No devices were removed (errors or all skipped).' 'Red'
                    }
                }
            }
        }
    }
    else {
        Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Entra' -Result 'Skip' -Detail 'CloudMode is Off'
    }

    # --- Intune (managed device) delete; Minimal includes DeviceManagementManagedDevices.ReadWrite.All ---
    if ($Global:CloudMode -ne 'Off' -and $Global:CloudState.CloudOk) {
        try {
                $mdFilter = [uri]::EscapeDataString("deviceName eq '$($ComputerName)' and (operatingSystem eq 'Windows')")
                $mdRes = Invoke-GraphApi -Method GET -Uri "https://graph.microsoft.com/v1.0/deviceManagement/managedDevices?`$filter=$mdFilter&`$select=id,deviceName" -ErrorAction Stop
                $mdList = @($mdRes.value)
                if ($mdList.Count -eq 0) {
                    Write-Centered '[Intune] Managed device not found (or already removed).' 'DarkGray'
                    Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Intune' -Result 'Skip' -Detail 'Not in Intune'
                }
                else {
                    foreach ($md in $mdList) {
                        try {
                            Invoke-GraphApi -Method DELETE -Uri "https://graph.microsoft.com/v1.0/deviceManagement/managedDevices/$($md.id)" -ErrorAction Stop
                            Write-Centered '[Intune] Managed device removed from Intune.' 'Green'
                            Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Intune' -Result 'OK' -Detail ("Deleted managedDevice id={0}" -f $md.id)
                        }
                        catch {
                            Write-Centered "[Intune] Failed to remove: $($_.Exception.Message)" 'Red'
                            $deleteFailed = $true
                            Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Intune' -Result 'FAIL' -Detail $_.Exception.Message
                        }
                    }
                }
        }
        catch {
            Write-Centered "[Intune] (offline or error: $($_.Exception.Message))" 'Yellow'
            $deleteFailed = $true
            Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Intune' -Result 'FAIL' -Detail $_.Exception.Message
        }
    }
    else {
        Write-Centered '[Intune] (offline)' 'DarkGray'
        Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Intune' -Result 'Skip' -Detail 'Cloud offline'
    }

    # --- Autopilot registration delete ---
    if ($Global:CloudMode -ne 'Off' -and $Global:CloudState.CloudOk) {
        if ([string]::IsNullOrWhiteSpace($autopilotSerial)) {
            Write-Centered '[Autopilot] No serial number available; skipping.' 'DarkGray'
            Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Autopilot' -Result 'Skip' -Detail 'No serial number from Intune'
        }
        elseif (-not $foundInAutopilot -or [string]::IsNullOrWhiteSpace($autopilotDeviceId)) {
            Write-Centered '[Autopilot] No registration found for this serial.' 'DarkGray'
            Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Autopilot' -Result 'Skip' -Detail ("serial={0}; not registered" -f $autopilotSerial)
        }
        else {
            try {
                Invoke-GraphApi -Method DELETE -Uri "https://graph.microsoft.com/v1.0/deviceManagement/windowsAutopilotDeviceIdentities/$autopilotDeviceId" -ErrorAction Stop
                Write-Centered '[Autopilot] Device registration removed.' 'Green'
                Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Autopilot' -Result 'OK' -Detail ("Deleted id={0}; serial={1}" -f $autopilotDeviceId, $autopilotSerial)
            }
            catch {
                Write-Centered "[Autopilot] Failed to remove: $($_.Exception.Message)" 'Red'
                $deleteFailed = $true
                Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Autopilot' -Result 'FAIL' -Detail ("id={0}; {1}" -f $autopilotDeviceId, $_.Exception.Message)
            }
        }
    }
    else {
        Write-Centered '[Autopilot] (offline)' 'DarkGray'
        Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Autopilot' -Result 'Skip' -Detail 'Cloud offline'
    }

    # --- SCCM delete: CM drive when running as P, else WMI with credential ---
    $originalLocation = (Get-Location).Path
    if ($sccmDeleteTargets.Count -eq 0) {
        Write-Centered '[SCCM] Device not found.' 'DarkGray'
        Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'SCCM' -Result 'Skip' -Detail 'Not found'
    }
    else {
        $sccmRemovedCount = 0
        if ($runningAsP) {
            try {
                Set-Location "$siteCode`:"
                foreach ($target in $sccmDeleteTargets) {
                    try {
                        Remove-CMDevice -Id $target.ResourceId -Force -ErrorAction Stop
                        $sccmRemovedCount++
                        Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'SCCM' -Result 'OK' -Detail ("Removed ResourceId={0}" -f $target.ResourceId)
                    }
                    catch {
                        $deleteFailed = $true
                        Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'SCCM' -Result 'FAIL' -Detail ("ResourceId={0}; {1}" -f $target.ResourceId, $_.Exception.Message)
                    }
                }
            }
            finally {
                if ($originalLocation) { Set-Location -Path $originalLocation -ErrorAction SilentlyContinue }
            }
        }
        else {
            foreach ($target in $sccmDeleteTargets) {
                try {
                    $wmiDelParams = @{
                        Namespace    = "root\sms\site_$siteCode"
                        Query        = "SELECT * FROM SMS_R_System WHERE ResourceId = $($target.ResourceId)"
                        ComputerName = $sccmServer
                        ErrorAction  = 'Stop'
                    }
                    if ($credential) { $wmiDelParams['Credential'] = $credential }
                    $wmiObj = Get-WmiObject @wmiDelParams
                    if ($wmiObj) {
                        $wmiObj.PSBase.Delete()
                        $sccmRemovedCount++
                        Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'SCCM' -Result 'OK' -Detail ("Removed ResourceId={0} via WMI" -f $target.ResourceId)
                    }
                    else {
                        $deleteFailed = $true
                        Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'SCCM' -Result 'FAIL' -Detail ("ResourceId={0}; WMI object not found" -f $target.ResourceId)
                    }
                }
                catch {
                    $deleteFailed = $true
                    Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'SCCM' -Result 'FAIL' -Detail ("ResourceId={0}; {1}" -f $target.ResourceId, $_.Exception.Message)
                }
            }
        }
        if ($sccmRemovedCount -eq $sccmDeleteTargets.Count) {
            Write-Centered ("[SCCM] Removed {0} device record(s)." -f $sccmRemovedCount) 'Green'
        }
        elseif ($sccmRemovedCount -gt 0) {
            Write-Centered ("[SCCM] Removed {0} of {1} device record(s)." -f $sccmRemovedCount, $sccmDeleteTargets.Count) 'Yellow'
        }
        else {
            Write-Centered '[SCCM] Failed to remove device record(s).' 'Red'
            $deleteFailed = $true
        }
    }

    # --- AD ---
    try {
        $params = @{
            Identity    = $ComputerName
            Server      = $config.Domain
            Properties  = 'DistinguishedName', 'ProtectedFromAccidentalDeletion'
            ErrorAction = 'Stop'
        }
        if ($credential) {
            $params['Credential'] = $credential
        }
        $computer = Get-ADComputer @params

        if ($computer.ProtectedFromAccidentalDeletion) {
            $protectParams = @{
                Identity                        = $computer.DistinguishedName
                Server                          = $config.Domain
                ProtectedFromAccidentalDeletion = $false
                ErrorAction                     = 'Stop'
            }
            if ($credential) {
                $protectParams['Credential'] = $credential
            }
            Set-ADObject @protectParams
        }

        $disableParams = @{
            Identity    = $computer
            Server      = $config.Domain
            ErrorAction = 'Stop'
        }
        if ($credential) {
            $disableParams['Credential'] = $credential
        }
        Disable-ADAccount @disableParams

        $removeParams = @{
            Identity    = $computer.DistinguishedName
            Server      = $config.Domain
            Recursive   = $true
            Confirm     = $false
            ErrorAction = 'Stop'
        }
        if ($credential) {
            $removeParams['Credential'] = $credential
        }
        Remove-ADObject @removeParams

        Write-Centered '[AD] Computer account deleted recursively.' 'Green'
        Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'AD' -Result 'OK' -Detail 'Disabled and deleted recursively'
    }
    catch {
        $msg = $_.Exception.Message
        if ($msg -match 'Cannot find') {
            Write-Centered '[AD] Computer not found.' 'DarkGray'
            Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'AD' -Result 'Skip' -Detail 'Not found'
        }
        else {
            Write-Centered ("[AD] Failed: $msg") 'Red'
            $deleteFailed = $true
            Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'AD' -Result 'FAIL' -Detail $msg
        }
    }

    # --- Summary ---
    $summary = if ($deleteFailed) { 'Completed with errors' } else { 'Completed' }
    $endResult = if ($deleteFailed) { 'FAIL' } else { 'OK' }
    Write-Host ''
    Write-Centered $summary $(if ($summary -eq 'Completed') { 'Green' } else { 'Yellow' })
    Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'End' -Result $endResult -Detail $summary
        if ($BatchMode) {
            return
        }
        if ($preSelected) {
            Wait-KeyEnter -Prompt 'Press any key to return'
            return
        }
        Write-Host (' ' * $padPrompt + $searchAgainPrompt) -ForegroundColor Gray -NoNewline
        $key = Read-KeyIncludeKeyDown
        Write-Host ''
        if ($key.Key -eq 'Escape') { return }
        if (Test-KeyIsAffirmativeOrEnter -KeyInfo $key) { $searchAgain = $true } else { return }
    }
}
