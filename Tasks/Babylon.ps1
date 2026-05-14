<#
    Babylon - Search AD users by employee ID, name, email, or phone details.
    AD only. Uses Get-AdminConfig, Get-AdminCredential, Show-TaskScreen from main.ps1.
#>

if (-not $script:BabylonSearchCache) {
    $script:BabylonSearchCache = @{}
}
if (-not $script:BabylonComputerCache) {
    $script:BabylonComputerCache = @{}
}

$script:BabylonPhoneCsvPath  = '\\fileserver\IT\PhoneNumbers\phones.csv'
$script:BabylonPhoneCsvCache = $null

function Import-BabylonPhoneCsv {
    $cache = @{}
    if (Test-Path $script:BabylonPhoneCsvPath) {
        try {
            $rows = @(Import-Csv -Path $script:BabylonPhoneCsvPath -Encoding UTF8)
            foreach ($row in $rows) {
                $key = ([string]$row.EmployeeID).Trim().ToUpperInvariant()
                if ($key) { $cache[$key] = $row }
            }
        }
        catch {
            Write-AdminTaskLog -Task 'Babylon' -ComputerName 'N/A' -Target 'PhoneCsv' -Result 'Skip' -Detail ("CSV load failed: {0}" -f $_.Exception.Message)
        }
    }
    $script:BabylonPhoneCsvCache = $cache
}

function Get-BabylonCsvMobile {
    param([string]$EmployeeId)
    if ($null -eq $script:BabylonPhoneCsvCache) { Import-BabylonPhoneCsv }
    $key = $EmployeeId.Trim().ToUpperInvariant()
    if ($script:BabylonPhoneCsvCache.ContainsKey($key)) {
        $val = ([string]$script:BabylonPhoneCsvCache[$key].Mobile).Trim()
        if (-not [string]::IsNullOrWhiteSpace($val)) { return $val }
    }
    return $null
}

function Save-BabylonPhoneCsv {
    param(
        [string]$Name,
        [string]$EmployeeID,
        [string]$Mobile
    )
    $key = $EmployeeID.Trim().ToUpperInvariant()
    $newRow = [pscustomobject]@{ Name = $Name; EmployeeID = $key; Mobile = $Mobile }
    try {
        $rows = @()
        if (Test-Path $script:BabylonPhoneCsvPath) {
            $rows = @(Import-Csv -Path $script:BabylonPhoneCsvPath -Encoding UTF8)
        }
        $found = $false
        for ($i = 0; $i -lt $rows.Count; $i++) {
            if (([string]$rows[$i].EmployeeID).Trim().ToUpperInvariant() -eq $key) {
                $rows[$i] = $newRow
                $found = $true
                break
            }
        }
        if (-not $found) {
            $rows = @($rows) + @($newRow)
        }
        $rows | Export-Csv -Path $script:BabylonPhoneCsvPath -NoTypeInformation -Encoding UTF8 -Force
        Import-BabylonPhoneCsv
        return $true
    }
    catch {
        Write-AdminTaskLog -Task 'Babylon' -ComputerName $EmployeeID -Target 'PhoneCsv' -Result 'FAIL' -Detail ("CSV write failed: {0}" -f $_.Exception.Message)
        return $false
    }
}

function Get-BabylonCenteredPad {
    param(
        [int]$Width,
        [string]$Text
    )

    if ($null -eq $Text) {
        $Text = ''
    }

    return [Math]::Max(0, [int](($Width - $Text.Length) / 2))
}

function Write-BabylonCentered {
    param(
        [int]$Width,
        [string]$Text,
        [string]$Color = 'White'
    )

    $pad = Get-BabylonCenteredPad -Width $Width -Text $Text
    Write-Host (' ' * $pad + $Text) -ForegroundColor $Color
}

function Write-BabylonCenteredLabelValue {
    param(
        [int]$Width,
        [string]$Label,
        [string]$Value,
        [string]$ValueColor = 'Green'
    )

    $line = "{0}{1}" -f $Label, $Value
    $pad = Get-BabylonCenteredPad -Width $Width -Text $line
    Write-Host (' ' * $pad + $Label) -ForegroundColor Cyan -NoNewline
    Write-Host $Value -ForegroundColor $ValueColor
}

function Get-BabylonUnavailableText {
    return 'I DONT KNOW -noa'
}

function Read-BabylonSearchAgain {
    param([int]$Width)
    return (Read-SearchAgainPrompt -Width $Width)
}

function Get-BabylonNormalizedText {
    param([string]$Text)

    if ([string]::IsNullOrWhiteSpace($Text)) {
        return ''
    }

    $normalized = $Text.Trim().ToLowerInvariant()
    $normalized = $normalized -replace '[\u200e\u200f\u202a-\u202e]', ''
    $normalized = $normalized -replace '[^0-9a-zA-Z\u0590-\u05FF@._+\- ]', ' '
    $normalized = $normalized -replace '\s+', ' '
    return $normalized.Trim()
}

