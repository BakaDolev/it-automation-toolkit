<#
    Computer Name Finder - Suggest next name from Employee ID and device type, or list all when format is non-standard.
    Uses AD, SCCM, Entra, and Intune when available so name suggestions stay conservative and avoid collisions.
#>

function Invoke-FindComputerName {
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
        Show-TaskScreen -Title 'Computer Name Finder' -Description 'Get suggested computer name by Employee ID and device type, or list existing names.'

        $width = Get-ConsoleWidth
        $lineLen = 52

        # Common \"Search again\" prompt, kept consistent with PC Information.
        $searchPrompt = 'Search again? (Y / Enter) || Escape = menu '

        # --- Employee ID ---
        $empPrompt = 'Employee ID (e.g. E123456 or TC12345): '
        $empPlaceholderLen = 10
        $padEmp = [Math]::Max(0, [int](($width - $empPrompt.Length - $empPlaceholderLen) / 2))
        Write-Host (' ' * $padEmp + $empPrompt) -ForegroundColor Cyan -NoNewline
        $empInput = Read-LineWithEscape
        if ($null -eq $empInput) { return }
        $empInput = $empInput.Trim()
        if ([string]::IsNullOrWhiteSpace($empInput)) {
            Write-Centered 'Employee ID cannot be empty.' 'Yellow'
            $padSr = [Math]::Max(0, [int](($width - $searchPrompt.Length) / 2))
            Write-Host (' ' * $padSr + $searchPrompt) -ForegroundColor Gray -NoNewline
            $key = Read-KeyIncludeKeyDown; Write-Host ''
            if ($key.Key -eq 'Escape') { return }
            if (Test-KeyIsAffirmativeOrEnter -KeyInfo $key) { $searchAgain = $true } else { return }
            continue
        }
        $empId = $empInput.ToUpperInvariant()
        $personInfo = Resolve-UserDisplayInfo -EmployeeId $empId -Config $config -Credential $credential
        $personDisplayName = if ($personInfo) { $personInfo.DisplayName } else { $null }

        # --- Device type (single key: L/N = laptop, D = desktop; invalid keys ignored) ---
        $laptopPrompt = 'Laptop or Desktop? (L/D) '
        $padLaptop = [Math]::Max(0, [int](($width - $laptopPrompt.Length) / 2))
        Write-Host (' ' * $padLaptop + $laptopPrompt) -ForegroundColor Cyan -NoNewline
        $deviceChosen = $false
        while (-not $deviceChosen) {
            $keyDevice = Read-KeyNoEcho
            if ($keyDevice.Key -eq 'Escape') { return }
            $charDevice = Get-KeySelectionChar -KeyInfo $keyDevice
            $isLaptop = $charDevice -eq 'L' -or $charDevice -eq 'N'
            $isDesktop = $charDevice -eq 'D'
            if ($isLaptop -or $isDesktop) {
                Write-Host $charDevice
                $deviceChosen = $true
            }
        }

        # --- Network (single key: N = NT, G = Global; invalid keys ignored) ---
        $netPrompt = 'NT or Global? (N/G) '
        $padNet = [Math]::Max(0, [int](($width - $netPrompt.Length - $empPlaceholderLen) / 2))
        Write-Host (' ' * $padNet + $netPrompt) -ForegroundColor Cyan -NoNewline
        $netChosen = $false
        while (-not $netChosen) {
            $keyNet = Read-KeyNoEcho
            if ($keyNet.Key -eq 'Escape') { return }
            $charNet = Get-KeySelectionChar -KeyInfo $keyNet
            $isNT = $charNet -eq 'N'
            $isGlobal = $charNet -eq 'G'
            if ($isNT -or $isGlobal) {
                Write-Host $charNet
                $netChosen = $true
            }
        }

        $deviceType = if ($isLaptop) { 'Laptop' } else { 'Desktop' }
        $network = if ($isNT) { 'NT' } else { 'Global' }
        Write-AdminTaskLog -Task 'Computer Name Finder' -ComputerName $empId -Target 'Start' -Result 'OK' -Detail "EmployeeId=$empId Device=$deviceType Network=$network"

        # --- Build prefix and pattern ---
        $isTC = $empId.StartsWith('TC')
        $typeSuffix = if ($isLaptop) { if ($isTC) { 'NB' } else { 'N' } } else { 'D' }
        $searchPrefix = if ($isGlobal) { 'DBGW' + $empId } else { $empId }
        $patternPrefix = if ($isGlobal) { '^DBGW' } else { '^' }
        $empPattern = if ($isTC) { 'TC\d{5,6}' } else { 'E\d{5,6}' }
        $suffixPattern = [regex]::Escape($typeSuffix) + '(\d*)$'
        $strictRegex = [regex]::new($patternPrefix + $empPattern + $suffixPattern)

        # --- Collect names from every reachable system so the next suggestion stays collision-safe ---
        $deviceMap = [ordered]@{}
        function Add-ComputerSource {
            param(
                [string]$Name,
                [string]$Source
            )

            if ([string]::IsNullOrWhiteSpace($Name) -or [string]::IsNullOrWhiteSpace($Source)) {
                return
            }

            $key = $Name.ToUpperInvariant()
            if (-not $deviceMap.Contains($key)) {
                $deviceMap[$key] = @{
                    Name    = $Name
                    Sources = [System.Collections.Generic.List[string]]::new()
                }
            }

            if (-not $deviceMap[$key].Sources.Contains($Source)) {
                $deviceMap[$key].Sources.Add($Source)
            }
        }

        Write-ProgressLine 'Searching AD...'
        try {
            $adParams = @{
                Filter      = "Name -like '$($searchPrefix -replace "'", "''")*'"
                Properties  = 'Name'
                Server      = $config.Domain
                ErrorAction = 'Stop'
            }
            if ($credential) { $adParams['Credential'] = $credential }
            $computers = Get-ADComputer @adParams
            foreach ($c in @($computers)) {
                Add-ComputerSource -Name $c.Name -Source 'AD'
            }
        }
        catch {
            Write-AdminTaskLog -Task 'Computer Name Finder' -ComputerName $empId -Target 'AD' -Result 'FAIL' -Detail $_.Exception.Message
            Write-Centered ("AD search failed: {0}" -f $_.Exception.Message) 'Red'
            $padSr = [Math]::Max(0, [int](($width - $searchPrompt.Length) / 2))
            Write-Host (' ' * $padSr + $searchPrompt) -ForegroundColor Gray -NoNewline
            $key = Read-KeyIncludeKeyDown; Write-Host ''
            if ($key.Key -eq 'Escape') { return }
            if (Test-KeyIsAffirmativeOrEnter -KeyInfo $key) { $searchAgain = $true } else { return }
            continue
        }

        Write-ProgressLine 'Searching SCCM...'
        $siteCode = $Global:SccmSiteCode
        $sccmServer = $Global:SccmSiteServer
        if (-not $siteCode -or -not $sccmServer) {
            Write-AdminTaskLog -Task 'Computer Name Finder' -ComputerName $empId -Target 'SCCM' -Result 'FAIL' -Detail 'SCCM not configured'
            Write-Centered 'SCCM not configured. Cannot complete safe cross-system search.' 'Red'
            $padSr = [Math]::Max(0, [int](($width - $searchPrompt.Length) / 2))
            Write-Host (' ' * $padSr + $searchPrompt) -ForegroundColor Gray -NoNewline
            $key = Read-KeyIncludeKeyDown; Write-Host ''
            if ($key.Key -eq 'Escape') { return }
            if (Test-KeyIsAffirmativeOrEnter -KeyInfo $key) { $searchAgain = $true } else { return }
            continue
        }
        try {
            $wql = "SELECT Name FROM SMS_R_System WHERE Name LIKE '{0}%'" -f ($searchPrefix -replace "'", "''")
            $wmiParams = @{
                Namespace    = "root\sms\site_$siteCode"
                Query        = $wql
                ComputerName = $sccmServer
                ErrorAction  = 'Stop'
            }
            if ($credential) { $wmiParams['Credential'] = $credential }
            $sccmDevices = Get-WmiObject @wmiParams
            foreach ($d in @($sccmDevices)) {
                Add-ComputerSource -Name $d.Name -Source 'SCCM'
            }
        }
        catch {
            Write-AdminTaskLog -Task 'Computer Name Finder' -ComputerName $empId -Target 'SCCM' -Result 'FAIL' -Detail $_.Exception.Message
            Write-Centered ("SCCM search failed: {0}" -f $_.Exception.Message) 'Red'
            $padSr = [Math]::Max(0, [int](($width - $searchPrompt.Length) / 2))
            Write-Host (' ' * $padSr + $searchPrompt) -ForegroundColor Gray -NoNewline
            $key = Read-KeyIncludeKeyDown; Write-Host ''
            if ($key.Key -eq 'Escape') { return }
            if (Test-KeyIsAffirmativeOrEnter -KeyInfo $key) { $searchAgain = $true } else { return }
            continue
        }

        $cloudSearchWarning = $null
        if ($Global:CloudMode -eq 'Off') {
            $cloudSearchWarning = 'Cloud mode is Off, so Entra/Intune could not be checked.'
            Write-AdminTaskLog -Task 'Computer Name Finder' -ComputerName $empId -Target 'Cloud Search' -Result 'Skip' -Detail 'CloudMode=Off'
        }
        elseif (-not $Global:CloudState.CloudOk) {
            $cloudSearchWarning = 'Cloud is offline, so Entra/Intune could not be checked.'
            Write-AdminTaskLog -Task 'Computer Name Finder' -ComputerName $empId -Target 'Cloud Search' -Result 'Skip' -Detail 'Cloud not connected'
        }
        else {
            Write-ProgressLine 'Searching Entra / Intune...'
            try {
                $entraFilter = [uri]::EscapeDataString("startsWith(displayName,'$searchPrefix') and operatingSystem eq 'Windows'")
                $entraRes = Invoke-GraphApi -Method GET -Uri "https://graph.microsoft.com/v1.0/devices?`$filter=$entraFilter&`$select=id,displayName" -ErrorAction Stop
                foreach ($ed in @($entraRes.value)) {
                    Add-ComputerSource -Name $ed.displayName -Source 'Entra'
                }
            }
            catch {
                Write-AdminTaskLog -Task 'Computer Name Finder' -ComputerName $empId -Target 'Entra' -Result 'FAIL' -Detail $_.Exception.Message
                $cloudSearchWarning = 'Entra lookup failed, so the suggestion may not include all cloud-only records.'
            }

            try {
                $mdFilter = [uri]::EscapeDataString("startsWith(deviceName,'$searchPrefix') and (operatingSystem eq 'Windows')")
                $mdRes = Invoke-GraphApi -Method GET -Uri "https://graph.microsoft.com/v1.0/deviceManagement/managedDevices?`$filter=$mdFilter&`$select=id,deviceName" -ErrorAction Stop
                foreach ($md in @($mdRes.value)) {
                    Add-ComputerSource -Name $md.deviceName -Source 'Intune'
                }
            }
            catch {
                Write-AdminTaskLog -Task 'Computer Name Finder' -ComputerName $empId -Target 'Intune' -Result 'FAIL' -Detail $_.Exception.Message
                if (-not $cloudSearchWarning) {
                    $cloudSearchWarning = 'Intune lookup failed, so the suggestion may not include all cloud-managed records.'
                }
            }
        }

        Write-ProgressLine -Clear

        # --- Output ---
        Write-Host ''
        $headerLine = if ($personDisplayName) {
            "---  {0} ({1})  |  {2}  |  {3}  ---" -f $empId, $personDisplayName, $(if ($isLaptop) { 'Laptop' } else { 'Desktop' }), $(if ($isNT) { 'NT' } else { 'Global' })
        }
        else {
            "---  {0}  |  {1}  |  {2}  ---" -f $empId, $(if ($isLaptop) { 'Laptop' } else { 'Desktop' }), $(if ($isNT) { 'NT' } else { 'Global' })
        }
        $lineLen = [Math]::Max($lineLen, $headerLine.Length)
        Write-Centered $headerLine 'Cyan'
        Write-Centered ('=' * $lineLen) 'DarkGray'

        $nameList = @($deviceMap.Values | Sort-Object Name)
        if ($nameList.Count -eq 0) {
            Write-AdminTaskLog -Task 'Computer Name Finder' -ComputerName $empId -Target 'Result' -Result 'OK' -Detail 'No computers found'
            Write-Centered 'This person has no computers. No name to suggest.' 'Yellow'
            if ($cloudSearchWarning) {
                Write-Centered $cloudSearchWarning 'Yellow'
            }
            Write-Centered ('=' * $lineLen) 'DarkGray'
            Write-Host ''
            $padSr = [Math]::Max(0, [int](($width - $searchPrompt.Length) / 2))
            Write-Host (' ' * $padSr + $searchPrompt) -ForegroundColor Gray -NoNewline
            $key = Read-KeyIncludeKeyDown; Write-Host ''
            if ($key.Key -eq 'Escape') { return }
            if (Test-KeyIsAffirmativeOrEnter -KeyInfo $key) { $searchAgain = $true } else { return }
            continue
        }

        $matching = @($nameList | Where-Object { $strictRegex.IsMatch($_.Name) })
        $isDesktopType = ($typeSuffix -eq 'D')
        $maxNum = 0
        foreach ($n in $matching) {
            $m = $strictRegex.Match($n.Name)
            if ($m.Success -and $m.Groups.Count -gt 1) {
                $numStr = $m.Groups[1].Value
                $num = if ([string]::IsNullOrEmpty($numStr)) { 1 } else { [int]::Parse($numStr) }
                if ($num -gt $maxNum) { $maxNum = $num }
            }
        }
        if ($matching.Count -gt 0) {
            $nextNum = $maxNum + 1
            if ($isDesktopType) {
                $suggestedName = $searchPrefix + 'D' + [string]$nextNum
            }
            else {
                $suggestedName = $searchPrefix + $typeSuffix + $(if ($nextNum -gt 1) { [string]$nextNum } else { '' })
            }
            Write-AdminTaskLog -Task 'Computer Name Finder' -ComputerName $empId -Target 'Result' -Result 'OK' -Detail "Suggested=$suggestedName Count=$($nameList.Count)"
            Write-Centered ('Suggested name:  {0}' -f $suggestedName) 'Green'
        }
        else {
            if ($isDesktopType) {
                $suggestedName = $searchPrefix + 'D1'
            }
            else {
                $suggestedName = $searchPrefix + $typeSuffix
            }
            Write-AdminTaskLog -Task 'Computer Name Finder' -ComputerName $empId -Target 'Result' -Result 'OK' -Detail "Suggested=$suggestedName Count=$($nameList.Count)"
            Write-Centered ('Suggested name:  {0}' -f $suggestedName) 'Green'
        }

        if ($cloudSearchWarning) {
            Write-Centered $cloudSearchWarning 'Yellow'
        }
        Write-Centered ('=' * $lineLen) 'DarkGray'
        Write-Centered 'Computers found:' 'DarkCyan'
        foreach ($entry in $nameList) {
            $sources = @($entry.Sources | Sort-Object)
            $sourceDisplay = $sources -join ', '
            $hasAD = $sources -contains 'AD'
            $hasEntra = $sources -contains 'Entra'
            $line = "  {0}  ({1})" -f $entry.Name, $sourceDisplay
            $lineColor = 'DarkGray'

            if ($hasAD -xor $hasEntra) {
                $warningText = if ($hasAD) { 'warning: AD only, not Entra' } else { 'warning: Entra only, not AD' }
                $line += "  [{0}]" -f $warningText
                $lineColor = 'Yellow'
            }

            Write-Centered $line $lineColor
        }
        Write-Centered ('=' * $lineLen) 'DarkGray'
        Write-AdminTaskLog -Task 'Computer Name Finder' -ComputerName $empId -Target 'End' -Result 'OK' -Detail 'Displayed'
        Write-Host ''
        $padSr = [Math]::Max(0, [int](($width - $searchPrompt.Length) / 2))
        Write-Host (' ' * $padSr + $searchPrompt) -ForegroundColor Gray -NoNewline
        $key = Read-KeyIncludeKeyDown
        Write-Host ''
        if ($key.Key -eq 'Escape') { return }
        if (Test-KeyIsAffirmativeOrEnter -KeyInfo $key) { $searchAgain = $true } else { return }
    }
}
