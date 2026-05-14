<#
    PC Information - Operating system, BitLocker keys, Active Directory site, IP/MAC, Intune compliance.
#>

function Get-OSBuildLabel {
    param([int]$Build)
    $labels = @{
        19041 = '20H2';  19042 = '20H2';  19043 = '21H1';  19044 = '21H2';  19045 = '22H2'
        22000 = '21H2';  22621 = '22H2';  22622 = '22H2';  22631 = '23H2';  26100 = '24H2';  26200 = '25H2'
    }
    if ($labels.ContainsKey($Build)) { return $labels[$Build] }
    return $null
}

# Return "Windows 11" if build >= 22000, else "Windows 10" (for display when Intune sends generic "Windows").
function Get-WindowsVersionFromBuild {
    param([int]$Build)
    if ($Build -ge 22000) { return 'Windows 11' }
    return 'Windows 10'
}

# Format Intune osVersion (e.g. 10.0.26200.7623) as "Windows 11  Build 26200 (25H2)" like AD display.
function Format-IntuneOSDisplay {
    param([string]$OperatingSystem, [string]$OsVersion)
    $os = [string]$OperatingSystem
    if ([string]::IsNullOrWhiteSpace($os)) { $os = 'Windows' }
    $build = $null
    if ($OsVersion -match '(\d{5})') { $build = [int]$Matches[1] }
    if (-not $build -and $OsVersion -match '^[\d.]+\.(\d{5})') { $build = [int]$Matches[1] }
    if ($build) {
        $label = Get-OSBuildLabel -Build $build
        $win11Build = 22000
        # Derive version from build when OS string is generic (no "10" or "11")
        if ($build -ge $win11Build -and $os -match '^Windows\s*10') { $os = 'Windows 11' }
        elseif ($build -gt 0 -and $os -notmatch 'Windows\s*(10|11)') { $os = Get-WindowsVersionFromBuild -Build $build }
        if ($label) { $os += "  Build {0} ({1})" -f $build, $label }
        else { $os += "  Build {0}" -f $build }
    }
    return $os.Trim()
}

# Format model for display: avoid duplicate manufacturer, strip "Notebook PC" / "Notebook" suffix.
function Format-ModelDisplay {
    param([string]$Manufacturer, [string]$Model)
    $mfr = [string]$Manufacturer
    $mod = [string]$Model
    if ([string]::IsNullOrWhiteSpace($mod)) { return $mfr.Trim() }
    if ([string]::IsNullOrWhiteSpace($mfr)) { $display = $mod }
    elseif ($mod -imatch ('^\s*' + [regex]::Escape($mfr) + '\s+')) { $display = $mod }
    else { $display = "$mfr $mod" }
    $display = $display -replace '\s+Notebook\s+PC\s*$', ''
    $display = $display -replace '\s+Notebook\s*$', ''
    return $display.Trim()
}

function Get-OUPathFromDN {
    param([string]$DistinguishedName)
    if ([string]::IsNullOrWhiteSpace($DistinguishedName)) { return $null }
    # Strip the leading CN=... component, then collect OU components (skip DC=...).
    $parts = $DistinguishedName -split '(?<!\\),'
    $ous = New-Object System.Collections.Generic.List[string]
    foreach ($p in $parts) {
        $trimmed = $p.Trim()
        if ($trimmed -match '^OU=(.+)$') { [void]$ous.Add($Matches[1]) }
    }
    if ($ous.Count -eq 0) { return $null }
    # Reverse so the outermost OU reads first.
    $arr = $ous.ToArray()
    [array]::Reverse($arr)
    return ($arr -join ' / ')
}

function Test-HostReachable {
    param([string]$ComputerName, [int]$TimeoutMs = 500)
    if ([string]::IsNullOrWhiteSpace($ComputerName)) { return $false }
    try {
        $ping = New-Object System.Net.NetworkInformation.Ping
        $reply = $ping.Send($ComputerName, $TimeoutMs)
        return ($reply -and $reply.Status -eq 'Success')
    }
    catch { return $false }
}

function Get-PreferredMacAddresses {
    param(
        [Parameter(Mandatory)]
        [object[]]$NetworkAdapters
    )

    $physicalMacs = [System.Collections.Generic.List[string]]::new()
    $otherMacs = [System.Collections.Generic.List[string]]::new()
    $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)

    foreach ($adapter in @($NetworkAdapters)) {
        $mac = [string]$adapter.MACAddress
        if ([string]::IsNullOrWhiteSpace($mac)) { continue }

        $normalizedMac = ($mac.Trim() -replace '[^0-9A-Fa-f]', '').ToUpperInvariant()
        if ($normalizedMac.Length -ne 12 -or $normalizedMac -eq '000000000000') { continue }

        $displayMac = ($normalizedMac -replace '(.{2})(?=.)', '$1:').TrimEnd(':')
        if (-not $seen.Add($displayMac)) { continue }

        $description = [string]$adapter.Description
        if ($description -match 'virtual|vmware|hyper-v|bluetooth|loopback|tunnel|pseudo|miniport|wireless direct|vpn') {
            [void]$otherMacs.Add($displayMac)
        }
        else {
            [void]$physicalMacs.Add($displayMac)
        }
    }

    return @($physicalMacs + $otherMacs)
}

function Get-ComputerMacAddresses {
    param(
        [string]$ComputerName,
        $WmiDevice,
        [string]$SccmServer,
        [string]$SiteCode,
        [System.Management.Automation.PSCredential]$Credential
    )

    $macs = @()

    if ($WmiDevice -and $WmiDevice.ResourceId -and $SiteCode -and $SccmServer) {
        try {
            $resourceId = [int]$WmiDevice.ResourceId
            $sccmParams = @{
                Namespace    = "root\sms\site_$SiteCode"
                Query        = "SELECT MACAddress, Description, IPEnabled FROM SMS_G_System_NETWORK_ADAPTER_CONFIGURATION WHERE ResourceID = $resourceId"
                ComputerName = $SccmServer
                ErrorAction  = 'Stop'
            }
            if ($Credential) { $sccmParams['Credential'] = $Credential }
            $sccmAdapters = @(Get-WmiObject @sccmParams | Where-Object { $_.IPEnabled -or $_.MACAddress })
            $macs = @(Get-PreferredMacAddresses -NetworkAdapters $sccmAdapters)
        }
        catch { }
    }

    # Only hit the remote PC via WMI if it's actually reachable; the default WMI timeout
    # hangs for 30+ seconds on offline devices and makes the task feel slow.
    if ((-not $macs -or $macs.Count -eq 0) -and $ComputerName -and (Test-HostReachable -ComputerName $ComputerName -TimeoutMs 500)) {
        try {
            $remoteParams = @{
                Class        = 'Win32_NetworkAdapterConfiguration'
                Filter       = 'IPEnabled = True'
                ComputerName = $ComputerName
                ErrorAction  = 'Stop'
            }
            if ($Credential) { $remoteParams['Credential'] = $Credential }
            $remoteAdapters = @(Get-WmiObject @remoteParams)
            $macs = @(Get-PreferredMacAddresses -NetworkAdapters $remoteAdapters)
        }
        catch { }
    }

    return $macs
}