function Get-BabylonTokens {
    param([string]$Text)

    $normalized = Get-BabylonNormalizedText -Text $Text
    if ([string]::IsNullOrWhiteSpace($normalized)) {
        return @()
    }

    $tokens = @()
    foreach ($part in @($normalized -split '\s+')) {
        if ([string]::IsNullOrWhiteSpace($part)) { continue }
        if ($part -match '^[a-z]+(\.[a-z]+)+$') {
            foreach ($sub in @($part -split '\.')) {
                if ($sub.Length -ge 2) { $tokens += $sub }
            }
        }
        else {
            $tokens += $part
        }
    }
    return @($tokens | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
}

function Get-BabylonDigitsOnly {
    param([string]$Text)

    if ([string]::IsNullOrWhiteSpace($Text)) {
        return ''
    }

    return (($Text -replace '[^\d]', '').Trim())
}

function Get-BabylonEmployeeIdForComputerSearch {
    param([string]$EmployeeId)

    if ([string]::IsNullOrWhiteSpace($EmployeeId)) {
        return ''
    }
    $base = $EmployeeId.Trim().ToUpperInvariant()
    if ($base.EndsWith('P')) {
        $base = $base.Substring(0, $base.Length - 1)
    }
    return $base
}

function Get-BabylonComputersByEmployeeId {
    param(
        [string]$EmployeeId,
        $Config,
        [System.Management.Automation.PSCredential]$Credential
    )

    $cacheKey = if ([string]::IsNullOrWhiteSpace($EmployeeId)) { '' } else { $EmployeeId.Trim().ToUpperInvariant() }
    if ($script:BabylonComputerCache.ContainsKey($cacheKey)) {
        return $script:BabylonComputerCache[$cacheKey]
    }

    $empIdStripped = Get-BabylonEmployeeIdForComputerSearch -EmployeeId $EmployeeId
    $empIdFull = if ([string]::IsNullOrWhiteSpace($EmployeeId)) { '' } else { $EmployeeId.Trim().ToUpperInvariant() }
    $ntPrefixes = [System.Collections.Generic.List[string]]::new()
    if (-not [string]::IsNullOrWhiteSpace($empIdStripped)) {
        [void]$ntPrefixes.Add($empIdStripped)
    }
    if (-not [string]::IsNullOrWhiteSpace($empIdFull) -and $empIdFull -ne $empIdStripped) {
        [void]$ntPrefixes.Add($empIdFull)
    }
    # If ID is digits-only, add canonical computer prefix (E + 6 digits or TC + 5 digits) so we find E062006N-style names when samAccountName is stored as 062006
    $digitsOnly = Get-BabylonDigitsOnly -Text $empIdStripped
    if ($digitsOnly.Length -eq 6 -and $empIdStripped -eq $digitsOnly -and $ntPrefixes -notcontains ('E' + $digitsOnly)) {
        [void]$ntPrefixes.Add('E' + $digitsOnly)
    }
    if ($digitsOnly.Length -eq 5 -and $empIdStripped -eq $digitsOnly -and $ntPrefixes -notcontains ('TC' + $digitsOnly)) {
        [void]$ntPrefixes.Add('TC' + $digitsOnly)
    }
    # Leading-zero handling: 012345 (6 digits) → also try TC12345 (strip leading zero → 5 digits)
    if ($digitsOnly.Length -eq 6 -and $digitsOnly.StartsWith('0') -and $empIdStripped -eq $digitsOnly) {
        $stripped = $digitsOnly.TrimStart('0')
        if ($stripped.Length -eq 5 -and $ntPrefixes -notcontains ('TC' + $stripped)) {
            [void]$ntPrefixes.Add('TC' + $stripped)
        }
    }
    # Reverse: 12345 (5 digits) → also try E012345 (add leading zero → 6 digits)
    if ($digitsOnly.Length -eq 5 -and $empIdStripped -eq $digitsOnly) {
        $padded = 'E0' + $digitsOnly
        if ($ntPrefixes -notcontains $padded) {
            [void]$ntPrefixes.Add($padded)
        }
    }
    # DBGW (Global network) variants for all prefixes
    $dbgwPrefixes = [System.Collections.Generic.List[string]]::new()
    foreach ($p in $ntPrefixes) {
        $dbgwVariant = 'DBGW' + $p
        if ($ntPrefixes -notcontains $dbgwVariant) {
            [void]$dbgwPrefixes.Add($dbgwVariant)
        }
    }
    foreach ($dp in $dbgwPrefixes) { [void]$ntPrefixes.Add($dp) }

    if ($ntPrefixes.Count -eq 0) {
        return @()
    }

    if (-not $Config -or [string]::IsNullOrWhiteSpace($Config.Domain)) {
        Write-AdminTaskLog -Task 'Babylon' -ComputerName $EmployeeId -Target 'Computers' -Result 'FAIL' -Detail 'Config or Domain missing'
        return @()
    }

    # Track computers with their sources; AD computers get 'NT', DBGW get 'Global', remnants get specific system names
    $compMap = [ordered]@{} # key=name(upper), value=@{ Name=canonical; Sources=List[string] }

    # Helper to register a computer name with a source
    function Add-BabylonComputerSource {
        param([string]$Name, [string]$Source)
        $key = $Name.ToUpperInvariant()
        if (-not $compMap.Contains($key)) {
            $compMap[$key] = @{ Name = $Name; Sources = [System.Collections.Generic.List[string]]::new(); Disabled = $false }
        }
        if (-not $compMap[$key].Sources.Contains($Source)) {
            $compMap[$key].Sources.Add($Source)
        }
    }

    # NT: AD computers – one query per prefix (same format as Computer Name Finder)
    Write-ProgressLine 'Loading computers (AD)...'
    $adParamsBase = @{
        Properties  = 'Name', 'Enabled'
        Server      = $Config.Domain
        ErrorAction = 'Stop'
    }
    if ($Credential) { $adParamsBase['Credential'] = $Credential }
    $adFoundNames = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    if ($ntPrefixes.Count -gt 0) {
        try {
            $adFilters = @()
            foreach ($p in $ntPrefixes) {
                $adFilters += "Name -like '$($p -replace "'", "''")*'"
            }
            $filter = $adFilters -join ' -or '
            $ntComputers = Get-ADComputer -Filter $filter @adParamsBase
            foreach ($c in @($ntComputers)) {
                if ($c.Name) {
                    [void]$adFoundNames.Add($c.Name)
                    Add-BabylonComputerSource -Name $c.Name -Source 'AD'
                    if ($c.Enabled -eq $false) {
                        $compMap[$c.Name.ToUpperInvariant()].Disabled = $true
                    }
                }
            }
        }
        catch {
            Write-AdminTaskLog -Task 'Babylon' -ComputerName $EmployeeId -Target 'Computers-AD' -Result 'FAIL' -Detail $_.Exception.Message
        }
    }

    # SCCM computers – NT prefix (remnants) + Global (DBGW prefix)
    Write-ProgressLine 'Loading computers (SCCM)...'
    $siteCode = $Global:SccmSiteCode
    $sccmServer = $Global:SccmSiteServer
    if ($siteCode -and $sccmServer -and $ntPrefixes.Count -gt 0) {
        $wmiParamsBase = @{
            Namespace    = "root\sms\site_$siteCode"
            ComputerName = $sccmServer
            ErrorAction  = 'Stop'
        }
        if ($Credential) { $wmiParamsBase['Credential'] = $Credential }
        try {
            $sccmFilters = @()
            foreach ($p in $ntPrefixes) {
                $sccmFilters += "Name LIKE '$($p -replace "'", "''")%'"
            }
            $wql = "SELECT Name FROM SMS_R_System WHERE $($sccmFilters -join ' OR ')"
            $sccmDevices = Get-WmiObject -Query $wql @wmiParamsBase
            foreach ($d in @($sccmDevices)) {
                if ($d.Name) { Add-BabylonComputerSource -Name $d.Name -Source 'SCCM' }
            }
        }
        catch {
            Write-AdminTaskLog -Task 'Babylon' -ComputerName $EmployeeId -Target 'Computers-SCCM' -Result 'FAIL' -Detail $_.Exception.Message
        }
    }

    # Entra/Intune prefix search – finds remnants not in AD or SCCM
    Write-ProgressLine 'Loading computers (Entra / Intune)...'
    if ($Global:CloudMode -ne 'Off' -and $Global:CloudState.CloudOk -and $ntPrefixes.Count -gt 0) {
        try {
            $entraFilters = @()
            foreach ($p in $ntPrefixes) {
                $entraFilters += "startsWith(displayName,'$p')"
            }
            $entraFilterCombined = [uri]::EscapeDataString("($($entraFilters -join ' or ')) and operatingSystem eq 'Windows'")
            $entraRes = Invoke-GraphApi -Method GET -Uri "https://graph.microsoft.com/v1.0/devices?`$filter=$entraFilterCombined&`$select=id,displayName" -ErrorAction SilentlyContinue
            if ($entraRes.value) {
                foreach ($ed in @($entraRes.value)) {
                    if ($ed.displayName) {
                        Add-BabylonComputerSource -Name $ed.displayName -Source 'Entra'
                    }
                }
            }
        }
        catch {
            Write-AdminTaskLog -Task 'Babylon' -ComputerName $EmployeeId -Target 'Computers-Entra' -Result 'FAIL' -Detail $_.Exception.Message
        }
        try {
            $mdFilters = @()
            foreach ($p in $ntPrefixes) {
                $mdFilters += "startsWith(deviceName,'$p')"
            }
            $mdFilterCombined = [uri]::EscapeDataString("($($mdFilters -join ' or ')) and (operatingSystem eq 'Windows')")
            $mdRes = Invoke-GraphApi -Method GET -Uri "https://graph.microsoft.com/v1.0/deviceManagement/managedDevices?`$filter=$mdFilterCombined&`$select=id,deviceName" -ErrorAction SilentlyContinue
            if ($mdRes.value) {
                foreach ($md in @($mdRes.value)) {
                    if ($md.deviceName) {
                        Add-BabylonComputerSource -Name $md.deviceName -Source 'Intune'
                    }
                }
            }
        }
        catch {
            Write-AdminTaskLog -Task 'Babylon' -ComputerName $EmployeeId -Target 'Computers-Intune' -Result 'FAIL' -Detail $_.Exception.Message
        }
    }

    Write-ProgressLine -Clear
    # Build results: show all systems the computer exists in (AD, SCCM, Entra, Intune)
    $results = [System.Collections.Generic.List[object]]::new()
    foreach ($entry in $compMap.Values) {
        $sourceDisplay = ($entry.Sources | Sort-Object) -join ', '
        $results.Add([pscustomobject]@{ Name = $entry.Name; Source = $sourceDisplay; Disabled = $entry.Disabled })
    }

    $sorted = @($results | Sort-Object { $_.Name })
    $script:BabylonComputerCache[$cacheKey] = $sorted
    return $sorted
}

function Show-BabylonComputersList {
    param(
        $Record,
        $Config,
        [System.Management.Automation.PSCredential]$Credential
    )

    $width = Get-ConsoleWidth
    $lineLen = 56

    $computers = @(Get-BabylonComputersByEmployeeId -EmployeeId $Record.EmployeeId -Config $Config -Credential $Credential)

    Show-TaskScreen -Title 'Babylon' -Description 'Search by name, employee ID (logon/samAccountName), email, or phone.'

    $headerText = "---  Computers for {0}  ---" -f $Record.EmployeeId
    Write-BabylonCentered -Width $width -Text $headerText -Color 'Cyan'
    Write-BabylonCentered -Width $width -Text ('=' * $lineLen) -Color 'DarkGray'

    if ($computers.Count -eq 0) {
        Write-BabylonCentered -Width $width -Text 'No computers found (NT or Global).' -Color 'DarkGray'
        Write-BabylonCentered -Width $width -Text ('=' * $lineLen) -Color 'DarkGray'
        $prefixesTried = ($Record.EmployeeId, (Get-BabylonEmployeeIdForComputerSearch -EmployeeId $Record.EmployeeId)) | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Select-Object -Unique
        Write-AdminTaskLog -Task 'Babylon' -ComputerName $Record.EmployeeId -Target 'Computers' -Result 'Skip' -Detail ("No computers; prefixes tried: {0}" -f ($prefixesTried -join ', '))
        Wait-KeyEnter -Prompt 'Press any key to return to the profile'
        return
    }

    Write-AdminTaskLog -Task 'Babylon' -ComputerName $Record.EmployeeId -Target 'Computers' -Result 'OK' -Detail ("Count={0}" -f $computers.Count)
    Write-BabylonCentered -Width $width -Text 'Select a computer to view PC Information:' -Color 'Cyan'
    Write-BabylonCentered -Width $width -Text ('=' * $lineLen) -Color 'DarkGray'

    for ($i = 0; $i -lt $computers.Count; $i++) {
        $c = $computers[$i]
        $disabledTag = if ($c.Disabled) { ' DISABLED' } else { '' }
        $line = "{0}. {1}  ({2}){3}" -f ($i + 1), $c.Name, $c.Source, $disabledTag
        $color = if ($c.Disabled) { 'DarkGray' } else { 'White' }
        Write-BabylonCentered -Width $width -Text $line -Color $color
    }
    Write-BabylonCentered -Width $width -Text ('=' * $lineLen) -Color 'DarkGray'
    Write-BabylonCentered -Width $width -Text '[Enter] Back to profile    [Escape] Main Menu' -Color 'DarkGray'

    $selection = Read-BabylonNumberSelection -Width $width -Maximum $computers.Count
    if ($null -eq $selection) {
        return
    }
    if ($selection -ge 1 -and $selection -le $computers.Count) {
        $selected = $computers[$selection - 1]
        Write-AdminTaskLog -Task 'Babylon' -ComputerName $Record.EmployeeId -Target 'Computers' -Result 'OK' -Detail ("Selected {0} -> PC Information" -f $selected.Name)
        $pcInfoScript = Join-Path $PSScriptRoot 'PC-Information.ps1'
        if (Test-Path -LiteralPath $pcInfoScript) { . $pcInfoScript }
        Invoke-PCInformation -ComputerName $selected.Name
    }
}

function Get-BabylonPhoneVariants {
    param([string]$Text)

    $digits = Get-BabylonDigitsOnly -Text $Text
    $variants = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)

    if ([string]::IsNullOrWhiteSpace($digits)) {
        return @()
    }

    [void]$variants.Add($digits)

    if ($digits.StartsWith('0') -and $digits.Length -ge 2) {
        [void]$variants.Add($digits.Substring(1))
        [void]$variants.Add('972' + $digits.Substring(1))
    }

    if ($digits.StartsWith('972') -and $digits.Length -gt 3) {
        [void]$variants.Add($digits.Substring(3))
        [void]$variants.Add('0' + $digits.Substring(3))
    }

    return @($variants)
}

