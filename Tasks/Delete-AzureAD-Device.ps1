<#
    Computer MDM Deletion (Azure)
    Deletes an Entra ID (Azure AD) device object ONLY when the device's MDM authority
    is Microsoft Configuration Manager (SCCM). Refuses to delete if MDM is Intune-only.
    Use case: PC was Autopilot-enrolled by serial before a reformat; the stale Azure AD
    device object blocks re-enrollment. Safe to delete when SCCM is the MDM authority.
    Called from main.ps1 via Cloud Tools.
#>

function Invoke-DeleteAzureADDevice {

    $taskName = 'Computer MDM Deletion (Azure)'
    $config = Get-AdminConfig
    if (-not $config) {
        Write-Host 'Config not found. Run first-time setup from the main menu.' -ForegroundColor Red
        Write-AdminTaskLog -Task $taskName -ComputerName 'N/A' -Target 'N/A' -Result 'FAIL' -Detail 'Config missing'
        Wait-KeyEnter
        return
    }

    if ($Global:CloudMode -eq 'Off') {
        Write-Centered 'Cloud mode is Off. Connect to cloud first (option C from the main menu).' 'Red'
        Write-AdminTaskLog -Task $taskName -ComputerName 'N/A' -Target 'Cloud' -Result 'FAIL' -Detail 'CloudMode=Off'
        Wait-KeyEnter
        return
    }

    Disable-QuickEdit
    try {

    $searchAgain = $true
    while ($searchAgain) {
        $searchAgain = $false
        try {

        Show-TaskScreen -Title 'Computer MDM Deletion (Azure)' -Description 'Delete Entra ID device - only when MDM authority is SCCM (Configuration Manager).'
        $width = Get-ConsoleWidth
        $searchAgainPrompt = 'Search again? (Y / Enter) || Escape = menu '

        Write-Host ''
        Write-Centered '*** Deletes Entra ID device object. SCCM MDM only. ***' 'Yellow'
        Write-Host ''

        $inputPromptText = 'Computer Name: '
        $padInput = [Math]::Max(0, [int](($width - $inputPromptText.Length - 10) / 2))
        $padPrompt = [Math]::Max(0, [int](($width - $searchAgainPrompt.Length) / 2))

        Write-Host (' ' * $padInput + $inputPromptText) -ForegroundColor Cyan -NoNewline
        $inputName = Read-LineWithEscape
        if ($null -eq $inputName) { return }
        $inputName = $inputName.Trim()

        if ([string]::IsNullOrWhiteSpace($inputName)) {
            Write-Centered 'Computer name cannot be empty.' 'Yellow'
            Write-Host (' ' * $padPrompt + $searchAgainPrompt) -ForegroundColor Gray -NoNewline
            $key = Read-KeyIncludeKeyDown; Write-Host ''
            if ($key.Key -eq 'Escape') { return }
            if (Test-KeyIsAffirmativeOrEnter -KeyInfo $key) { $searchAgain = $true }
            continue
        }

        $ComputerName = ($inputName -split '\.')[0].Trim()
        Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Start' -Result 'OK' -Detail "Query started"

        # ============================================================
        # STEP 1: Look up Entra ID (Azure AD) device
        # ============================================================
        Write-Host ''
        Write-Centered '--- Entra ID Lookup ---' 'Cyan'
        Write-Centered "Searching for '$ComputerName' in Azure AD..." 'DarkGray'

        $entraDevice = $null
        $entraDeviceId = $null

        try {
            $entraFilter = "displayName eq '$ComputerName' and operatingSystem eq 'Windows'"
            $graphUri = "https://graph.microsoft.com/v1.0/devices?`$filter=$entraFilter&`$select=id,displayName,accountEnabled,registrationDateTime,managementType"
            $graphResult = Invoke-GraphApi -Method GET -Uri $graphUri -ErrorAction Stop
            $devices = $graphResult.value

            if (-not $devices -or $devices.Count -eq 0) {
                Write-Centered 'No Azure AD device found with that name.' 'Yellow'
                Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Entra' -Result 'Skip' -Detail 'Device not found in Entra'
                Write-Host ''
                Write-Host (' ' * $padPrompt + $searchAgainPrompt) -ForegroundColor Gray -NoNewline
                $key = Read-KeyIncludeKeyDown; Write-Host ''
                if ($key.Key -eq 'Escape') { return }
                if (Test-KeyIsAffirmativeOrEnter -KeyInfo $key) { $searchAgain = $true }
                continue
            }

            if ($devices.Count -gt 1) {
                Write-Centered "Found $($devices.Count) devices with that name - using most recent registration." 'Yellow'
                $devices = @($devices | Sort-Object { $_.registrationDateTime } -Descending)
            }

            $entraDevice = $devices[0]
            $entraDeviceId = $entraDevice.id

            $enabledText = if ($entraDevice.accountEnabled) { 'Enabled' } else { 'DISABLED' }
            $regDate = if ($entraDevice.registrationDateTime) { ([datetime]$entraDevice.registrationDateTime).ToString('yyyy-MM-dd HH:mm') } else { 'unknown' }
            $mgmtType = if ($entraDevice.managementType) { $entraDevice.managementType } else { 'N/A' }

            Write-Centered "Found: $($entraDevice.displayName)  |  Status: $enabledText  |  Registered: $regDate" 'White'
            Write-Centered "Entra ManagementType: $mgmtType  |  Device ID: $entraDeviceId" 'DarkGray'
            Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Entra' -Result 'OK' -Detail "Found id=$entraDeviceId enabled=$($entraDevice.accountEnabled)"
        }
        catch {
            Write-Centered "Entra lookup failed: $($_.Exception.Message)" 'Red'
            Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Entra' -Result 'FAIL' -Detail $_.Exception.Message
            Write-Host ''
            Write-Host (' ' * $padPrompt + $searchAgainPrompt) -ForegroundColor Gray -NoNewline
            $key = Read-KeyIncludeKeyDown; Write-Host ''
            if ($key.Key -eq 'Escape') { return }
            if (Test-KeyIsAffirmativeOrEnter -KeyInfo $key) { $searchAgain = $true }
            continue
        }

        # ============================================================
        # STEP 2: Check MDM authority via Intune managed devices
        # ============================================================
        Write-Host ''
        Write-Centered '--- MDM Authority Check ---' 'Cyan'
        Write-Centered "Checking Intune management record for '$ComputerName'..." 'DarkGray'

        $managementAgent = $null

        try {
            $mdFilter = "deviceName eq '$ComputerName'"
            $intuneUri = "https://graph.microsoft.com/v1.0/deviceManagement/managedDevices?`$filter=$mdFilter&`$select=id,deviceName,managementAgent,lastSyncDateTime,operatingSystem"
            $intuneResult = Invoke-GraphApi -Method GET -Uri $intuneUri -ErrorAction Stop
            $managedDevices = $intuneResult.value

            if ($managedDevices -and $managedDevices.Count -gt 0) {
                $md = $managedDevices[0]
                $managementAgent = $md.managementAgent
                $lastSync = if ($md.lastSyncDateTime) { ([datetime]$md.lastSyncDateTime).ToString('yyyy-MM-dd HH:mm') } else { 'never' }

                $agentFriendly = switch -Wildcard ($managementAgent) {
                    'configurationManagerClientMdmEnrollment' { 'Configuration Manager + MDM Enrollment (Co-managed)' }
                    'configurationManagerClientMdm'           { 'Configuration Manager + MDM (Co-managed)' }
                    'configurationManagerClient'              { 'Microsoft Configuration Manager (SCCM only)' }
                    'mdm'                                     { 'Intune MDM' }
                    'eas'                                     { 'Exchange ActiveSync' }
                    'easMdm'                                  { 'Exchange ActiveSync + MDM' }
                    default                                   { $managementAgent }
                }

                Write-Centered "MDM Authority: $agentFriendly" $(if ($managementAgent -like 'configurationManagerClient*') { 'Green' } else { 'Yellow' })
                Write-Centered "Last Sync: $lastSync" 'DarkGray'
                Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Intune' -Result 'OK' -Detail "managementAgent=$managementAgent"
            }
            else {
                Write-Centered 'No Intune managed device record found.' 'Yellow'
                Write-Centered '(Device may already be removed from Intune, or was never enrolled.)' 'DarkGray'
                Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Intune' -Result 'Skip' -Detail 'No managed device record'
            }
        }
        catch {
            Write-Centered "Intune lookup failed: $($_.Exception.Message)" 'Yellow'
            Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Intune' -Result 'FAIL' -Detail $_.Exception.Message
        }

        # ============================================================
        # STEP 3: Enforce MDM guard - refuse if not SCCM
        # ============================================================
        Write-Host ''

        $isSccmManaged = $managementAgent -like 'configurationManagerClient*'

        if ($managementAgent -and -not $isSccmManaged) {
            # MDM is known and it is NOT SCCM - hard block
            $agentFriendlyBlock = switch -Wildcard ($managementAgent) {
                'mdm'    { 'Intune MDM (cloud-only)' }
                'eas*'   { 'Exchange ActiveSync' }
                default  { $managementAgent }
            }
            Write-Centered '========================================' 'Red'
            Write-Centered 'DELETION BLOCKED' 'Red'
            Write-Centered "MDM is: $agentFriendlyBlock" 'Yellow'
            Write-Centered 'Only SCCM-managed devices may be deleted here.' 'Yellow'
            Write-Centered 'Deleting an Intune MDM device could break active management.' 'Yellow'
            Write-Centered '========================================' 'Red'
            Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Guard' -Result 'Skip' -Detail "Blocked: managementAgent=$managementAgent"
            Write-Host ''
            Write-Host (' ' * $padPrompt + $searchAgainPrompt) -ForegroundColor Gray -NoNewline
            $key = Read-KeyIncludeKeyDown; Write-Host ''
            if ($key.Key -eq 'Escape') { return }
            if (Test-KeyIsAffirmativeOrEnter -KeyInfo $key) { $searchAgain = $true }
            continue
        }

        if (-not $managementAgent) {
            # No Intune record - could go either way; warn and let user decide
            Write-Centered 'No Intune record found - MDM authority cannot be verified.' 'Yellow'
            Write-Centered 'This may be safe (old stale object) but could also be a live device.' 'Yellow'
            Write-Host ''
            $warnPrompt = 'Proceed without MDM verification? (Y = yes, N = cancel): '
            $padWarn = [Math]::Max(0, [int](($width - $warnPrompt.Length) / 2))
            Write-Host (' ' * $padWarn + $warnPrompt) -ForegroundColor Yellow -NoNewline
            do {
                $warnKey = Read-KeyNoEcho
                $warnCh = Get-KeySelectionChar -KeyInfo $warnKey
                if ($warnKey.Key -eq 'Escape' -or $warnCh -eq 'N') { Write-Host 'N'; break }
                if ($warnCh -eq 'Y') { Write-Host 'Y'; $isSccmManaged = $true; break }
            } while ($true)

            if (-not $isSccmManaged) {
                Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Guard' -Result 'Skip' -Detail 'User cancelled at no-MDM warning'
                Write-Host ''
                Write-Host (' ' * $padPrompt + $searchAgainPrompt) -ForegroundColor Gray -NoNewline
                $key = Read-KeyIncludeKeyDown; Write-Host ''
                if ($key.Key -eq 'Escape') { return }
                if (Test-KeyIsAffirmativeOrEnter -KeyInfo $key) { $searchAgain = $true }
                continue
            }
        }

        # ============================================================
        # STEP 4: Confirm deletion
        # ============================================================
        Write-Host ''
        $border = '=' * 55
        Write-Centered $border 'DarkGray'
        Write-Centered "CONFIRM DELETE - Azure AD Device Object" 'Cyan'
        Write-Centered $border 'DarkGray'
        Write-Centered "Computer:  $($entraDevice.displayName)" 'White'
        Write-Centered "Device ID: $entraDeviceId" 'DarkGray'
        $enabledLabel = if ($entraDevice.accountEnabled) { 'Enabled' } else { 'DISABLED' }
        Write-Centered "Status:    $enabledLabel" $(if ($entraDevice.accountEnabled) { 'Green' } else { 'Yellow' })
        if ($managementAgent) {
            Write-Centered "MDM:       $managementAgent (SCCM - safe to delete)" 'Green'
        }
        else {
            Write-Centered 'MDM:       Unknown (no Intune record - user override)' 'Yellow'
        }
        Write-Centered $border 'DarkGray'
        Write-Host ''
        Write-Centered 'This will DELETE the Azure AD device object only.' 'White'
        Write-Centered 'Intune/Autopilot records are NOT touched by this task.' 'DarkGray'
        Write-Host ''

        $confirmPrompt = 'Delete this Azure AD device? (Y = delete, N = cancel): '
        $padConfirm = [Math]::Max(0, [int](($width - $confirmPrompt.Length) / 2))
        Write-Host (' ' * $padConfirm + $confirmPrompt) -ForegroundColor Cyan -NoNewline
        do {
            $confirmKey = Read-KeyNoEcho
            $confirmCh = Get-KeySelectionChar -KeyInfo $confirmKey
            if ($confirmKey.Key -eq 'Escape' -or $confirmCh -eq 'N') { Write-Host 'N'; $confirmCh = 'N'; break }
            if ($confirmCh -eq 'Y') { Write-Host 'Y'; break }
        } while ($true)

        if ($confirmCh -ne 'Y') {
            Write-Centered 'Cancelled.' 'DarkGray'
            Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Delete' -Result 'Skip' -Detail 'User cancelled'
            Write-Host ''
            Write-Host (' ' * $padPrompt + $searchAgainPrompt) -ForegroundColor Gray -NoNewline
            $key = Read-KeyIncludeKeyDown; Write-Host ''
            if ($key.Key -eq 'Escape') { return }
            if (Test-KeyIsAffirmativeOrEnter -KeyInfo $key) { $searchAgain = $true }
            continue
        }

        # ============================================================
        # STEP 5: Delete the Azure AD device object
        # ============================================================
        Write-Host ''
        Write-Centered '--- Deleting Azure AD Device ---' 'Cyan'

        try {
            Invoke-GraphApi -Method DELETE -Uri "https://graph.microsoft.com/v1.0/devices/$entraDeviceId" -ErrorAction Stop
            Write-Centered "Deleted Azure AD device object for '$ComputerName'." 'Green'
            Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Delete' -Result 'OK' -Detail "Deleted Entra device id=$entraDeviceId managementAgent=$managementAgent"
        }
        catch {
            $errMsg = $_.Exception.Message
            Write-Centered ("Delete FAILED: {0}" -f $errMsg) 'Red'
            Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Delete' -Result 'FAIL' -Detail $errMsg
        }

        Write-Host ''
        Write-Host (' ' * $padPrompt + $searchAgainPrompt) -ForegroundColor Gray -NoNewline
        $key = Read-KeyIncludeKeyDown; Write-Host ''
        if ($key.Key -eq 'Escape') { return }
        if (Test-KeyIsAffirmativeOrEnter -KeyInfo $key) { $searchAgain = $true }

        } # end try
        catch {
            $errMsg = $_.Exception.Message
            Write-AdminTaskLog -Task $taskName -ComputerName $(if ($ComputerName) { $ComputerName } else { 'N/A' }) -Target 'Task' -Result 'FAIL' -Detail $errMsg
            Write-Host ''
            $shortErr = if ($errMsg.Length -gt 120) { $errMsg.Substring(0, 120) + '...' } else { $errMsg }
            Write-Centered 'An error occurred. Details have been logged.' 'Red'
            Write-Centered $shortErr 'DarkRed'
            Write-Host ''
            $padSearchAgain = [Math]::Max(0, [int](($width - $searchAgainPrompt.Length) / 2))
            Write-Host (' ' * $padSearchAgain + $searchAgainPrompt) -ForegroundColor Gray -NoNewline
            $key = Read-KeyIncludeKeyDown; Write-Host ''
            if ($key.Key -eq 'Escape') { return }
            if (Test-KeyIsAffirmativeOrEnter -KeyInfo $key) { $searchAgain = $true }
        }

    } # end while searchAgain
    } # end try
    finally {
        Restore-QuickEdit
    }
}