function Show-CompliancePolicyStates {
    param([string]$UserId, [string]$ManagedDeviceId, [int]$Width)
    if (-not $Global:CloudState.CloudOk) {
        $pad = [Math]::Max(0, [int](($Width - 20) / 2))
        Write-Host (' ' * $pad + 'Cloud offline.') -ForegroundColor DarkGray
        return
    }
    if ([string]::IsNullOrWhiteSpace($UserId) -or [string]::IsNullOrWhiteSpace($ManagedDeviceId)) {
        Write-Centered 'Device has no associated user; compliance policy details are not available.' 'DarkGray'
        return
    }
    try {
        $states = @()
        $v1Uri = "https://graph.microsoft.com/v1.0/users/$UserId/managedDevices/$ManagedDeviceId/deviceCompliancePolicyStates"
        try {
            $res = Invoke-GraphApi -Method GET -Uri $v1Uri -ErrorAction Stop
            $states = @($res.value)
        }
        catch {
            if ($_.Exception.Message -match '400|Bad Request') {
                try {
                    $betaUri = "https://graph.microsoft.com/beta/users/$UserId/managedDevices/$ManagedDeviceId/deviceCompliancePolicyStates"
                    $res = Invoke-GraphApi -Method GET -Uri $betaUri -ErrorAction Stop
                    $states = @($res.value)
                }
                catch {
                    throw
                }
            }
            else {
                throw
            }
        }
        Write-Host ''
        Write-Centered '--- Compliance policy states ---' 'Cyan'
        if ($states.Count -eq 0) {
            Write-Centered '(No policy states returned)' 'DarkGray'
            return
        }
        foreach ($ps in $states) {
            $name = [string]($ps.displayName)
            if ([string]::IsNullOrWhiteSpace($name)) { $name = '(no name)' }
            $state = [string]($ps.state)
            $policyColor = if ($state -eq 'nonCompliant') { 'Yellow' } elseif ($state -eq 'compliant') { 'Green' } else { 'White' }
            $stateText = switch -Regex ($state) { '^nonCompliant' { 'Non-compliant' }; '^compliant' { 'Compliant' }; default { $state } }
            Write-Centered ("  {0}: {1}" -f $name, $stateText) $policyColor
            $settingStates = @($ps.settingStates)
            if ($settingStates -and $settingStates.Count -gt 0) {
                foreach ($ss in $settingStates) {
                    $settingName = [string]($ss.settingName)
                    if ([string]::IsNullOrWhiteSpace($settingName)) { $settingName = [string]($ss.instanceDisplayName); if ([string]::IsNullOrWhiteSpace($settingName)) { $settingName = '(setting)' } }
                    $settingState = [string]($ss.state)
                    $settingColor = if ($settingState -eq 'nonCompliant') { 'Yellow' } elseif ($settingState -eq 'compliant') { 'Green' } else { 'White' }
                    $settingStateText = switch -Regex ($settingState) { '^nonCompliant' { 'Non-compliant' }; '^compliant' { 'Compliant' }; default { $settingState } }
                    Write-Centered ("    - {0}: {1}" -f $settingName, $settingStateText) $settingColor
                }
            }
        }
    }
    catch {
        Write-AdminTaskLog -Task 'PC Information' -ComputerName 'N/A' -Target 'ComplianceDetails' -Result 'FAIL' -Detail $_.Exception.Message
        $errMsg = $_.Exception.Message
        $is403 = $errMsg -match '403|Forbidden|Insufficient privileges'
        $is400 = $errMsg -match '400|Bad Request'
        if ($is403) {
            $msg = 'Permission denied. Could not load compliance policy details.'
            $pad = [Math]::Max(0, [int](($Width - $msg.Length) / 2))
            Write-Host (' ' * $pad + $msg) -ForegroundColor Yellow
            $hint = 'DeviceManagementConfiguration.Read.All and DeviceManagementManagedDevices.Read.All must be granted to the app.'
            $padH = [Math]::Max(0, [int](($Width - $hint.Length) / 2))
            Write-Host (' ' * $padH + $hint) -ForegroundColor DarkGray
            $hint2 = 'Azure AD > Enterprise applications > [your app] > Permissions.'
            $padH2 = [Math]::Max(0, [int](($Width - $hint2.Length) / 2))
            Write-Host (' ' * $padH2 + $hint2) -ForegroundColor DarkGray
        }
        elseif ($is400) {
            $msg = 'Could not load compliance policy details (Bad Request 400).'
            $pad = [Math]::Max(0, [int](($Width - $msg.Length) / 2))
            Write-Host (' ' * $pad + $msg) -ForegroundColor Yellow
            $hint = '400 indicates an unsupported or invalid request; policy details may be available in the Intune portal.'
            $padH = [Math]::Max(0, [int](($Width - $hint.Length) / 2))
            Write-Host (' ' * $padH + $hint) -ForegroundColor DarkGray
        }
        else {
            $msg = 'Could not load compliance policy details (permission or API error).'
            $pad = [Math]::Max(0, [int](($Width - $msg.Length) / 2))
            Write-Host (' ' * $pad + $msg) -ForegroundColor Yellow
            $hint = 'DeviceManagementConfiguration.Read.All and DeviceManagementManagedDevices.Read.All must be granted to the app.'
            $padH = [Math]::Max(0, [int](($Width - $hint.Length) / 2))
            Write-Host (' ' * $padH + $hint) -ForegroundColor DarkGray
            $hint2 = 'Azure AD > Enterprise applications > [your app] > Permissions.'
            $padH2 = [Math]::Max(0, [int](($Width - $hint2.Length) / 2))
            Write-Host (' ' * $padH2 + $hint2) -ForegroundColor DarkGray
        }
    }
}