function Test-BabylonAllTokensMatch {
    param(
        [string[]]$Tokens,
        [string[]]$Values
    )

    if (-not $Tokens -or $Tokens.Count -eq 0) {
        return $true
    }

    $searchableValues = @($Values | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    if ($searchableValues.Count -eq 0) {
        return $false
    }

    foreach ($token in $Tokens) {
        $tokenMatched = $false
        foreach ($value in $searchableValues) {
            if ($value.Contains($token)) {
                $tokenMatched = $true
                break
            }
        }

        if (-not $tokenMatched) {
            return $false
        }
    }

    return $true
}

function ConvertTo-BabylonRtlDisplay {
    param([string]$Text)

    if ([string]::IsNullOrWhiteSpace($Text)) {
        return ''
    }

    if ($Text -match '[\u0590-\u05FF]') {
        return ([string][char]0x202B) + $Text + ([string][char]0x202C)
    }

    return $Text
}

function ConvertTo-BabylonLdapValue {
    param([string]$Value)

    if ($null -eq $Value) {
        return ''
    }

    $sb = New-Object System.Text.StringBuilder
    foreach ($ch in $Value.ToCharArray()) {
        switch ([int][char]$ch) {
            0   { [void]$sb.Append('\00') }
            40  { [void]$sb.Append('\28') }
            41  { [void]$sb.Append('\29') }
            42  { [void]$sb.Append('\2a') }
            92  { [void]$sb.Append('\5c') }
            default { [void]$sb.Append($ch) }
        }
    }

    return $sb.ToString()
}

function Get-BabylonEmployeeIdFilter {
    param([string]$Query)

    $normalized = Get-BabylonNormalizedText -Text $Query
    $digits = Get-BabylonDigitsOnly -Text $Query
    $clauses = @()

    if ($normalized -match '^[a-z]{1,3}\d+[a-z0-9]*$') {
        $escapedExact = ConvertTo-BabylonLdapValue -Value $normalized
        $clauses += "(samAccountName=$escapedExact)"
        $clauses += "(samAccountName=$escapedExact*)"
    }

    if ($digits.Length -eq 6) {
        $escapedE = ConvertTo-BabylonLdapValue -Value ('e' + $digits)
        $clauses += "(samAccountName=$escapedE)"
        $clauses += "(samAccountName=$escapedE*)"
    }

    if ($digits.Length -eq 5) {
        $escapedTc = ConvertTo-BabylonLdapValue -Value ('tc' + $digits)
        $clauses += "(samAccountName=$escapedTc)"
        $clauses += "(samAccountName=$escapedTc*)"
    }

    # Leading-zero handling: 012345 (6 digits) → also try TC12345 (strip leading zero → 5 digits)
    if ($digits.Length -eq 6 -and $digits.StartsWith('0')) {
        $strippedDigits = $digits.TrimStart('0')
        if ($strippedDigits.Length -eq 5) {
            $escapedTcStripped = ConvertTo-BabylonLdapValue -Value ('tc' + $strippedDigits)
            $clauses += "(samAccountName=$escapedTcStripped)"
            $clauses += "(samAccountName=$escapedTcStripped*)"
        }
    }

    # Reverse: 12345 (5 digits) → also try 012345 and E012345 (add leading zero → 6 digits)
    if ($digits.Length -eq 5) {
        $paddedDigits = '0' + $digits
        $escapedPadded = ConvertTo-BabylonLdapValue -Value $paddedDigits
        $clauses += "(samAccountName=$escapedPadded)"
        $clauses += "(samAccountName=$escapedPadded*)"
        $escapedEPadded = ConvertTo-BabylonLdapValue -Value ('e' + $paddedDigits)
        $clauses += "(samAccountName=$escapedEPadded)"
        $clauses += "(samAccountName=$escapedEPadded*)"
    }

    # Omit leading-wildcard (*digits*) for 5/6-digit IDs; exact+prefix above are index-friendly.

    if ($digits.Length -ge 3 -and $digits.Length -le 8 -and $digits.Length -ne 5 -and $digits.Length -ne 6) {
        $escapedDigits = ConvertTo-BabylonLdapValue -Value $digits
        $clauses += "(samAccountName=*$escapedDigits*)"
    }

    if ($normalized.Length -ge 2 -and $normalized -match '^[a-z0-9]+$') {
        $escapedNorm = ConvertTo-BabylonLdapValue -Value $normalized
        $clauses += "(samAccountName=$escapedNorm)"
        $clauses += "(samAccountName=$escapedNorm*)"
        if ($digits.Length -ne 5 -and $digits.Length -ne 6) {
            $clauses += "(samAccountName=*$escapedNorm*)"
        }
    }

    if ($clauses.Count -eq 0) {
        return $null
    }

    $uniqueClauses = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($clause in $clauses) {
        [void]$uniqueClauses.Add($clause)
    }

    return "(|{0})" -f (@($uniqueClauses) -join '')
}

function Get-BabylonCandidateLdapFilter {
    param([string]$Query)

    $trimmedQuery = $Query.Trim()
    $normalized = Get-BabylonNormalizedText -Text $trimmedQuery
    $tokens = @(Get-BabylonTokens -Text $trimmedQuery | Where-Object { $_.Length -ge 2 })
    $digits = Get-BabylonDigitsOnly -Text $trimmedQuery
    $phoneVariants = @(Get-BabylonPhoneVariants -Text $trimmedQuery | Where-Object { $_.Length -ge 8 })
    $baseFilter = '(&(objectCategory=person)(objectClass=user)'

    if ($phoneVariants.Count -gt 0) {
        $phoneClauses = @()
        foreach ($phoneVariant in $phoneVariants) {
            $escapedPhone = ConvertTo-BabylonLdapValue -Value $phoneVariant
            $phoneClauses += "(mobile=*$escapedPhone*)"
            $phoneClauses += "(telephoneNumber=*$escapedPhone*)"
            $phoneClauses += "(title=*$escapedPhone*)"
        }

        return "{0}(|{1}))" -f $baseFilter, ($phoneClauses -join '')
    }

    if ($digits.Length -ge 3 -or ($normalized.Length -ge 2 -and $normalized -match '^[a-z0-9]+$')) {
        $employeeIdFilter = Get-BabylonEmployeeIdFilter -Query $trimmedQuery
        if ($employeeIdFilter) {
            return "{0}{1})" -f $baseFilter, $employeeIdFilter
        }
    }

    if ($normalized -match '@') {
        $escapedMail = ConvertTo-BabylonLdapValue -Value $normalized
        return "{0}(|(mail=*{1}*)(anr={1})))" -f $baseFilter, $escapedMail
    }

    if ($tokens.Count -ge 2) {
        $tokenGroups = @()
        foreach ($token in $tokens) {
            $escapedToken = ConvertTo-BabylonLdapValue -Value $token
            $tokenGroups += "(|(displayName=*{0}*)(givenName=*{0}*)(sn=*{0}*)(name=*{0}*)(mail=*{0}*)(physicalDeliveryOfficeName=*{0}*))" -f $escapedToken
        }

        $fullQueryClause = ''
        if (-not [string]::IsNullOrWhiteSpace($normalized)) {
            $fullQueryClause = "(anr={0})" -f (ConvertTo-BabylonLdapValue -Value $normalized)
        }

        if ($fullQueryClause) {
            return "{0}(|{1}(&{2})))" -f $baseFilter, $fullQueryClause, ($tokenGroups -join '')
        }

        return "{0}(&{1}))" -f $baseFilter, ($tokenGroups -join '')
    }

    $singleValue = if (-not [string]::IsNullOrWhiteSpace($normalized)) { $normalized } else { $trimmedQuery }
    $escapedSingle = ConvertTo-BabylonLdapValue -Value $singleValue
    return "{0}(|(anr={1})(displayName=*{1}*)(mail=*{1}*)(physicalDeliveryOfficeName=*{1}*)(samAccountName=*{1}*)))" -f $baseFilter, $escapedSingle
}

function Get-BabylonDisplayNameEnglish {
    param($User)

    $displayName = [string]$User.DisplayName
    if ([string]::IsNullOrWhiteSpace($displayName)) {
        $nameParts = @($User.GivenName, $User.Surname) | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }
        $displayName = ($nameParts -join ' ').Trim()
    }
    if ([string]::IsNullOrWhiteSpace($displayName)) {
        $displayName = [string]$User.Name
    }
    if ([string]::IsNullOrWhiteSpace($displayName)) {
        $displayName = [string]$User.samAccountName
    }

    return $displayName
}

function Get-BabylonUserRecord {
    param($User)

    $englishName = Get-BabylonDisplayNameEnglish -User $User
    $englishTokens = @($User.GivenName, $User.Surname) | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }
    $englishReverse = ''
    if ($englishTokens.Count -ge 2) {
        $englishReverse = ("{0} {1}" -f $User.Surname, $User.GivenName).Trim()
    }

    $hebrewName = [string]$User.physicalDeliveryOfficeName
    $hebrewTokens = Get-BabylonTokens -Text $hebrewName
    $hebrewReverse = ''
    if ($hebrewTokens.Count -ge 2) {
        $hebrewReverse = ($hebrewTokens[-1..0] -join ' ')
    }

    $employeeId = [string]$User.samAccountName
    $employeeIdUpper = $employeeId.ToUpperInvariant()
    $employeeDigits = Get-BabylonDigitsOnly -Text $employeeIdUpper
    $mail = [string]$User.mail
    $userPrincipalName = [string]$User.userPrincipalName
    $mobile = [string]$User.mobile
    $csvMobile = Get-BabylonCsvMobile -EmployeeId $employeeIdUpper
    $title = [string]$User.Title
    $officePhone = [string]$User.telephoneNumber

    $phoneSources = @($csvMobile, $mobile, $officePhone, $title) | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }
    $phoneIndex = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($phoneSource in $phoneSources) {
        foreach ($variant in (Get-BabylonPhoneVariants -Text $phoneSource)) {
            [void]$phoneIndex.Add($variant)
        }
    }

    return [pscustomobject]@{
        User             = $User
        DistinguishedName = [string]$User.DistinguishedName
        EnglishName      = $englishName
        EnglishNameNorm  = Get-BabylonNormalizedText -Text $englishName
        EnglishReverse   = Get-BabylonNormalizedText -Text $englishReverse
        EnglishTokens    = Get-BabylonTokens -Text $englishName
        HebrewName       = $hebrewName
        HebrewNameNorm   = Get-BabylonNormalizedText -Text $hebrewName
        HebrewReverse    = Get-BabylonNormalizedText -Text $hebrewReverse
        HebrewTokens     = $hebrewTokens
        Mail             = $mail
        UserPrincipalName = $userPrincipalName
        MailNorm         = Get-BabylonNormalizedText -Text $mail
        Mobile           = $mobile
        CsvMobile        = $csvMobile
        Title            = $title
        OfficePhone      = $officePhone
        PhoneValues      = @($phoneIndex)
        EmployeeId       = $employeeIdUpper
        EmployeeDigits   = $employeeDigits
        WorkLocation     = [string]$User.l
        Department       = [string]$User.department
        Company          = [string]$User.company
        ManagerDn        = [string]$User.manager
        LockedOut        = [bool]($User.LockedOut)
        Disabled         = ($User.Enabled -eq $false)
        Description      = [string]$User.Description
    }
}

function Get-BabylonQueryContext {
    param([string]$Query)

    $normalized = Get-BabylonNormalizedText -Text $Query
    $tokens = Get-BabylonTokens -Text $Query
    $digits = Get-BabylonDigitsOnly -Text $Query
    $phoneVariants = Get-BabylonPhoneVariants -Text $Query

    return [pscustomobject]@{
        Raw           = $Query.Trim()
        Normalized    = $normalized
        Tokens        = $tokens
        Digits        = $digits
        PhoneVariants = $phoneVariants
    }
}

function Get-BabylonSearchProperties {
    return @(
        'GivenName',
        'Surname',
        'DisplayName',
        'Name',
        'samAccountName',
        'mail',
        'userPrincipalName',
        'mobile',
        'telephoneNumber',
        'Title',
        'physicalDeliveryOfficeName',
        'DistinguishedName',
        'Enabled',
        'Description'
    )
}

function Test-BabylonPreferredAccount {
    param($Record)

    $preferred = $false
    $mail = [string]$Record.Mail
    $upn = [string]$Record.UserPrincipalName
    $sam = [string]$Record.EmployeeId

    if ($sam -match '^E\d{6}$' -or $sam -match '^TC\d{5}$') {
        $preferred = $true
    }

    foreach ($addr in @($mail, $upn)) {
        if ([string]::IsNullOrWhiteSpace($addr) -or $addr -notmatch '@') { continue }
        $localPart = ($addr -split '@')[0].ToLowerInvariant()
        if ($localPart -match '^[a-z]\.') {
            $preferred = $false
            break
        }
    }
    return $preferred
}

function Get-BabylonFastCandidateLdapFilter {
    param(
        [string]$Query,
        $QueryContext
    )

    $baseFilter = '(&(objectCategory=person)(objectClass=user)'
    $normalized = $QueryContext.Normalized
    $digits = $QueryContext.Digits
    $tokens = @($QueryContext.Tokens | Where-Object { $_.Length -ge 2 })

    if ([string]::IsNullOrWhiteSpace($normalized)) {
        return $null
    }

    if ($normalized -match '@') {
        $escapedMail = ConvertTo-BabylonLdapValue -Value $normalized
        return "{0}(|(mail={1})(mail={1}*)(anr={1})))" -f $baseFilter, $escapedMail
    }

    if ($digits.Length -ge 3 -or ($normalized.Length -ge 2 -and $normalized -match '^[a-z0-9]+$')) {
        $employeeIdFilter = Get-BabylonEmployeeIdFilter -Query $Query.Trim()
        if ($employeeIdFilter) {
            return "{0}{1})" -f $baseFilter, $employeeIdFilter
        }
    }

    if ($tokens.Count -ge 2) {
        $firstToken = ConvertTo-BabylonLdapValue -Value $tokens[0]
        $secondToken = ConvertTo-BabylonLdapValue -Value $tokens[1]
        $fullText = ConvertTo-BabylonLdapValue -Value $normalized

        return "{0}(|(displayName={1})(displayName={1}*)(name={1})(name={1}*)(physicalDeliveryOfficeName={1})(physicalDeliveryOfficeName={1}*)(&(givenName={2}*)(sn={3}*))(&(givenName={3}*)(sn={2}*))(anr={1})))" -f $baseFilter, $fullText, $firstToken, $secondToken
    }

    return $null
}

function Search-BabylonUsers {
    param(
        [string]$Query,
        $Config,
        [System.Management.Automation.PSCredential]$Credential
    )

    $cacheKey = Get-BabylonNormalizedText -Text $Query
    if ([string]::IsNullOrWhiteSpace($cacheKey)) {
        $cacheKey = $Query.Trim().ToLowerInvariant()
    }

    if ($script:BabylonSearchCache.ContainsKey($cacheKey)) {
        return @($script:BabylonSearchCache[$cacheKey])
    }

    $queryContext = Get-BabylonQueryContext -Query $Query
    $properties = Get-BabylonSearchProperties
    $candidates = @()
    $normalized = $queryContext.Normalized
    $digits = $queryContext.Digits

    # Employee-ID fast path: direct indexed lookup when query is a clear employee ID
    if ($digits.Length -eq 6) {
        $prefix = 'E' + $digits
        $filter = "samAccountName -like '" + $prefix + "*'"
        $fastPathParams = @{ Filter = $filter; Server = $Config.Domain; Properties = $properties; ErrorAction = 'Stop' }
        if ($Credential) { $fastPathParams['Credential'] = $Credential }
        try {
            $candidates = @(Get-ADUser @fastPathParams)
        }
        catch {
            $candidates = @()
        }
        # Leading-zero: 010595 → also try TC10595 (strip leading zero → 5 digits)
        if ($digits.StartsWith('0')) {
            $strippedDigits = $digits.TrimStart('0')
            if ($strippedDigits.Length -eq 5) {
                $tcPrefix = 'TC' + $strippedDigits
                $tcFilter = "samAccountName -like '" + $tcPrefix + "*'"
                $tcParams = @{ Filter = $tcFilter; Server = $Config.Domain; Properties = $properties; ErrorAction = 'Stop' }
                if ($Credential) { $tcParams['Credential'] = $Credential }
                try {
                    $tcResults = @(Get-ADUser @tcParams)
                    if ($tcResults.Count -gt 0) {
                        $existingDNs = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
                        foreach ($c in $candidates) { [void]$existingDNs.Add($c.DistinguishedName) }
                        foreach ($tc in $tcResults) {
                            if (-not $existingDNs.Contains($tc.DistinguishedName)) {
                                $candidates += $tc
                            }
                        }
                    }
                }
                catch { }
            }
        }
    }
    elseif ($digits.Length -eq 5 -and $normalized -eq ('tc' + $digits)) {
        $prefix = 'TC' + $digits
        $filter = "samAccountName -like '" + $prefix + "*'"
        $fastPathParams = @{ Filter = $filter; Server = $Config.Domain; Properties = $properties; ErrorAction = 'Stop' }
        if ($Credential) { $fastPathParams['Credential'] = $Credential }
        try {
            $candidates = @(Get-ADUser @fastPathParams)
        }
        catch {
            $candidates = @()
        }
    }

    if ($candidates.Count -eq 0) {
        $fastFilter = Get-BabylonFastCandidateLdapFilter -Query $Query -QueryContext $queryContext

        if ($fastFilter) {
            $fastParams = @{
                LDAPFilter    = $fastFilter
                Server        = $Config.Domain
                Properties    = $properties
                ResultSetSize = 25
                ErrorAction   = 'Stop'
            }
            if ($Credential) {
                $fastParams['Credential'] = $Credential
            }

            try {
                $candidates = @(Get-ADUser @fastParams)
            }
            catch {
                $candidates = @()
            }
        }

        if ($candidates.Count -eq 0) {
            $fallbackParams = @{
                LDAPFilter    = Get-BabylonCandidateLdapFilter -Query $Query
                Server        = $Config.Domain
                Properties    = $properties
                ResultSetSize = 60
                ErrorAction   = 'Stop'
            }
            if ($Credential) {
                $fallbackParams['Credential'] = $Credential
            }

            $candidates = @(Get-ADUser @fallbackParams)
        }
    }

    $script:BabylonSearchCache[$cacheKey] = @($candidates)
    return @($candidates)
}

function Get-BabylonTextMatchScore {
    param(
        [string]$Value,
        [string]$Needle,
        [int]$Exact = 900,
        [int]$StartsWith = 650,
        [int]$Contains = 400
    )

    if ([string]::IsNullOrWhiteSpace($Value) -or [string]::IsNullOrWhiteSpace($Needle)) {
        return 0
    }

    if ($Value -eq $Needle) {
        return $Exact
    }
    if ($Value.StartsWith($Needle)) {
        return $StartsWith
    }
    if ($Value.Contains($Needle)) {
        return $Contains
    }

    return 0
}

function Get-BabylonUserScore {
    param(
        $Record,
        $QueryContext
    )

    $score = 0
    $matched = $false

    $query = $QueryContext.Normalized
    $digits = $QueryContext.Digits
    $combinedText = @(
        $Record.EnglishNameNorm,
        $Record.EnglishReverse,
        $Record.HebrewNameNorm,
        $Record.HebrewReverse,
        $Record.MailNorm
    )

    if ($QueryContext.Tokens.Count -ge 2 -and -not (Test-BabylonAllTokensMatch -Tokens $QueryContext.Tokens -Values $combinedText)) {
        return 0
    }

    $scorePart = Get-BabylonTextMatchScore -Value $Record.EmployeeId.ToLowerInvariant() -Needle $query -Exact 1400 -StartsWith 1150 -Contains 900
    if ($scorePart -gt 0) { $score += $scorePart; $matched = $true }

    if ($digits.Length -ge 3) {
        $scorePart = Get-BabylonTextMatchScore -Value $Record.EmployeeDigits -Needle $digits -Exact 1350 -StartsWith 1100 -Contains 880
        if ($scorePart -gt 0) { $score += $scorePart; $matched = $true }

        foreach ($phoneValue in $Record.PhoneValues) {
            $scorePart = Get-BabylonTextMatchScore -Value $phoneValue -Needle $digits -Exact 1300 -StartsWith 1000 -Contains 820
            if ($scorePart -gt 0) { $score += $scorePart; $matched = $true }
        }
    }

    foreach ($phoneVariant in $QueryContext.PhoneVariants) {
        foreach ($phoneValue in $Record.PhoneValues) {
            $scorePart = Get-BabylonTextMatchScore -Value $phoneValue -Needle $phoneVariant -Exact 1500 -StartsWith 1200 -Contains 950
            if ($scorePart -gt 0) { $score += $scorePart; $matched = $true }
        }
    }

    $scorePart = Get-BabylonTextMatchScore -Value $Record.MailNorm -Needle $query -Exact 1250 -StartsWith 950 -Contains 760
    if ($scorePart -gt 0) { $score += $scorePart; $matched = $true }

    $scorePart = Get-BabylonTextMatchScore -Value $Record.EnglishNameNorm -Needle $query -Exact 1200 -StartsWith 980 -Contains 760
    if ($scorePart -gt 0) { $score += $scorePart; $matched = $true }

    $scorePart = Get-BabylonTextMatchScore -Value $Record.EnglishReverse -Needle $query -Exact 1180 -StartsWith 960 -Contains 740
    if ($scorePart -gt 0) { $score += $scorePart; $matched = $true }

    $scorePart = Get-BabylonTextMatchScore -Value $Record.HebrewNameNorm -Needle $query -Exact 1200 -StartsWith 980 -Contains 760
    if ($scorePart -gt 0) { $score += $scorePart; $matched = $true }

    $scorePart = Get-BabylonTextMatchScore -Value $Record.HebrewReverse -Needle $query -Exact 1180 -StartsWith 960 -Contains 740
    if ($scorePart -gt 0) { $score += $scorePart; $matched = $true }

    if ($QueryContext.Tokens.Count -gt 0) {
        $englishTokenHits = 0
        foreach ($token in $QueryContext.Tokens) {
            if ($Record.EnglishTokens -contains $token -or $Record.HebrewTokens -contains $token) {
                $englishTokenHits++
                $score += 180
                $matched = $true
            }
            elseif ($Record.EnglishNameNorm.Contains($token) -or $Record.HebrewNameNorm.Contains($token) -or $Record.MailNorm.Contains($token)) {
                $englishTokenHits++
                $score += 120
                $matched = $true
            }
        }

        if ($englishTokenHits -eq $QueryContext.Tokens.Count) {
            $score += 260
        }
    }

    if (-not $matched) {
        return 0
    }

    return $score
}