function Invoke-PCInformation {
    param([string]$ComputerName)

    $config = Get-AdminConfig
    $credential = if (-not $script:RunningAsConfigAdmin) { Get-AdminCredential } else { $null }

    if (-not $config) {
        Write-Host 'Config not found. Run first-time setup from the main menu.' -ForegroundColor Red
        Wait-KeyEnter
        return
    }

    $preSelected = -not [string]::IsNullOrWhiteSpace($ComputerName)
    $searchAgain = $true
    while ($searchAgain) {
        $searchAgain = $false
        Show-TaskScreen -Title 'PC Information' -Description 'View OS build, BitLocker keys, site/IP/MAC, Intune compliance.'

        $width = Get-ConsoleWidth
        $inputName = $null
        if ($preSelected) {
            $inputName = $ComputerName.Trim()
        }
        else {
            $promptLine = 'Computer Name: '
            $placeholderLen = 10
            $padPrompt = [Math]::Max(0, [int](($width - $promptLine.Length - $placeholderLen) / 2))
            Write-Host (' ' * $padPrompt + $promptLine) -ForegroundColor Cyan -NoNewline
            $inputName = Read-LineWithEscape
            if ($null -eq $inputName) { return }
            $inputName = $inputName.Trim()
            if ([string]::IsNullOrWhiteSpace($inputName)) {
                Write-Centered 'Computer name cannot be empty.' 'Yellow'
                $searchAgainPrompt = 'Search again? (Y / Enter) || Escape = menu '
                $padSr = [Math]::Max(0, [int](($width - $searchAgainPrompt.Length) / 2))
                Write-Host (' ' * $padSr + $searchAgainPrompt) -ForegroundColor Gray -NoNewline
                $key = Read-KeyIncludeKeyDown
                Write-Host ''
                if ($key.Key -eq 'Escape') { return }
                if (Test-KeyIsAffirmativeOrEnter -KeyInfo $key) { $searchAgain = $true } else { return }
                continue
            }
        }

    $searchPrefix = ($inputName -split '\.')[0].Trim()
    if ([string]::IsNullOrWhiteSpace($searchPrefix)) { $searchPrefix = $inputName.Trim() }

    Write-AdminTaskLog -Task 'PC Information' -ComputerName $searchPrefix -Target 'Start' -Result 'OK' -Detail $(if ($preSelected) { 'Pre-selected from Babylon' } else { 'User entered name' })

    $lineLen = 52

    function Write-CenteredLabelValue {
        param([string]$Label, [string]$Value, [string]$ValueColor = 'Green')
        $line = $Label + $Value
        $pad = [Math]::Max(0, [int](($width - $line.Length) / 2))
        Write-Host (' ' * $pad + $Label) -ForegroundColor Cyan -NoNewline
        Write-Host $Value -ForegroundColor $ValueColor
    }

    # --- AD: Search computers by prefix (NT = in AD; DBGW/Global = not in AD, we still do SCCM + Intune) ---
    Write-ProgressLine 'Searching AD...'
    $computers = @()
    $adSearchFailed = $false
    try {
        $adSearchParams = @{
            Filter      = "Name -like '$($searchPrefix -replace "'", "''")*'"
            Server      = $config.Domain
            Properties  = 'operatingSystem', 'operatingSystemVersion', 'DistinguishedName', 'LastLogonDate'
            ErrorAction = 'Stop'
        }
        if ($credential) { $adSearchParams['Credential'] = $credential }
        $computers = @(Get-ADComputer @adSearchParams)
    }
    catch {
        $adSearchFailed = $true
        Write-AdminTaskLog -Task 'PC Information' -ComputerName $searchPrefix -Target 'AD' -Result 'FAIL' -Detail $_.Exception.Message
    }

    $computer = $null
    if ($computers.Count -eq 0) {
        # Not in AD — check if input is an employee ID and search SCCM/Intune by prefix for remnants
        $isEmpIdSearch = $searchPrefix -match '^([Ee]\d{6}|[Tt][Cc]\d{5})$'
        if ($isEmpIdSearch) {
            $empIdUpper = $Matches[1].ToUpperInvariant()
            $safeEmpId = $empIdUpper -replace "'", "''"
            $discoveredNames = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
            $searchPrefixes = @($safeEmpId, ('DBGW' + $safeEmpId))

            # AD DBGW prefix search (initial AD search already tried the non-DBGW prefix)
            Write-ProgressLine 'Searching AD (DBGW)...'
            $dbgwPrefix = 'DBGW' + $safeEmpId
            try {
                $adDbgwParams = @{
                    Filter      = "Name -like '$dbgwPrefix*'"
                    Server      = $config.Domain
                    Properties  = 'operatingSystem', 'operatingSystemVersion', 'DistinguishedName', 'LastLogonDate'
                    ErrorAction = 'SilentlyContinue'
                }
                if ($credential) { $adDbgwParams['Credential'] = $credential }
                $adDbgwResults = @(Get-ADComputer @adDbgwParams)
                foreach ($c in $adDbgwResults) { if ($c.Name) { [void]$discoveredNames.Add($c.Name) } }
            }
            catch {
                Write-AdminTaskLog -Task 'PC Information' -ComputerName $empIdUpper -Target 'AD DBGW prefix' -Result 'FAIL' -Detail $_.Exception.Message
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
                        foreach ($d in $sccmResults) { if ($d.Name) { [void]$discoveredNames.Add($d.Name) } }
                    }
                    catch {
                        Write-AdminTaskLog -Task 'PC Information' -ComputerName $empIdUpper -Target 'SCCM prefix' -Result 'FAIL' -Detail $_.Exception.Message
                    }
                }
            }

            # Entra and Intune prefix search (when cloud on)
            Write-ProgressLine 'Searching Entra / Intune...'
            if ($Global:CloudMode -ne 'Off' -and $Global:CloudState.CloudOk) {
                foreach ($sp in $searchPrefixes) {
                    try {
                        $entraFilter = [uri]::EscapeDataString("startsWith(displayName,'$sp') and operatingSystem eq 'Windows'")
                        $entraRes = Invoke-GraphApi -Method GET -Uri "https://graph.microsoft.com/v1.0/devices?`$filter=$entraFilter&`$select=id,displayName" -ErrorAction SilentlyContinue
                        if ($entraRes.value) {
                            foreach ($ed in @($entraRes.value)) {
                                if ($ed.displayName) { [void]$discoveredNames.Add($ed.displayName) }
                            }
                        }
                    }
                    catch {
                        Write-AdminTaskLog -Task 'PC Information' -ComputerName $empIdUpper -Target 'Entra prefix' -Result 'FAIL' -Detail $_.Exception.Message
                    }
                }

                foreach ($sp in $searchPrefixes) {
                    try {
                        $mdFilter = [uri]::EscapeDataString("startsWith(deviceName,'$sp') and (operatingSystem eq 'Windows')")
                        $mdRes = Invoke-GraphApi -Method GET -Uri "https://graph.microsoft.com/v1.0/deviceManagement/managedDevices?`$filter=$mdFilter&`$select=id,deviceName" -ErrorAction SilentlyContinue
                        if ($mdRes.value) {
                            foreach ($md in @($mdRes.value)) {
                                if ($md.deviceName) { [void]$discoveredNames.Add($md.deviceName) }
                            }
                        }
                    }
                    catch {
                        Write-AdminTaskLog -Task 'PC Information' -ComputerName $empIdUpper -Target 'Intune prefix' -Result 'FAIL' -Detail $_.Exception.Message
                    }
                }
            }

            if ($discoveredNames.Count -gt 0) {
                $computers = @($discoveredNames | Sort-Object | ForEach-Object { [pscustomobject]@{ Name = $_ } })
                Write-AdminTaskLog -Task 'PC Information' -ComputerName $empIdUpper -Target 'EmpId Search' -Result 'OK' -Detail ("Found {0} computer(s) in SCCM/Intune" -f $computers.Count)
            }
        }

        Write-ProgressLine -Clear

        if ($computers.Count -eq 0) {
            $computer = $null
            $ComputerName = $searchPrefix
        }
        elseif ($computers.Count -eq 1) {
            $computer = $null
            $ComputerName = $computers[0].Name
        }
        else {
            # Multiple computers found in SCCM/Intune — show selection
            Write-Host ''
            Write-Centered 'Multiple computers found. Select one:' 'Cyan'
            Write-Centered ('=' * $lineLen) 'DarkGray'
            for ($i = 0; $i -lt $computers.Count; $i++) {
                $c = $computers[$i]
                $line = "{0}. {1}" -f ($i + 1), $c.Name
                Write-Centered $line 'White'
            }
            Write-Centered ('=' * $lineLen) 'DarkGray'
            if ($computers.Count -le 9) {
                $choicePrompt = "Press 1-$($computers.Count) to select (Escape = menu): "
                $padChoice = [Math]::Max(0, [int](($width - $choicePrompt.Length) / 2))
                Write-Host (' ' * $padChoice + $choicePrompt) -ForegroundColor Cyan -NoNewline
                do {
                    $key = Read-KeyNoEcho
                    $ch = Get-KeySelectionChar -KeyInfo $key
                    if ($key.Key -eq 'Escape') { Write-Host ''; return }
                    $choiceNum = 0
                    if ([int]::TryParse($ch, [ref]$choiceNum) -and $choiceNum -ge 1 -and $choiceNum -le $computers.Count) {
                        Write-Host $ch
                        $computer = $null
                        $ComputerName = $computers[$choiceNum - 1].Name
                        break
                    }
                } while ($true)
            }
            else {
                do {
                    $choicePrompt = "Enter number (1-$($computers.Count)): "
                    $padChoice = [Math]::Max(0, [int](($width - $choicePrompt.Length) / 2))
                    Write-Host (' ' * $padChoice + $choicePrompt) -ForegroundColor Cyan -NoNewline
                    $choiceText = Read-LineWithEscape
                    if ($null -eq $choiceText) { Write-Host ''; return }
                    Write-Host ''
                    $choiceNum = 0
                    if ([int]::TryParse($choiceText.Trim(), [ref]$choiceNum) -and $choiceNum -ge 1 -and $choiceNum -le $computers.Count) {
                        $computer = $null
                        $ComputerName = $computers[$choiceNum - 1].Name
                        break
                    }
                    Write-Centered 'Invalid selection.' 'Red'
                } while ($true)
            }
            Write-AdminTaskLog -Task 'PC Information' -ComputerName $ComputerName -Target 'EmpId Search' -Result 'OK' -Detail "User selected from $($computers.Count) matches"
        }
    }
    elseif ($computers.Count -eq 1) {
        $computer = $computers[0]
        $ComputerName = $computer.Name
    }
    else {
        if ($preSelected) {
            $exact = $computers | Where-Object { $_.Name -eq $searchPrefix } | Select-Object -First 1
            $computer = if ($exact) { $exact } else { $computers[0] }
            $ComputerName = $computer.Name
            Write-AdminTaskLog -Task 'PC Information' -ComputerName $ComputerName -Target 'AD' -Result 'OK' -Detail "Pre-selected from $($computers.Count) matches"
        }
        else {
            Write-Host ''
            Write-Centered 'Multiple computers found. Select one:' 'Cyan'
            Write-Centered ('=' * $lineLen) 'DarkGray'
            for ($i = 0; $i -lt $computers.Count; $i++) {
                $c = $computers[$i]
                $line = "{0}. {1}" -f ($i + 1), $c.Name
                Write-Centered $line 'White'
            }
            Write-Centered ('=' * $lineLen) 'DarkGray'
            if ($computers.Count -le 9) {
                $choicePrompt = "Press 1-$($computers.Count) to select (Escape = menu): "
                $padChoice = [Math]::Max(0, [int](($width - $choicePrompt.Length) / 2))
                Write-Host (' ' * $padChoice + $choicePrompt) -ForegroundColor Cyan -NoNewline
                do {
                    $key = Read-KeyNoEcho
                    $ch = Get-KeySelectionChar -KeyInfo $key
                    if ($key.Key -eq 'Escape') { Write-Host ''; return }
                    $choiceNum = 0
                    if ([int]::TryParse($ch, [ref]$choiceNum) -and $choiceNum -ge 1 -and $choiceNum -le $computers.Count) {
                        Write-Host $ch
                        $computer = $computers[$choiceNum - 1]
                        break
                    }
                } while ($true)
            }
            else {
                do {
                    $choicePrompt = "Enter number (1-$($computers.Count)): "
                    $padChoice = [Math]::Max(0, [int](($width - $choicePrompt.Length) / 2))
                    Write-Host (' ' * $padChoice + $choicePrompt) -ForegroundColor Cyan -NoNewline
                    $choiceText = Read-LineWithEscape
                    if ($null -eq $choiceText) { Write-Host ''; return }
                    Write-Host ''
                    $choiceNum = 0
                    if ([int]::TryParse($choiceText.Trim(), [ref]$choiceNum) -and $choiceNum -ge 1 -and $choiceNum -le $computers.Count) {
                        $computer = $computers[$choiceNum - 1]
                        break
                    }
                    Write-Centered 'Invalid selection.' 'Red'
                } while ($true)
            }
            Write-AdminTaskLog -Task 'PC Information' -ComputerName $computer.Name -Target 'AD' -Result 'OK' -Detail "User selected from $($computers.Count) matches"
        }
        $ComputerName = $computer.Name
    }

    $employeeId = Resolve-EmployeeIdFromComputerName -ComputerName $ComputerName
    $personInfo = if ($employeeId) { Resolve-UserDisplayInfo -EmployeeId $employeeId -Config $config -Credential $credential } else { $null }
    $personDisplayName = if ($personInfo) { $personInfo.DisplayName } else { $null }

    # --- SCCM: WMI by Name (use -Credential when available for no-relaunch mode) ---
    Write-ProgressLine 'Fetching SCCM details...'
    $siteCode = $Global:SccmSiteCode
    $sccmServer = $Global:SccmSiteServer
    $wmiDevice = $null
    try {
        $safeName = $ComputerName -replace "'", "''"
        $wmiParams = @{
            Namespace    = "root\sms\site_$siteCode"
            Query        = "SELECT * FROM SMS_R_System WHERE Name = '$safeName'"
            ComputerName = $sccmServer
            ErrorAction  = 'Stop'
        }
        if ($credential) { $wmiParams['Credential'] = $credential }
        $wmiResult = Get-WmiObject @wmiParams
        if ($wmiResult) { $wmiDevice = $wmiResult | Select-Object -First 1 }
    }
    catch { }

    $displayName = $ComputerName

    # For DBGW (not in AD): get Intune managed device early so we can show OS from Intune instead of SCCM
    Write-ProgressLine 'Fetching Intune details...'
    $intuneMdFirst = $null
    if (-not $computer -and $Global:CloudMode -ne 'Off' -and $Global:CloudState.CloudOk) {
        try {
            $mdFilter = [uri]::EscapeDataString("deviceName eq '$($ComputerName)' and (operatingSystem eq 'Windows')")
            $mdRes = Invoke-GraphApi -Method GET -Uri "https://graph.microsoft.com/v1.0/deviceManagement/managedDevices?`$filter=$mdFilter&`$select=id,userId,deviceName,complianceState,managementState,operatingSystem,osVersion,model,manufacturer,serialNumber" -ErrorAction SilentlyContinue
            $mdList = @($mdRes.value)
            if ($mdList.Count -gt 0) { $intuneMdFirst = $mdList[0] }
        }
        catch { }
    }

    Write-ProgressLine -Clear
    Write-Host ''
    if ($personDisplayName) {
        $headerLine = "---  {0} ({1})  ---" -f $displayName, $personDisplayName
    }
    else {
        $headerLine = "---  {0}  ---" -f $displayName
    }
    $lineLen = [Math]::Max($lineLen, $headerLine.Length)
    $pcSummaryLines = $null
    Write-Centered $headerLine 'Cyan'
    Write-Centered ('=' * $lineLen) 'DarkGray'
    if ($preSelected) {
        # Use a mutable list so additions inside helper functions persist across refresh redraws.
        $pcSummaryLines = [System.Collections.Generic.List[object]]::new()
        $pcSummaryLines.Add([pscustomobject]@{ T = $headerLine; C = 'Cyan'; L = $null; V = $null; VC = $null })
        $pcSummaryLines.Add([pscustomobject]@{ T = ('=' * $lineLen); C = 'DarkGray'; L = $null; V = $null; VC = $null })
    }
    function Add-Write-PCSummary {
        param([string]$Text, [string]$Color, [string]$Label, [string]$Value, [string]$ValueColor = 'Green')
        if ($null -ne $pcSummaryLines) {
            if ($null -ne $Label) { $pcSummaryLines.Add([pscustomobject]@{ T = $null; C = $null; L = $Label; V = $Value; VC = $ValueColor }) }
            else { $pcSummaryLines.Add([pscustomobject]@{ T = $Text; C = $Color; L = $null; V = $null; VC = $null }) }
        }
        if ($null -ne $Label) { Write-CenteredLabelValue $Label $Value $ValueColor }
        else { Write-Centered $Text $Color }
    }

    if (-not $computer) {
        if ($adSearchFailed) {
            Write-AdminTaskLog -Task 'PC Information' -ComputerName $ComputerName -Target 'AD' -Result 'FAIL' -Detail 'Search failed'
            Add-Write-PCSummary -Text '[AD] Search failed (check domain/credential).' -Color 'Yellow'
        }
        # DBGW/cloud device: no AD line; show OS from Intune first (formatted like AD: Windows 11 Build 26200 (25H2)), else SCCM
        if ($intuneMdFirst -and ($intuneMdFirst.operatingSystem -or $intuneMdFirst.osVersion)) {
            $osDisplay = Format-IntuneOSDisplay -OperatingSystem $intuneMdFirst.operatingSystem -OsVersion $intuneMdFirst.osVersion
            if ([string]::IsNullOrWhiteSpace($osDisplay)) { $osDisplay = '(not reported)' }
            Add-Write-PCSummary -Label 'Operating System: ' -Value $osDisplay
        }
        elseif ($wmiDevice -and $wmiDevice.OperatingSystemNameandVersion) {
            Add-Write-PCSummary -Label 'Operating System: ' -Value $wmiDevice.OperatingSystemNameandVersion
        }
        # Model and serial from Intune when available (DBGW path)
        if ($intuneMdFirst) {
            $modelVal = Format-ModelDisplay -Manufacturer $intuneMdFirst.manufacturer -Model $intuneMdFirst.model
            if ($modelVal) { Add-Write-PCSummary -Label 'Model: ' -Value $modelVal }
            if ($intuneMdFirst.serialNumber) { Add-Write-PCSummary -Label 'Serial number: ' -Value $intuneMdFirst.serialNumber } else { Add-Write-PCSummary -Label 'Serial number: ' -Value '(not reported)' -ValueColor 'DarkGray' }
        }
    }
    else {
        Write-AdminTaskLog -Task 'PC Information' -ComputerName $displayName -Target 'AD' -Result 'OK' -Detail 'Found'
        $os = $computer.operatingSystem
        $osVerRaw = $computer.operatingSystemVersion
        $build = $null
        if ($osVerRaw -match '\((\d{5})\)') { $build = [int]$Matches[1] }
        if ($os -or $build) {
            $osDisplay = if ($os) { $os } else { 'Windows' }
            if ($build) {
                $label = Get-OSBuildLabel -Build $build
                if ($label) { $osDisplay += "  Build {0} ({1})" -f $build, $label }
                else { $osDisplay += "  Build {0}" -f $build }
            }
            Add-Write-PCSummary -Label 'Operating System: ' -Value $osDisplay
        }
        else {
            Add-Write-PCSummary -Label 'Operating System: ' -Value '(not reported)' -ValueColor 'DarkGray'
        }

        $ouPath = Get-OUPathFromDN -DistinguishedName $computer.DistinguishedName
        if ($ouPath) {
            Add-Write-PCSummary -Label 'OU: ' -Value $ouPath
        }
    }

    $macAddresses = @(Get-ComputerMacAddresses -ComputerName $ComputerName -WmiDevice $wmiDevice -SccmServer $sccmServer -SiteCode $siteCode -Credential $credential)

    if (-not $wmiDevice) {
        Write-AdminTaskLog -Task 'PC Information' -ComputerName $ComputerName -Target 'SCCM' -Result 'Skip' -Detail 'Device not found'
        Add-Write-PCSummary -Text 'SCCM: Device not found.' -Color 'DarkGray'
    }
    else {
        Write-AdminTaskLog -Task 'PC Information' -ComputerName $ComputerName -Target 'SCCM' -Result 'OK' -Detail 'Site and IP displayed'
        # Site only for AD computers; skip for DBGW (cloud-only)
        if ($computer) {
            $adSiteName = $wmiDevice.ADSiteName
            if ($adSiteName) {
                Add-Write-PCSummary -Label 'Site: ' -Value $adSiteName
            }
            else {
                Add-Write-PCSummary -Label 'Site: ' -Value '(not available)' -ValueColor 'DarkGray'
            }
        }
        $ipAddrs = $wmiDevice.IPAddresses
        if ($ipAddrs -is [string]) { $ipAddrs = @($ipAddrs) }
        $ipDisplay = $null
        if ($ipAddrs -and @($ipAddrs).Count -gt 0) {
            $firstIp = @($ipAddrs) | Where-Object { $_ -and $_ -match '^\d+\.\d+\.\d+\.\d+$' } | Select-Object -First 1
            if ($firstIp) { $ipDisplay = $firstIp }
        }
        if (-not $ipDisplay -and $ipAddrs -and @($ipAddrs).Count -gt 0) { $ipDisplay = @($ipAddrs)[0] }
        if ($ipDisplay) { Add-Write-PCSummary -Label 'IP Address: ' -Value $ipDisplay } else { Add-Write-PCSummary -Label 'IP Address: ' -Value '(not available)' -ValueColor 'DarkGray' }
    }

    if ($macAddresses -and $macAddresses.Count -gt 0) {
        $macDisplay = if ($macAddresses.Count -gt 2) { ($macAddresses[0..1] -join ', ') + ', ...' } else { $macAddresses -join ', ' }
        Add-Write-PCSummary -Label 'MAC Address: ' -Value $macDisplay
        Write-AdminTaskLog -Task 'PC Information' -ComputerName $ComputerName -Target 'MAC' -Result 'OK' -Detail ("Displayed {0} MAC address(es)" -f $macAddresses.Count)
    }
    else {
        Add-Write-PCSummary -Label 'MAC Address: ' -Value '(not available)' -ValueColor 'DarkGray'
        Write-AdminTaskLog -Task 'PC Information' -ComputerName $ComputerName -Target 'MAC' -Result 'Skip' -Detail 'No MAC address found'
    }

    # --- Intune (use early result for DBGW when available, else query) ---
    $intuneDeviceId = $null
    $intuneUserId = $null
    $intuneNonCompliant = $false  # kept for when compliance checker is re-enabled
    if ($Global:CloudMode -ne 'Off') {
        if (-not $Global:CloudState.CloudOk) {
            Add-Write-PCSummary -Label 'Intune: ' -Value '(offline)' -ValueColor 'DarkGray'
        }
        elseif ($intuneMdFirst) {
            $compliant = $intuneMdFirst.complianceState
            $intuneDeviceId = $intuneMdFirst.id
            $intuneUserId = $intuneMdFirst.userId
            $intuneNonCompliant = ($compliant -eq 'noncompliant')
            $compliantText = switch ($compliant) { 'compliant' { 'Compliant' }; 'noncompliant' { 'Non-compliant' }; default { $compliant } }
            Write-AdminTaskLog -Task 'PC Information' -ComputerName $ComputerName -Target 'Intune' -Result 'OK' -Detail $compliantText
            $color = if ($compliant -eq 'compliant') { 'Green' } else { 'Yellow' }
            Add-Write-PCSummary -Label 'Intune: ' -Value $compliantText -ValueColor $color
        }
        else {
            try {
                $mdFilter = [uri]::EscapeDataString("deviceName eq '$($ComputerName)' and (operatingSystem eq 'Windows')")
                $mdRes = Invoke-GraphApi -Method GET -Uri "https://graph.microsoft.com/v1.0/deviceManagement/managedDevices?`$filter=$mdFilter&`$select=id,userId,deviceName,complianceState,managementState,model,manufacturer,serialNumber" -ErrorAction SilentlyContinue
                $mdList = @($mdRes.value)
                if ($mdList.Count -eq 0) {
                    Write-AdminTaskLog -Task 'PC Information' -ComputerName $ComputerName -Target 'Intune' -Result 'Skip' -Detail 'Device not in Intune'
                    Add-Write-PCSummary -Label 'Intune: ' -Value 'Device not in Intune.' -ValueColor 'DarkGray'
                }
                else {
                    $md = $mdList[0]
                    $compliant = $md.complianceState
                    $intuneDeviceId = $md.id
                    $intuneUserId = $md.userId
                    $intuneNonCompliant = ($compliant -eq 'noncompliant')
                    $compliantText = switch ($compliant) { 'compliant' { 'Compliant' }; 'noncompliant' { 'Non-compliant' }; default { $compliant } }
                    Write-AdminTaskLog -Task 'PC Information' -ComputerName $ComputerName -Target 'Intune' -Result 'OK' -Detail $compliantText
                    $color = if ($compliant -eq 'compliant') { 'Green' } else { 'Yellow' }
                    Add-Write-PCSummary -Label 'Intune: ' -Value $compliantText -ValueColor $color
                    # Model and serial from Intune (AD path)
                    $modelVal = Format-ModelDisplay -Manufacturer $md.manufacturer -Model $md.model
                    if ($modelVal) { Add-Write-PCSummary -Label 'Model: ' -Value $modelVal }
                    if ($md.serialNumber) { Add-Write-PCSummary -Label 'Serial number: ' -Value $md.serialNumber } else { Add-Write-PCSummary -Label 'Serial number: ' -Value '(not reported)' -ValueColor 'DarkGray' }
                }
            }
            catch {
                Write-AdminTaskLog -Task 'PC Information' -ComputerName $ComputerName -Target 'Intune' -Result 'FAIL' -Detail $_.Exception.Message
                Add-Write-PCSummary -Label 'Intune: ' -Value '(offline)' -ValueColor 'DarkGray'
            }
        }
    }

    # --- BitLocker (below SCCM and Intune when cloud on) ---
    if ($computer) {
        $bitlockerDn = $computer.DistinguishedName
        if ([string]::IsNullOrWhiteSpace($bitlockerDn)) {
            try {
                $refetchParams = @{ Identity = $ComputerName; Server = $config.Domain; Properties = 'DistinguishedName'; ErrorAction = 'Stop' }
                if ($credential) { $refetchParams['Credential'] = $credential }
                $refetch = Get-ADComputer @refetchParams
                $bitlockerDn = $refetch.DistinguishedName
            }
            catch { $bitlockerDn = $null }
        }
        if ($bitlockerDn) {
        try {
            # Prefer the task credential, but if keys come back unreadable, retry with admin creds (AD attribute rights vary).
            $bitlockerCred = $credential
            if (-not $bitlockerCred) {
                try { $bitlockerCred = Get-AdminCredential } catch { $bitlockerCred = $null }
            }

            $bitlockerParams = @{
                Filter      = 'objectClass -eq "msFVE-RecoveryInformation"'
                SearchBase  = $bitlockerDn
                Server      = $config.Domain
                Properties  = 'msFVE-RecoveryPassword', 'whenCreated'
                ErrorAction = 'Stop'
            }
            if ($bitlockerCred) { $bitlockerParams['Credential'] = $bitlockerCred }
            $recoveryObjects = $null
            try { $recoveryObjects = Get-ADObject @bitlockerParams } catch { $recoveryObjects = $null }

            # If we found recovery objects but none have readable passwords, retry with admin creds (if different).
            $hasObjects = $recoveryObjects -and @($recoveryObjects).Count -gt 0
            $hasReadable = $false
            if ($hasObjects) {
                $hasReadable = @($recoveryObjects | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_.'msFVE-RecoveryPassword') }).Count -gt 0
            }
            if (($hasObjects -and -not $hasReadable) -or (-not $hasObjects)) {
                try {
                    $retryCred = Get-AdminCredential
                    if ($retryCred) {
                        $bitlockerParams['Credential'] = $retryCred
                        $recoveryObjects = Get-ADObject @bitlockerParams
                    }
                }
                catch { }
            }
            if ($recoveryObjects -and @($recoveryObjects).Count -gt 0) {
                $sorted = @($recoveryObjects) | Sort-Object { $_.whenCreated } -Descending
                $keyCount = @($sorted).Count
                Write-AdminTaskLog -Task 'PC Information' -ComputerName $ComputerName -Target 'BitLocker' -Result 'OK' -Detail "$keyCount key(s) displayed"
                # Render header via label/value to avoid rare "blank line" rendering.
                Add-Write-PCSummary -Label 'BitLocker: ' -Value '' -ValueColor 'Cyan'
                $idx = 1
                foreach ($ro in $sorted) {
                    $recoveryKey = [string]$ro.'msFVE-RecoveryPassword'
                    if ([string]::IsNullOrWhiteSpace($recoveryKey)) {
                        $displayKey = '(not readable)'
                    }
                    else {
                        # Some hosts/AD responses can include odd non-printable chars; sanitize so UI never looks blank.
                        $displayKey = $recoveryKey.Trim() -replace '[^\x20-\x7E]', '?'
                        if ([string]::IsNullOrWhiteSpace($displayKey)) { $displayKey = '(not readable)' }
                    }
                    $date = if ($ro.whenCreated) { $ro.whenCreated.ToString('yyyy-MM-dd') } else { 'N/A' }
                    # Use label/value rendering for BitLocker lines to avoid cases where centered free text appears blank.
                    Add-Write-PCSummary -Label ("  {0}. " -f $idx) -Value ("{0}  ({1})" -f $displayKey, $date) -ValueColor 'Green'
                    $idx++
                }
            }
            else {
                Write-AdminTaskLog -Task 'PC Information' -ComputerName $ComputerName -Target 'BitLocker' -Result 'Skip' -Detail 'No recovery keys in AD'
                Add-Write-PCSummary -Label 'BitLocker: ' -Value '(no recovery keys in AD)' -ValueColor 'DarkGray'
            }
        }
        catch {
            Write-AdminTaskLog -Task 'PC Information' -ComputerName $ComputerName -Target 'BitLocker' -Result 'FAIL' -Detail $_.Exception.Message
            Add-Write-PCSummary -Label 'BitLocker: ' -Value ("(error: {0})" -f $_.Exception.Message) -ValueColor 'DarkGray'
        }
        }
        else {
            Add-Write-PCSummary -Label 'BitLocker: ' -Value '(unable to read device DN)' -ValueColor 'DarkGray'
        }
    }
    else {
        Add-Write-PCSummary -Label 'BitLocker: ' -Value '(cloud-only device; keys in Intune/Azure require BitlockerKey.Read.All consent, read-only; not Full mode)' -ValueColor 'DarkGray'
    }
    if ($Global:CloudMode -eq 'Off') {
        Add-Write-PCSummary -Label 'Intune: ' -Value '(cloud off)' -ValueColor 'DarkGray'
    }

    $canRemoteControl = $computer -and $ComputerName -notlike 'DBGW*'
    $null = $intuneNonCompliant  # reserved for when compliance checker is re-enabled
    if (-not $preSelected) {
        Write-Centered ('=' * $lineLen) 'DarkGray'
        if ($canRemoteControl) {
            Write-Centered '[R] Remote Control' 'Cyan'
        }
        if ($intuneDeviceId -and $intuneUserId) {
            Write-Centered '[C] Check what is out of compliance (unavailable)' 'DarkGray'
        }
        if ($employeeId) {
            Write-Centered '[U] User profile' 'Cyan'
        }
        else {
            Write-Centered '[U] User profile (unavailable)' 'DarkGray'
        }
        Write-Centered '[D] Delete Computer' 'Cyan'
        Write-AdminTaskLog -Task 'PC Information' -ComputerName $displayName -Target 'End' -Result 'OK' -Detail 'Displayed'
        Write-Host ''
    }
    if ($preSelected) {
        $padCont = [Math]::Max(0, [int](($width - 24) / 2))
        $firstMenuIteration = $true
        do {
            if (-not $firstMenuIteration) {
                Clear-Host
                Show-TaskScreen -Title 'PC Information' -Description 'View OS build, BitLocker keys, site/IP/MAC, Intune compliance.'
                foreach ($e in $pcSummaryLines) {
                    if ($null -ne $e.L) { Write-CenteredLabelValue $e.L $e.V $e.VC }
                    else { Write-Centered $e.T $e.C }
                }
            }
            $firstMenuIteration = $false
            Write-Centered ('=' * $lineLen) 'DarkGray'
            if ($canRemoteControl) {
                Write-Centered '[R] Remote Control' 'Cyan'
            }
            if ($intuneDeviceId -and $intuneUserId) {
                Write-Centered '[C] Check what is out of compliance (unavailable)' 'DarkGray'
            }
            if ($employeeId) {
                Write-Centered '[U] User profile' 'Cyan'
            }
            else {
                Write-Centered '[U] User profile (unavailable)' 'DarkGray'
            }
            Write-Centered '[D] Delete Computer' 'Cyan'
            Write-Host ''
            $keyPre = Read-KeyNoEcho
            $chPre = Get-KeySelectionChar -KeyInfo $keyPre
            Write-Host ''
            if ($keyPre.Key -eq 'Escape') { return }
            if ($chPre -eq 'U' -and $employeeId) {
                Write-AdminTaskLog -Task 'PC Information' -ComputerName $ComputerName -Target 'UserProfile' -Result 'OK' -Detail 'Opened in Babylon'
                $babylonScript = Join-Path $PSScriptRoot 'Babylon.ps1'
                if (Test-Path -LiteralPath $babylonScript) { . $babylonScript }
                Invoke-Babylon -Identity $employeeId
                return
            }
            if ($chPre -eq 'C') {
                # Compliance checker disabled for now (API issue); option shown grayed out
                continue
            }
            if ($chPre -eq 'D') {
                Write-AdminTaskLog -Task 'PC Information' -ComputerName $ComputerName -Target 'Delete' -Result 'OK' -Detail 'User invoked Delete'
                $delScript = Join-Path $PSScriptRoot 'Delete-a-Computer.ps1'
                if (Test-Path -LiteralPath $delScript) { . $delScript }
                Invoke-ComputerDeletion -ComputerName $ComputerName
                return
            }
            if ($chPre -eq 'R' -and $canRemoteControl) {
                $remoteControlLaunch = Open-SccmRemoteControl -ComputerName $ComputerName
                if ($remoteControlLaunch.Success) {
                    Write-AdminTaskLog -Task 'PC Information' -ComputerName $ComputerName -Target 'RemoteControl' -Result 'OK' -Detail $remoteControlLaunch.Detail
                    Write-Centered ("Remote Control launched via {0}." -f $remoteControlLaunch.LaunchSource) 'Green'
                }
                else {
                    Write-AdminTaskLog -Task 'PC Information' -ComputerName $ComputerName -Target 'RemoteControl' -Result 'FAIL' -Detail $remoteControlLaunch.Detail
                    Write-Centered 'Remote Control unavailable. Ensure SCCM Admin Console is installed and the admin credential is valid.' 'Yellow'
                }
                Write-Host (' ' * $padCont + 'Press any key to continue') -ForegroundColor Gray -NoNewline
                $null = Read-KeyNoEcho
                Write-Host ''
                continue
            }
        } while ($true)
    }
    # Only Escape, Y/Enter, or action keys (U,D,R,C) do something; other keys do nothing.
    # Don't repeat shortcut keys here (they're already listed above).
    $promptBase = 'Search again? (Y / Enter) || Escape = menu '
    $padSr = [Math]::Max(0, [int](($width - $promptBase.Length) / 2))
    # Print the prompt once; ignore invalid keys silently.
    Write-Host (' ' * $padSr + $promptBase) -ForegroundColor Gray -NoNewline
    do {
        $key = Read-KeyIncludeKeyDown
        $ch = Get-KeySelectionChar -KeyInfo $key
        if ($key.Key -eq 'Escape') { return }
        if ($ch -eq 'U' -and $employeeId) {
            Write-AdminTaskLog -Task 'PC Information' -ComputerName $ComputerName -Target 'UserProfile' -Result 'OK' -Detail 'Opened in Babylon'
            $babylonScript = Join-Path $PSScriptRoot 'Babylon.ps1'
            if (Test-Path -LiteralPath $babylonScript) { . $babylonScript }
            Invoke-Babylon -Identity $employeeId
            $searchAgain = $true
            break
        }
        if ($ch -eq 'D') {
            Write-AdminTaskLog -Task 'PC Information' -ComputerName $ComputerName -Target 'Delete' -Result 'OK' -Detail 'User invoked Delete'
            $delScript = Join-Path $PSScriptRoot 'Delete-a-Computer.ps1'
            if (Test-Path -LiteralPath $delScript) { . $delScript }
            Invoke-ComputerDeletion -ComputerName $ComputerName
            $searchAgain = $true
            break
        }
        if ($ch -eq 'C') {
            $searchAgain = $true
            break
        }
        if ($ch -eq 'R' -and $canRemoteControl) {
            $remoteControlLaunch = Open-SccmRemoteControl -ComputerName $ComputerName
            if ($remoteControlLaunch.Success) {
                Write-AdminTaskLog -Task 'PC Information' -ComputerName $ComputerName -Target 'RemoteControl' -Result 'OK' -Detail $remoteControlLaunch.Detail
                Write-Centered ("Remote Control launched via {0}." -f $remoteControlLaunch.LaunchSource) 'Green'
            }
            else {
                Write-AdminTaskLog -Task 'PC Information' -ComputerName $ComputerName -Target 'RemoteControl' -Result 'FAIL' -Detail $remoteControlLaunch.Detail
                Write-Centered 'Remote Control unavailable. Ensure SCCM Admin Console is installed and the admin credential is valid.' 'Yellow'
            }
            $padCont = [Math]::Max(0, [int](($width - 24) / 2))
            Write-Host (' ' * $padCont + 'Press any key to continue') -ForegroundColor Gray -NoNewline
            $null = Read-KeyNoEcho
            Write-Host ''
            $searchAgain = $true
            break
        }
        if (Test-KeyIsAffirmativeOrEnter -KeyInfo $key) { $searchAgain = $true; break }
        # Any other key: do nothing
    } while ($true)
    }
}