function Resolve-BabylonManagerDisplayName {
    param(
        [string]$ManagerDn,
        $Config,
        [System.Management.Automation.PSCredential]$Credential
    )

    if ([string]::IsNullOrWhiteSpace($ManagerDn)) {
        return (Get-BabylonUnavailableText)
    }

    try {
        $managerParams = @{
            Identity    = $ManagerDn
            Server      = $Config.Domain
            Properties  = @('DisplayName', 'GivenName', 'Surname', 'Name', 'samAccountName')
            ErrorAction = 'Stop'
        }
        if ($Credential) {
            $managerParams['Credential'] = $Credential
        }

        $managerUser = Get-ADUser @managerParams
        if (-not $managerUser) {
            return (Get-BabylonUnavailableText)
        }

        return (Get-BabylonDisplayNameEnglish -User $managerUser)
    }
    catch {
        return (Get-BabylonUnavailableText)
    }
}

function Get-BabylonRecordByIdentity {
    param(
        [string]$Identity,
        $Config,
        [System.Management.Automation.PSCredential]$Credential
    )

    if ([string]::IsNullOrWhiteSpace($Identity)) {
        return $null
    }

    try {
        $user = Get-BabylonSelectedUser -Identity $Identity -Config $Config -Credential $Credential
        if (-not $user) {
            return $null
        }

        return (Get-BabylonUserRecord -User $user)
    }
    catch {
        return $null
    }
}

function Get-BabylonPreferredRecordByEmployeeId {
    param(
        [string]$EmployeeId,
        $Config,
        [System.Management.Automation.PSCredential]$Credential
    )

    if ([string]::IsNullOrWhiteSpace($EmployeeId) -or -not $Config) {
        return $null
    }

    $safeId = $EmployeeId.Trim().ToUpperInvariant() -replace "'", "''"
    $props = @(
        'GivenName', 'Surname', 'DisplayName', 'Name', 'samAccountName', 'mail', 'userPrincipalName',
        'mobile', 'telephoneNumber', 'Title', 'physicalDeliveryOfficeName', 'l', 'department', 'company', 'manager', 'DistinguishedName',
        'Enabled', 'Description'
    )
    $adParams = @{
        Filter      = "samAccountName -eq '$safeId' -or samAccountName -like '$safeId*'"
        Server      = $Config.Domain
        Properties  = $props
        ErrorAction = 'SilentlyContinue'
    }
    if ($Credential) { $adParams['Credential'] = $Credential }

    $users = @(Get-ADUser @adParams)
    if ($users.Count -eq 0) {
        return $null
    }

    $records = @()
    foreach ($u in $users) {
        $records += Get-BabylonUserRecord -User $u
    }

    $preferred = @($records | Where-Object { Test-BabylonPreferredAccount -Record $_ })
    if ($preferred.Count -gt 0) {
        return $preferred[0]
    }

    $firstUser = $users[0]
    $mail = [string]$firstUser.mail
    $upn = [string]$firstUser.userPrincipalName
    foreach ($addr in @($mail, $upn)) {
        if ([string]::IsNullOrWhiteSpace($addr) -or $addr -notmatch '@') { continue }
        $localPart = ($addr -split '@')[0].ToLowerInvariant()
        if ($localPart -match '^[a-z]\.(.+)$') {
            $baseLocal = $Matches[1]
            $domain = ($addr -split '@')[1]
            $baseMail = "$baseLocal@$domain"
            $baseFilter = "mail -eq '$($baseMail -replace "'", "''")' -or userPrincipalName -eq '$($baseMail -replace "'", "''")'"
            $baseParams = @{
                Filter      = $baseFilter
                Server      = $Config.Domain
                Properties  = $props
                ErrorAction = 'SilentlyContinue'
            }
            if ($Credential) { $baseParams['Credential'] = $Credential }
            $baseUser = Get-ADUser @baseParams | Select-Object -First 1
            if ($baseUser) {
                return (Get-BabylonUserRecord -User $baseUser)
            }
        }
    }

    return $records[0]
}

function Get-BabylonManagerChain {
    param(
        $Record,
        $Config,
        [System.Management.Automation.PSCredential]$Credential
    )

    $chain = @()
    $visited = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    $currentManagerDn = [string]$Record.ManagerDn
    $safetyCounter = 0

    while (-not [string]::IsNullOrWhiteSpace($currentManagerDn) -and $safetyCounter -lt 25) {
        if (-not $visited.Add($currentManagerDn)) {
            break
        }

        $managerRecord = Get-BabylonRecordByIdentity -Identity $currentManagerDn -Config $Config -Credential $Credential
        if (-not $managerRecord) {
            break
        }

        $chain += $managerRecord
        $currentManagerDn = [string]$managerRecord.ManagerDn
        $safetyCounter++
    }

    return @($chain)
}

function Show-BabylonManagerChain {
    param(
        $Record,
        $Config,
        [System.Management.Automation.PSCredential]$Credential
    )

    $width = Get-ConsoleWidth
    $lineLen = 72
    $notAvailable = Get-BabylonUnavailableText
    $chain = @()

    try {
        $chain = @(Get-BabylonManagerChain -Record $Record -Config $Config -Credential $Credential)

        Show-TaskScreen -Title 'Babylon' -Description 'Manager chain for the selected profile.'
        Write-BabylonCentered -Width $width -Text ("---  Managers Above {0}  ---" -f $Record.EmployeeId) -Color 'Cyan'
        Write-BabylonCentered -Width $width -Text ('=' * $lineLen) -Color 'DarkGray'

        if ($chain.Count -eq 0) {
            Write-BabylonCentered -Width $width -Text $notAvailable -Color 'DarkGray'
        }
        else {
            for ($i = 0; $i -lt $chain.Count; $i++) {
                $managerRecord = $chain[$i]
                $phoneText = if ($managerRecord.Mobile) { $managerRecord.Mobile } else { $notAvailable }
                $line = "{0}. {1} | {2} | {3}" -f ($i + 1), $managerRecord.EnglishName, $managerRecord.EmployeeId, $phoneText
                Write-BabylonCentered -Width $width -Text $line -Color $(if ($managerRecord.Mobile) { 'White' } else { 'DarkGray' })
            }
        }
    }
    catch {
        Write-AdminTaskLog -Task 'Babylon' -ComputerName $Record.EmployeeId -Target 'ManagerChain' -Result 'FAIL' -Detail $_.Exception.Message
        Show-TaskScreen -Title 'Babylon' -Description 'Manager chain for the selected profile.'
        Write-BabylonCentered -Width $width -Text ("---  Managers Above {0}  ---" -f $Record.EmployeeId) -Color 'Cyan'
        Write-BabylonCentered -Width $width -Text ('=' * $lineLen) -Color 'DarkGray'
        Write-BabylonCentered -Width $width -Text 'Failed to load manager chain.' -Color 'Red'
    }

    Write-BabylonCentered -Width $width -Text ('=' * $lineLen) -Color 'DarkGray'
    if ($chain.Count -gt 0) {
        $hint = "Press 1-$($chain.Count) to open profile, Enter or Backspace to return"
        Write-BabylonCentered -Width $width -Text $hint -Color 'DarkGray'
    }
    else {
        Write-BabylonCentered -Width $width -Text 'Press Enter or Backspace to return' -Color 'DarkGray'
    }

    do {
        $key = Read-KeyNoEcho
        if ($key.Key -eq 'Enter' -or $key.Key -eq 'Return' -or $key.Key -eq 'Backspace') {
            return $null
        }
        if ($chain.Count -gt 0) {
            $ch = Get-KeySelectionChar -KeyInfo $key
            $num = 0
            if ([int]::TryParse($ch, [ref]$num) -and $num -ge 1 -and $num -le $chain.Count) {
                return $chain[$num - 1]
            }
        }
    } while ($true)
}

function Get-BabylonSelectedUser {
    param(
        [string]$Identity,
        $Config,
        [System.Management.Automation.PSCredential]$Credential
    )

    $userParams = @{
        Identity    = $Identity
        Server      = $Config.Domain
        Properties  = @(
            'GivenName',
            'Surname',
            'DisplayName',
            'Name',
            'samAccountName',
            'mail',
            'userPrincipalName',
            'mobile',
            'telephoneNumber',
            'Title',
            'physicalDeliveryOfficeName',
            'l',
            'department',
            'company',
            'manager',
            'DistinguishedName',
            'LockedOut',
            'Enabled',
            'Description'
        )
        ErrorAction = 'Stop'
    }
    if ($Credential) {
        $userParams['Credential'] = $Credential
    }

    return (Get-ADUser @userParams)
}

function Read-BabylonNumberSelection {
    param(
        [int]$Width,
        [int]$Maximum
    )

    if ($Maximum -le 9) {
        $choicePrompt = "Press 1-$Maximum to select (Escape = back): "
        $pad = Get-BabylonCenteredPad -Width $Width -Text $choicePrompt
        Write-Host (' ' * $pad + $choicePrompt) -ForegroundColor Cyan -NoNewline
        do {
            $key = Read-KeyNoEcho
            if ($key.Key -eq 'Escape') { Write-Host ''; return $null }
            $ch = Get-KeySelectionChar -KeyInfo $key
            $choiceNumber = 0
            if ([int]::TryParse($ch, [ref]$choiceNumber) -and $choiceNumber -ge 1 -and $choiceNumber -le $Maximum) {
                Write-Host $ch
                return $choiceNumber
            }
        } while ($true)
    }

    $choicePrompt = "Enter number (1-$Maximum): "
    $pad = Get-BabylonCenteredPad -Width $Width -Text $choicePrompt
    Write-Host (' ' * $pad + $choicePrompt) -ForegroundColor Cyan -NoNewline
    $choiceText = Read-LineWithEscape
    if ($null -eq $choiceText) {
        Write-Host ''
        return $null
    }

    Write-Host ''
    $choiceNumber = 0
    if ([int]::TryParse($choiceText.Trim(), [ref]$choiceNumber) -and $choiceNumber -ge 1 -and $choiceNumber -le $Maximum) {
        return $choiceNumber
    }

    return -1
}

function ConvertTo-BabylonMobileInput {
    param([string]$InputValue)

    $trimmed = $InputValue.Trim()
    if ([string]::IsNullOrWhiteSpace($trimmed)) {
        return [pscustomobject]@{
            IsValid = $false
            Value   = $null
            Error   = 'Mobile number cannot be empty.'
        }
    }

    if ($trimmed -match '^\+972\d{9}$') {
        return [pscustomobject]@{
            IsValid = $true
            Value   = $trimmed
            Error   = $null
        }
    }

    $digits = Get-BabylonDigitsOnly -Text $trimmed
    if ($digits.Length -gt 0 -and $digits.Length -lt 8) {
        return [pscustomobject]@{
            IsValid = $false
            Value   = $null
            Error   = 'Invalid phone number.'
        }
    }

    if ($digits -match '^05\d{8}$') {
        return [pscustomobject]@{
            IsValid = $true
            Value   = '+972' + $digits.Substring(1)
            Error   = $null
        }
    }

    if ($digits -match '^972\d{9}$') {
        return [pscustomobject]@{
            IsValid = $true
            Value   = '+' + $digits
            Error   = $null
        }
    }

    return [pscustomobject]@{
        IsValid = $false
        Value   = $null
        Error   = 'Use 05XXXXXXXX or +972XXXXXXXXX.'
    }
}

function Invoke-BabylonTryAgainPrompt {
    param(
        [int]$Width,
        [string]$Message
    )
    Write-BabylonCentered -Width $Width -Text $Message -Color 'Yellow'
    $prompt = 'Try again? (Y / Enter = again, N / Escape = profile) '
    $pad = Get-BabylonCenteredPad -Width $Width -Text $prompt
    Write-Host (' ' * $pad + $prompt) -ForegroundColor Cyan -NoNewline
    do {
        $key = Read-KeyIncludeKeyDown
        $ch = Get-KeySelectionChar -KeyInfo $key
        if ($key.Key -eq 'Escape') { Write-Host 'N'; return $false }
        if (Test-KeyIsAffirmativeOrEnter -KeyInfo $key) { Write-Host 'Y'; return $true }
        if ($ch -eq 'N') { Write-Host 'N'; return $false }
    } while ($true)
}

function Invoke-BabylonPasswordReset {
    param(
        $Record,
        $Config,
        [System.Management.Automation.PSCredential]$Credential
    )

    $width = Get-ConsoleWidth
    $padPrompt = Get-BabylonCenteredPad -Width $width -Text ('New password: ' + (' ' * 20))

    Show-TaskScreen -Title 'Babylon' -Description 'Reset password for the current profile.'
    Write-BabylonCentered -Width $width -Text ("---  Reset Password: {0} ({1})  ---" -f $Record.EmployeeId, $Record.EnglishName) -Color 'Cyan'
    Write-BabylonCentered -Width $width -Text ('=' * 56) -Color 'DarkGray'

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

        $bstr1 = [System.Runtime.InteropServices.Marshal]::SecureStringToBSTR($newPassword)
        $bstr2 = [System.Runtime.InteropServices.Marshal]::SecureStringToBSTR($confirmPassword)
        try {
            $plain1 = [System.Runtime.InteropServices.Marshal]::PtrToStringAuto($bstr1)
            $plain2 = [System.Runtime.InteropServices.Marshal]::PtrToStringAuto($bstr2)
            if ($plain1 -ne $plain2) {
                if (-not (Invoke-BabylonTryAgainPrompt -Width $width -Message 'Passwords do not match.')) { return }
                continue
            }
        }
        finally {
            [System.Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr1)
            [System.Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr2)
        }

        try {
            $setParams = @{
                Identity    = $Record.DistinguishedName
                NewPassword = $newPassword
                Reset       = $true
                Server      = $Config.Domain
                ErrorAction = 'Stop'
            }
            if ($Credential) { $setParams['Credential'] = $Credential }
            Set-ADAccountPassword @setParams
            Write-AdminTaskLog -Task 'Babylon' -ComputerName $Record.EmployeeId -Target 'PasswordReset' -Result 'OK' -Detail 'Reset'
            $passwordSet = $true
        }
        catch {
            Write-AdminTaskLog -Task 'Babylon' -ComputerName $Record.EmployeeId -Target 'PasswordReset' -Result 'FAIL' -Detail $_.Exception.Message
            if (-not (Invoke-BabylonTryAgainPrompt -Width $width -Message 'Password does not meet requirements.')) { return }
        }
    }

    try {
        $unlockParams = @{ Identity = $Record.DistinguishedName; Server = $Config.Domain; ErrorAction = 'Stop' }
        if ($Credential) { $unlockParams['Credential'] = $Credential }
        Unlock-ADAccount @unlockParams
        Write-AdminTaskLog -Task 'Babylon' -ComputerName $Record.EmployeeId -Target 'Unlock' -Result 'OK' -Detail 'Unlocked'
    }
    catch {
        Write-AdminTaskLog -Task 'Babylon' -ComputerName $Record.EmployeeId -Target 'Unlock' -Result 'FAIL' -Detail $_.Exception.Message
    }

    $changePrompt = 'Change password on next logon? (Y / N): '
    $padChange = Get-BabylonCenteredPad -Width $width -Text $changePrompt
    Write-Host (' ' * $padChange + $changePrompt) -ForegroundColor Cyan -NoNewline
    $changeCh = ''
    do {
        $keyChange = Read-KeyNoEcho
        $changeCh = Get-KeySelectionChar -KeyInfo $keyChange
        if ($keyChange.Key -eq 'Escape') { Write-Host 'N'; $changeCh = 'N'; break }
        if ($changeCh -eq 'Y' -or $changeCh -eq 'N') { Write-Host $changeCh; break }
    } while ($true)

    $changeAtLogon = ($changeCh -eq 'Y')
    try {
        $setUserParams = @{ Identity = $Record.DistinguishedName; ChangePasswordAtLogon = $changeAtLogon; Server = $Config.Domain; ErrorAction = 'Stop' }
        if ($Credential) { $setUserParams['Credential'] = $Credential }
        Set-ADUser @setUserParams
        Write-AdminTaskLog -Task 'Babylon' -ComputerName $Record.EmployeeId -Target 'ChangeAtLogon' -Result 'OK' -Detail $(if ($changeAtLogon) { 'Yes' } else { 'No' })
    }
    catch {
        Write-AdminTaskLog -Task 'Babylon' -ComputerName $Record.EmployeeId -Target 'ChangeAtLogon' -Result 'FAIL' -Detail $_.Exception.Message
    }

    Write-Host ''
    Write-BabylonCentered -Width $width -Text 'Password reset and account unlocked successfully.' -Color 'Green'
    Wait-KeyEnter -Prompt 'Press any key to return to the profile'
}

function Show-BabylonProfile {
    param(
        $Record,
        $Config,
        [System.Management.Automation.PSCredential]$Credential
    )

    $profileStack = New-Object System.Collections.ArrayList
    [void]$profileStack.Add($Record)
    $ignoreImmediateEnter = $false

    while ($true) {
        try {
            $currentRecord = $profileStack[$profileStack.Count - 1]
            $user = Get-BabylonSelectedUser -Identity $currentRecord.DistinguishedName -Config $Config -Credential $Credential
            $record = Get-BabylonUserRecord -User $user
            $width = Get-ConsoleWidth
            $notAvailable = Get-BabylonUnavailableText
            $managerName = Resolve-BabylonManagerDisplayName -ManagerDn $record.ManagerDn -Config $Config -Credential $Credential
            $hasManager = -not [string]::IsNullOrWhiteSpace($record.ManagerDn) -and $managerName -ne $notAvailable
            $canGoBack = $profileStack.Count -gt 1
        }
        catch {
            $width = Get-ConsoleWidth
            Write-AdminTaskLog -Task 'Babylon' -ComputerName 'N/A' -Target 'Profile' -Result 'FAIL' -Detail $_.Exception.Message
            Show-TaskScreen -Title 'Babylon' -Description 'Search by name, employee ID (logon/samAccountName), email, or phone.'
            Write-BabylonCentered -Width $width -Text 'Failed to load profile.' -Color 'Red'
            Wait-KeyEnter -Prompt 'Press any key to return to the search results'
            return 'Search'
        }

        Show-TaskScreen -Title 'Babylon' -Description 'Search by name, employee ID (logon/samAccountName), email, or phone.'

        $disabledTag = if ($record.Disabled) { ' DISABLED' } else { '' }
        $headerText = if (-not [string]::IsNullOrWhiteSpace($record.EnglishName)) {
            "---  {0} ({1}){2}  ---" -f $record.EmployeeId, $record.EnglishName, $disabledTag
        }
        else {
            "---  {0}{1}  ---" -f $record.EmployeeId, $disabledTag
        }
        $lineLen = [Math]::Max(56, $headerText.Length)
        $headerColor = if ($record.Disabled) { 'DarkGray' } else { 'Cyan' }

        Write-BabylonCentered -Width $width -Text $headerText -Color $headerColor
        Write-BabylonCentered -Width $width -Text ('=' * $lineLen) -Color 'DarkGray'
        if ($record.Disabled -and -not [string]::IsNullOrWhiteSpace($record.Description)) {
            Write-BabylonCenteredLabelValue -Width $width -Label 'Description: ' -Value $record.Description -ValueColor 'Yellow'
        }
        Write-BabylonCenteredLabelValue -Width $width -Label 'Full Name English: ' -Value $(if ($record.EnglishName) { $record.EnglishName } else { $notAvailable }) -ValueColor $(if ($record.EnglishName) { 'Green' } else { 'DarkGray' })
        Write-BabylonCenteredLabelValue -Width $width -Label 'Full Name Hebrew: ' -Value $(if ($record.HebrewName) { ConvertTo-BabylonRtlDisplay -Text $record.HebrewName } else { $notAvailable }) -ValueColor $(if ($record.HebrewName) { 'Green' } else { 'DarkGray' })
        Write-BabylonCenteredLabelValue -Width $width -Label 'E-mail: ' -Value $(if ($record.Mail) { $record.Mail } else { $notAvailable }) -ValueColor $(if ($record.Mail) { 'Green' } else { 'DarkGray' })
        Write-BabylonCenteredLabelValue -Width $width -Label 'Mobile: ' -Value $(if ($record.Mobile) { $record.Mobile } else { $notAvailable }) -ValueColor $(if ($record.Mobile) { 'Green' } else { 'DarkGray' })
        if ($record.CsvMobile -and $record.CsvMobile -ne $record.Mobile) {
            Write-BabylonCenteredLabelValue -Width $width -Label 'ALT Mobile: ' -Value $record.CsvMobile -ValueColor 'Green'
        }
        Write-BabylonCenteredLabelValue -Width $width -Label 'Employee ID: ' -Value $(if ($record.EmployeeId) { $record.EmployeeId } else { $notAvailable }) -ValueColor $(if ($record.EmployeeId) { 'Green' } else { 'DarkGray' })
        Write-BabylonCenteredLabelValue -Width $width -Label 'Work Location: ' -Value $(if ($record.WorkLocation) { ConvertTo-BabylonRtlDisplay -Text $record.WorkLocation } else { $notAvailable }) -ValueColor $(if ($record.WorkLocation) { 'Green' } else { 'DarkGray' })
        Write-BabylonCenteredLabelValue -Width $width -Label 'Department: ' -Value $(if ($record.Department) { ConvertTo-BabylonRtlDisplay -Text $record.Department } else { $notAvailable }) -ValueColor $(if ($record.Department) { 'Green' } else { 'DarkGray' })
        Write-BabylonCenteredLabelValue -Width $width -Label 'Company: ' -Value $(if ($record.Company) { ConvertTo-BabylonRtlDisplay -Text $record.Company } else { $notAvailable }) -ValueColor $(if ($record.Company) { 'Green' } else { 'DarkGray' })
        Write-BabylonCenteredLabelValue -Width $width -Label 'Manager: ' -Value $managerName -ValueColor $(if ($managerName -eq $notAvailable) { 'DarkGray' } else { 'Green' })
        Write-BabylonCentered -Width $width -Text ('=' * $lineLen) -Color 'DarkGray'
        Write-BabylonCentered -Width $width -Text '[C] Computers (NT + Global)' -Color 'Cyan'
        Write-BabylonCentered -Width $width -Text '[G] Manage Groups' -Color 'Cyan'
        Write-BabylonCentered -Width $width -Text '[P] Add / Update Mobile' -Color 'Cyan'
        Write-BabylonCentered -Width $width -Text '[R] Reset Password' -Color 'Cyan'
        Write-BabylonCentered -Width $width -Text $(if ($record.LockedOut) { '[U] Unlock account' } else { '[U] Unlock account (unavailable)' }) -Color $(if ($record.LockedOut) { 'Cyan' } else { 'DarkGray' })
        Write-BabylonCentered -Width $width -Text $(if ($record.Disabled) { '[E] Enable account' } else { '[E] Enable account (unavailable)' }) -Color $(if ($record.Disabled) { 'Cyan' } else { 'DarkGray' })
        Write-BabylonCentered -Width $width -Text $(if ($hasManager) { '[L] Lookup Manager' } else { '[L] Lookup Manager (unavailable)' }) -Color $(if ($hasManager) { 'Cyan' } else { 'DarkGray' })
        Write-BabylonCentered -Width $width -Text '[A] Show Manager Chain' -Color 'Cyan'
        Write-BabylonCentered -Width $width -Text $(if ($canGoBack) { '[B] or [Backspace] Back to Previous Profile' } else { '[B] Back to Previous Profile (unavailable)' }) -Color $(if ($canGoBack) { 'Cyan' } else { 'DarkGray' })
        Write-BabylonCentered -Width $width -Text '[Enter] New Search    [Escape] Main Menu' -Color 'DarkGray'

        $profileAction = 'None'
        do {
            $key = Read-KeyNoEcho
            $ch = Get-KeySelectionChar -KeyInfo $key

            if (($key.Key -eq 'Enter' -or $key.Key -eq 'Return') -and $ignoreImmediateEnter) {
                $ignoreImmediateEnter = $false
                continue
            }

            if ($key.Key -eq 'Escape') {
                return 'Menu'
            }

            if ($key.Key -eq 'Enter' -or $key.Key -eq 'Return') {
                return 'Search'
            }

            if ($ch -eq 'C') {
                try {
                    Show-BabylonComputersList -Record $record -Config $Config -Credential $Credential
                    $ignoreImmediateEnter = $true
                    $profileAction = 'Refresh'
                    break
                }
                catch {
                    Write-AdminTaskLog -Task 'Babylon' -ComputerName $record.EmployeeId -Target 'Computers' -Result 'FAIL' -Detail $_.Exception.Message
                    Write-BabylonCentered -Width $width -Text ("Failed to load computers: {0}" -f $_.Exception.Message) -Color 'Red'
                    Wait-KeyEnter -Prompt 'Press any key to continue'
                    $ignoreImmediateEnter = $true
                    $profileAction = 'Refresh'
                    break
                }
            }
            if ($ch -eq 'G') {
                $profileAction = 'ManageGroups'
                break
            }
            if ($ch -eq 'P') {
                $profileAction = 'Mobile'
                break
            }
            if ($ch -eq 'R') {
                $profileAction = 'ResetPassword'
                break
            }
            if ($ch -eq 'U' -and $record.LockedOut) {
                $profileAction = 'Unlock'
                break
            }
            if ($ch -eq 'E' -and $record.Disabled) {
                $profileAction = 'Enable'
                break
            }
            if ($ch -eq 'L') {
                try {
                    if (-not $hasManager) {
                        Write-BabylonCentered -Width $width -Text $notAvailable -Color 'DarkGray'
                        Wait-KeyEnter -Prompt 'Press any key to continue'
                        $ignoreImmediateEnter = $true
                        Show-TaskScreen -Title 'Babylon' -Description 'Search by name, employee ID (logon/samAccountName), email, or phone.'
                    }
                    else {
                        $managerRecord = Get-BabylonRecordByIdentity -Identity $record.ManagerDn -Config $Config -Credential $Credential
                        if (-not $managerRecord) {
                            Write-BabylonCentered -Width $width -Text $notAvailable -Color 'DarkGray'
                            Wait-KeyEnter -Prompt 'Press any key to continue'
                            $ignoreImmediateEnter = $true
                            Show-TaskScreen -Title 'Babylon' -Description 'Search by name, employee ID (logon/samAccountName), email, or phone.'
                        }
                        else {
                            Write-AdminTaskLog -Task 'Babylon' -ComputerName $record.EmployeeId -Target 'ManagerLookup' -Result 'OK' -Detail ("Opened {0}" -f $managerRecord.EmployeeId)
                            [void]$profileStack.Add($managerRecord)
                            $profileAction = 'Refresh'
                            break
                        }
                    }
                }
                catch {
                    Write-AdminTaskLog -Task 'Babylon' -ComputerName $record.EmployeeId -Target 'ManagerLookup' -Result 'FAIL' -Detail $_.Exception.Message
                    Write-BabylonCentered -Width $width -Text 'Failed to load manager profile.' -Color 'Red'
                    Wait-KeyEnter -Prompt 'Press any key to continue'
                    $ignoreImmediateEnter = $true
                    $profileAction = 'Refresh'
                    break
                }
            }
            if ($ch -eq 'A') {
                try {
                    Write-AdminTaskLog -Task 'Babylon' -ComputerName $record.EmployeeId -Target 'ManagerChain' -Result 'OK' -Detail 'Viewed'
                    $selectedManager = Show-BabylonManagerChain -Record $record -Config $Config -Credential $Credential
                    if ($selectedManager) {
                        Write-AdminTaskLog -Task 'Babylon' -ComputerName $record.EmployeeId -Target 'ManagerChain' -Result 'OK' -Detail ("Opened {0}" -f $selectedManager.EmployeeId)
                        [void]$profileStack.Add($selectedManager)
                    }
                    $ignoreImmediateEnter = $true
                    $profileAction = 'Refresh'
                    break
                }
                catch {
                    Write-AdminTaskLog -Task 'Babylon' -ComputerName $record.EmployeeId -Target 'ManagerChain' -Result 'FAIL' -Detail $_.Exception.Message
                    Write-BabylonCentered -Width $width -Text 'Failed to load manager chain.' -Color 'Red'
                    Wait-KeyEnter -Prompt 'Press any key to continue'
                    $ignoreImmediateEnter = $true
                    $profileAction = 'Refresh'
                    break
                }
            }
            if ($ch -eq 'B' -or ($key.Key -eq 'Backspace' -and $canGoBack)) {
                if ($canGoBack) {
                    [void]$profileStack.RemoveAt($profileStack.Count - 1)
                    Write-AdminTaskLog -Task 'Babylon' -ComputerName $record.EmployeeId -Target 'Back' -Result 'OK' -Detail ("Returned to {0}" -f $profileStack[$profileStack.Count - 1].EmployeeId)
                    $profileAction = 'Refresh'
                    break
                }
                continue
            }
        } while ($true)

        if ($profileAction -eq 'Refresh') {
            continue
        }
        if ($profileAction -eq 'ResetPassword') {
            Invoke-BabylonPasswordReset -Record $record -Config $Config -Credential $Credential
            $ignoreImmediateEnter = $true
            continue
        }
        if ($profileAction -eq 'Unlock') {
            try {
                $unlockParams = @{ Identity = $record.DistinguishedName; Server = $Config.Domain; ErrorAction = 'Stop' }
                if ($Credential) { $unlockParams['Credential'] = $Credential }
                Unlock-ADAccount @unlockParams
                Write-AdminTaskLog -Task 'Babylon' -ComputerName $record.EmployeeId -Target 'Unlock' -Result 'OK' -Detail 'Unlocked'
                Write-BabylonCentered -Width $width -Text 'Account unlocked successfully.' -Color 'Green'
            }
            catch {
                Write-AdminTaskLog -Task 'Babylon' -ComputerName $record.EmployeeId -Target 'Unlock' -Result 'FAIL' -Detail $_.Exception.Message
                Write-BabylonCentered -Width $width -Text ("Failed to unlock account: {0}" -f $_.Exception.Message) -Color 'Red'
            }
            Wait-KeyEnter -Prompt 'Press any key to refresh profile'
            $ignoreImmediateEnter = $true
            continue
        }
        if ($profileAction -eq 'Enable') {
            try {
                $enableParams = @{ Identity = $record.DistinguishedName; Server = $Config.Domain; ErrorAction = 'Stop' }
                if ($Credential) { $enableParams['Credential'] = $Credential }
                Enable-ADAccount @enableParams
                Write-AdminTaskLog -Task 'Babylon' -ComputerName $record.EmployeeId -Target 'Enable' -Result 'OK' -Detail 'Enabled'
                Write-BabylonCentered -Width $width -Text 'Account enabled successfully.' -Color 'Green'
            }
            catch {
                Write-AdminTaskLog -Task 'Babylon' -ComputerName $record.EmployeeId -Target 'Enable' -Result 'FAIL' -Detail $_.Exception.Message
                Write-BabylonCentered -Width $width -Text ("Failed to enable account: {0}" -f $_.Exception.Message) -Color 'Red'
            }
            Wait-KeyEnter -Prompt 'Press any key to refresh profile'
            $ignoreImmediateEnter = $true
            continue
        }
        if ($profileAction -eq 'ManageGroups') {
            Invoke-ManageUserGroups -Identity $record.EmployeeId
            $ignoreImmediateEnter = $true
            continue
        }
        if ($profileAction -ne 'Mobile') {
            continue
        }

        Write-Host ''
        $prompt = 'Enter mobile (05XXXXXXXX or +972XXXXXXXXX): '
        $pad = Get-BabylonCenteredPad -Width $width -Text $prompt
        Write-Host (' ' * $pad + $prompt) -ForegroundColor Cyan -NoNewline
        $mobileInput = Read-LineWithEscape
        if ($null -eq $mobileInput) {
            return 'Menu'
        }
        Write-Host ''

        $mobileResult = ConvertTo-BabylonMobileInput -InputValue $mobileInput
        if (-not $mobileResult.IsValid) {
            Write-AdminTaskLog -Task 'Babylon' -ComputerName $record.EmployeeId -Target 'Mobile' -Result 'FAIL' -Detail $mobileResult.Error
            Write-BabylonCentered -Width $width -Text $mobileResult.Error -Color 'Yellow'
            Wait-KeyEnter -Prompt 'Press any key to continue'
            $ignoreImmediateEnter = $true
            continue
        }

        $displayName = if (-not [string]::IsNullOrWhiteSpace($record.EnglishName)) { $record.EnglishName } else { $record.EmployeeId }
        $saved = Save-BabylonPhoneCsv -Name $displayName -EmployeeID $record.EmployeeId -Mobile $mobileResult.Value
        if ($saved) {
            Write-AdminTaskLog -Task 'Babylon' -ComputerName $record.EmployeeId -Target 'MobileCsv' -Result 'OK' -Detail ("Updated to {0}" -f $mobileResult.Value)
            Write-BabylonCentered -Width $width -Text ('Mobile updated to {0}' -f $mobileResult.Value) -Color 'Green'
            Wait-KeyEnter -Prompt 'Press any key to refresh profile'
            $ignoreImmediateEnter = $true
        }
        else {
            Write-BabylonCentered -Width $width -Text 'Failed to save mobile to CSV file.' -Color 'Red'
            Wait-KeyEnter -Prompt 'Press any key to continue'
            $ignoreImmediateEnter = $true
        }
    }
}

function Invoke-Babylon {
    param([string]$Identity)

    $config = Get-AdminConfig
    $credential = if (-not $script:RunningAsConfigAdmin) { Get-AdminCredential } else { $null }
    Import-BabylonPhoneCsv

    if (-not $config) {
        Write-Host 'Config not found. Run first-time setup from the main menu.' -ForegroundColor Red
        Wait-KeyEnter
        return
    }

    if (-not [string]::IsNullOrWhiteSpace($Identity)) {
        $width = Get-ConsoleWidth
        $record = $null
        if ($Identity -match '^E\d{6}$' -or $Identity -match '^TC\d{5}$') {
            $record = Get-BabylonPreferredRecordByEmployeeId -EmployeeId $Identity -Config $config -Credential $credential
        }
        else {
            $record = Get-BabylonRecordByIdentity -Identity $Identity -Config $config -Credential $credential
        }
        if ($record) {
            $profileAction = Show-BabylonProfile -Record $record -Config $config -Credential $credential
            Write-AdminTaskLog -Task 'Babylon' -ComputerName $record.EmployeeId -Target 'End' -Result 'OK' -Detail ("ProfileAction={0} (from Identity)" -f $profileAction)
            return
        }
        Show-TaskScreen -Title 'Babylon' -Description 'Search by name, employee ID (logon/samAccountName), email, or phone.'
        Write-BabylonCentered -Width $width -Text 'User not found or cannot resolve user.' -Color 'Yellow'
        Wait-KeyEnter
        return
    }

    $searchAgain = $true
    while ($searchAgain) {
        $searchAgain = $false
        Show-TaskScreen -Title 'Babylon' -Description 'Search by name, employee ID (logon/samAccountName), email, or phone.'

        $width = Get-ConsoleWidth
        $prompt = 'Search: '
        $padPrompt = Get-BabylonCenteredPad -Width $width -Text ($prompt + (' ' * 12))
        Write-Host (' ' * $padPrompt + $prompt) -ForegroundColor Cyan -NoNewline
        $query = Read-LineWithEscape
        if ($null -eq $query) {
            return
        }

        $query = $query.Trim()
        Write-Host ''

        if ([string]::IsNullOrWhiteSpace($query)) {
            Write-BabylonCentered -Width $width -Text 'Search cannot be empty.' -Color 'Yellow'
            if (Read-BabylonSearchAgain -Width $width) {
                $searchAgain = $true
            }
            continue
        }

        $normalizedQuery = Get-BabylonNormalizedText -Text $query
        $digitQuery = Get-BabylonDigitsOnly -Text $query
        if ($normalizedQuery.Length -lt 2 -and $digitQuery.Length -lt 3) {
            Write-BabylonCentered -Width $width -Text 'Enter at least 2 letters or 3 digits.' -Color 'Yellow'
            if (Read-BabylonSearchAgain -Width $width) {
                $searchAgain = $true
            }
            continue
        }

        Write-AdminTaskLog -Task 'Babylon' -ComputerName $query -Target 'Start' -Result 'OK' -Detail ("Query={0}" -f $query)

        $candidates = @()
        Write-ProgressLine 'Searching AD...'
        try {
            $candidates = @(Search-BabylonUsers -Query $query -Config $config -Credential $credential)
        }
        catch {
            Write-AdminTaskLog -Task 'Babylon' -ComputerName $query -Target 'AD' -Result 'FAIL' -Detail $_.Exception.Message
            Write-BabylonCentered -Width $width -Text ("AD search failed: {0}" -f $_.Exception.Message) -Color 'Red'
            if (Read-BabylonSearchAgain -Width $width) {
                $searchAgain = $true
            }
            continue
        }

        Write-ProgressLine -Clear
        $queryContext = Get-BabylonQueryContext -Query $query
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

        $results = @($results | Sort-Object @{ Expression = 'Score'; Descending = $true }, @{ Expression = { if (Test-BabylonPreferredAccount -Record $_.Record) { 0 } else { 1 } }; Ascending = $true }, @{ Expression = { $_.Record.EnglishName } })

        if ($results.Count -eq 0) {
            Write-AdminTaskLog -Task 'Babylon' -ComputerName $query -Target 'AD' -Result 'Skip' -Detail 'No matching users'
            Write-BabylonCentered -Width $width -Text 'No matching users found.' -Color 'Yellow'
            if (Read-BabylonSearchAgain -Width $width) {
                $searchAgain = $true
            }
            continue
        }

        Write-AdminTaskLog -Task 'Babylon' -ComputerName $query -Target 'AD' -Result 'OK' -Detail ("Matches={0}" -f $results.Count)

        $selectedRecord = $null
        if ($results.Count -eq 1) {
            $selectedRecord = $results[0].Record
        }
        else {
            $lineLen = 72
            Write-BabylonCentered -Width $width -Text 'Multiple users found. Select one:' -Color 'Cyan'
            Write-BabylonCentered -Width $width -Text ('=' * $lineLen) -Color 'DarkGray'

            for ($i = 0; $i -lt $results.Count; $i++) {
                $record = $results[$i].Record
                $mailDisplay = if ($record.Mail) { $record.Mail } else { (Get-BabylonUnavailableText) }
                $line = "{0}. {1} | {2} | {3}" -f ($i + 1), $record.EnglishName, $record.EmployeeId, $mailDisplay
                $lineColor = if (Test-BabylonPreferredAccount -Record $record) { 'Green' } elseif ($record.Mail) { 'White' } else { 'DarkGray' }
                Write-BabylonCentered -Width $width -Text $line -Color $lineColor
            }

            Write-BabylonCentered -Width $width -Text ('=' * $lineLen) -Color 'DarkGray'
            do {
                $selection = Read-BabylonNumberSelection -Width $width -Maximum $results.Count
                if ($null -eq $selection) {
                    return
                }
                if ($selection -ge 1 -and $selection -le $results.Count) {
                    $selectedRecord = $results[$selection - 1].Record
                    break
                }

                Write-BabylonCentered -Width $width -Text 'Invalid selection.' -Color 'Yellow'
            } while ($true)

            Write-AdminTaskLog -Task 'Babylon' -ComputerName $query -Target 'Select' -Result 'OK' -Detail ("Selected={0}" -f $selectedRecord.EmployeeId)
        }

        $profileAction = Show-BabylonProfile -Record $selectedRecord -Config $config -Credential $credential
        Write-AdminTaskLog -Task 'Babylon' -ComputerName $selectedRecord.EmployeeId -Target 'End' -Result 'OK' -Detail ("ProfileAction={0}" -f $profileAction)

        if ($profileAction -eq 'Search') {
            $searchAgain = $true
        }
        else {
            return
        }
    }
}
