<#
    Autopilot Enrollment - Import CSV to Intune Autopilot, wait for device, assign user, set name, add Entra groups.
    Uses WindowsAutoPilotIntune module, Babylon for main-account resolution, Computer Name Finder naming (Global/DBGW).
    Writes a dedicated log to Logs\Autopilot_yyyy-MM-dd.log for tracing AD -> Entra search -> assignment flow.
#>

if (-not ('CloudAutomation.AEConsoleNative' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;

namespace CloudAutomation
{
    public static class AEConsoleNative
    {
        [DllImport("kernel32.dll", SetLastError = true)]
        public static extern IntPtr GetStdHandle(int nStdHandle);

        [DllImport("kernel32.dll", SetLastError = true)]
        public static extern bool GetConsoleMode(IntPtr hConsoleHandle, out int lpMode);

        [DllImport("kernel32.dll", SetLastError = true)]
        public static extern bool SetConsoleMode(IntPtr hConsoleHandle, int mode);
    }
}
'@
}

$script:AEQuickEditHandle = [IntPtr]::Zero
$script:AEQuickEditOriginalMode = 0

function Disable-AEQuickEdit {
    try {
        $handle = [CloudAutomation.AEConsoleNative]::GetStdHandle(-10) # STD_INPUT_HANDLE
        if ($handle -eq [IntPtr]::Zero) { return }
        $mode = 0
        if (-not [CloudAutomation.AEConsoleNative]::GetConsoleMode($handle, [ref]$mode)) { return }
        $script:AEQuickEditHandle = $handle
        $script:AEQuickEditOriginalMode = $mode
        $newMode = $mode -band (-bnot 0x40) # clear ENABLE_QUICK_EDIT_MODE
        [void][CloudAutomation.AEConsoleNative]::SetConsoleMode($handle, $newMode)
    }
    catch { }
}

function Restore-AEQuickEdit {
    try {
        if ($script:AEQuickEditHandle -ne [IntPtr]::Zero -and $script:AEQuickEditOriginalMode -ne 0) {
            [void][CloudAutomation.AEConsoleNative]::SetConsoleMode($script:AEQuickEditHandle, $script:AEQuickEditOriginalMode)
        }
    }
    catch { }
}

function Write-AEAutopilotLog {
    param([string]$Section, [string]$Detail)
    $logRoot = if ($Global:LogPath) { $Global:LogPath } else { Join-Path $PSScriptRoot '..\Logs' }
    if (-not (Test-Path -LiteralPath $logRoot)) { New-Item -ItemType Directory -Path $logRoot -Force | Out-Null }
    $date = Get-Date -Format 'dd-MM-yyyy'
    $logFile = Join-Path $logRoot ("Autopilot {0}.log" -f $date)
    $timestamp = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
    $line = "$timestamp | $Section | $Detail"
    Add-Content -LiteralPath $logFile -Value $line -Encoding UTF8
}


function Show-AECsvFileDialog {
    try {
        Add-Type -AssemblyName System.Windows.Forms
        $dialog = New-Object System.Windows.Forms.OpenFileDialog
        $dialog.Title = 'Select Autopilot CSV file(s)'
        $dialog.Filter = 'CSV files (*.csv)|*.csv'
        $dialog.Multiselect = $true
        $result = $dialog.ShowDialog()
        if ($result -eq [System.Windows.Forms.DialogResult]::OK -and $dialog.FileNames.Count -gt 0) {
            return $dialog.FileNames
        }
    }
    catch {
        return $null
    }
    return $null
}

function Get-AENextDeviceNameGlobal {
    param(
        [string]$EmployeeId,
        [string]$DeviceType,
        $Config,
        [System.Management.Automation.PSCredential]$Credential
    )
    $empId = $EmployeeId.Trim().ToUpperInvariant()
    $isTC = $empId.StartsWith('TC')
    $isLaptop = $DeviceType -match '^(L|N|Laptop)$'
    $typeSuffix = if ($isLaptop) { if ($isTC) { 'NB' } else { 'N' } } else { 'D' }
    $searchPrefix = 'DBGW' + $empId
    $empPattern = if ($isTC) { 'TC\d{5,6}' } else { 'E\d{5,6}' }
    $suffixPattern = [regex]::Escape($typeSuffix) + '(\d*)$'
    $strictRegex = [regex]::new('^DBGW' + $empPattern + $suffixPattern)

    $names = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $siteCode = $Global:SccmSiteCode
    $sccmServer = $Global:SccmSiteServer
    if (-not $siteCode -or -not $sccmServer) {
        return $searchPrefix + $typeSuffix
    }
    try {
        $wql = "SELECT Name FROM SMS_R_System WHERE Name LIKE '{0}%'" -f ($searchPrefix -replace "'", "''")
        $wmiParams = @{
            Namespace    = "root\sms\site_$siteCode"
            Query        = $wql
            ComputerName = $sccmServer
            ErrorAction  = 'Stop'
        }
        if ($Credential) { $wmiParams['Credential'] = $Credential }
        $sccmDevices = Get-WmiObject @wmiParams
        foreach ($d in $sccmDevices) { if ($d.Name) { [void]$names.Add($d.Name) } }
    }
    catch {
        return $searchPrefix + $typeSuffix
    }

    $nameList = @($names)
    $matching = @($nameList | Where-Object { $strictRegex.IsMatch($_) })
    $isDesktopType = ($typeSuffix -eq 'D')
    $maxNum = 0
    foreach ($n in $matching) {
        $m = $strictRegex.Match($n)
        if ($m.Success -and $m.Groups.Count -gt 1) {
            $numStr = $m.Groups[1].Value
            $num = if ([string]::IsNullOrEmpty($numStr)) { 1 } else { [int]::Parse($numStr) }
            if ($num -gt $maxNum) { $maxNum = $num }
        }
    }
    $nextNum = $maxNum + 1
    if ($isDesktopType) {
        return $searchPrefix + 'D' + [string]$nextNum
    }
    return $searchPrefix + $typeSuffix + $(if ($nextNum -gt 1) { [string]$nextNum } else { '' })
}

function Get-AEAutopilotDeviceIdBySerialV1 {
    <#
    Get Autopilot device id from Graph v1.0 by serial (so updateDeviceProperties uses an id v1.0 knows).
    #>
    param([Parameter(Mandatory = $true)][string]$Serial)
    $trimmedSerial = $Serial.Trim()
    $ser = $trimmedSerial -replace "'", "''"
    $filter = "serialNumber eq '$ser'"
    $uri = "https://graph.microsoft.com/v1.0/deviceManagement/windowsAutopilotDeviceIdentities?`$filter=$([uri]::EscapeDataString($filter))&`$select=id,serialNumber"
    try {
        $res = Invoke-GraphApi -Method GET -Uri $uri -ErrorAction Stop
        $dev = @($res.value) | Where-Object { [string]$_.serialNumber -eq $trimmedSerial } | Select-Object -First 1
        if ($dev -and $dev.id) { return $dev.id }
    }
    catch {
        Write-AEAutopilotLog -Section 'AutopilotLookup' -Detail ("Primary serial lookup failed for '{0}': {1}" -f $trimmedSerial, $_.Exception.Message)
        if ($_.Exception.Message -notmatch '500|InternalServerError') { return $null }
    }

    $pageUri = "https://graph.microsoft.com/v1.0/deviceManagement/windowsAutopilotDeviceIdentities?`$select=id,serialNumber&`$top=200"
    $pageCount = 0
    $maxPages = 25
    while (-not [string]::IsNullOrWhiteSpace($pageUri) -and $pageCount -lt $maxPages) {
        $pageCount++
        try {
            $page = Invoke-GraphApi -Method GET -Uri $pageUri -ErrorAction Stop
        }
        catch {
            Write-AEAutopilotLog -Section 'AutopilotLookup' -Detail ("Fallback page scan failed for '{0}' on page {1}: {2}" -f $trimmedSerial, $pageCount, $_.Exception.Message)
            return $null
        }

        $match = @($page.value) | Where-Object { [string]$_.serialNumber -eq $trimmedSerial } | Select-Object -First 1
        if ($match -and $match.id) {
            Write-AEAutopilotLog -Section 'AutopilotLookup' -Detail ("Matched '{0}' by fallback page scan on page {1}" -f $trimmedSerial, $pageCount)
            return $match.id
        }

        $pageUri = $page.'@odata.nextLink'
    }

    if ($pageCount -ge $maxPages -and -not [string]::IsNullOrWhiteSpace($pageUri)) {
        Write-AEAutopilotLog -Section 'AutopilotLookup' -Detail ("Fallback page scan hit the {0}-page limit for '{1}'" -f $maxPages, $trimmedSerial)
    }

    return $null
}

function Invoke-AEUpdateAutopilotDeviceProperties {
    <#
    Updates Autopilot device properties via Graph v1.0 updateDeviceProperties (avoids module beta/404).
    In the API: DisplayName = device/computer name (e.g. DBGW062006N); AddressableUserName = assigned user's display name (e.g. "John Doe").
    #>
    param(
        [Parameter(Mandatory = $true)]
        [string]$Id,
        [string]$UserPrincipalName,
        [string]$AddressableUserName,
        [string]$DisplayName,  # device/computer name in Intune
        [string]$GroupTag
    )
    $body = @{}
    if (-not [string]::IsNullOrWhiteSpace($UserPrincipalName)) { $body['userPrincipalName'] = $UserPrincipalName }
    if (-not [string]::IsNullOrWhiteSpace($AddressableUserName)) { $body['addressableUserName'] = $AddressableUserName }
    if (-not [string]::IsNullOrWhiteSpace($DisplayName)) { $body['displayName'] = $DisplayName }
    if (-not [string]::IsNullOrWhiteSpace($GroupTag)) { $body['groupTag'] = $GroupTag }
    if ($body.Count -eq 0) { return }

    $path = "deviceManagement/windowsAutopilotDeviceIdentities/$Id/updateDeviceProperties"
    try {
        $uri = "https://graph.microsoft.com/v1.0/$path"
        Invoke-GraphApi -Method POST -Uri $uri -Body $body -ErrorAction Stop
        return
    }
    catch {
        $errMsg = $_.Exception.Message
        if ($errMsg -match 'NotFound|404|not found') {
            try {
                $uriBeta = "https://graph.microsoft.com/beta/$path"
                Invoke-GraphApi -Method POST -Uri $uriBeta -Body $body -ErrorAction Stop
                return
            }
            catch { throw }
        }
        throw
    }
}

function Select-AEEntraUserMatch {
    param(
        [Parameter(Mandatory)]
        [array]$Candidates,
        [int]$Width,
        [string]$PromptTitle = 'Multiple Entra users found. Select one:'
    )

    if (-not $Candidates -or $Candidates.Count -eq 0) {
        return [pscustomobject]@{
            Cancelled = $false
            User      = $null
        }
    }

    $selectionWidth = if ($Width -gt 0) { $Width } else { Get-ConsoleWidth }
    Write-Centered $PromptTitle 'Yellow'
    Write-Centered ('=' * 72) 'DarkGray'
    for ($i = 0; $i -lt $Candidates.Count; $i++) {
        $candidate = $Candidates[$i]
        $displayName = if ($candidate.displayName) { [string]$candidate.displayName } else { 'No display name' }
        $mail = if ($candidate.mail) { [string]$candidate.mail } else { 'No mail' }
        $upn = if ($candidate.userPrincipalName) { [string]$candidate.userPrincipalName } else { 'No UPN' }
        Write-Centered ("{0}. {1} | {2} | {3}" -f ($i + 1), $displayName, $mail, $upn) 'White'
    }
    Write-Centered ('=' * 72) 'DarkGray'

    do {
        $selection = Read-BabylonNumberSelection -Width $selectionWidth -Maximum $Candidates.Count
        if ($null -eq $selection) {
            return [pscustomobject]@{
                Cancelled = $true
                User      = $null
            }
        }
        if ($selection -ge 1 -and $selection -le $Candidates.Count) {
            return [pscustomobject]@{
                Cancelled = $false
                User      = $Candidates[$selection - 1]
            }
        }

        Write-Centered 'Invalid selection.' 'Yellow'
    } while ($true)
}

function Get-AEEntraUserByMailOrDisplayName {
    <#
    Find user in Entra by mail or display name only (no AD UPN - AD UPN like e123456@corp.example.com often does not match Entra).
    Tries: mail (exact), then displayName (exact), then displayName startswith (so "John Doe" matches "John Doe [SC]").
    Returns the Entra user's UPN (e.g. john.doe@example.com) for the assignment API.
    #>
    param(
        [string]$Mail,
        [string]$DisplayName,
        [int]$SelectionWidth = 0,
        [string]$SelectionPrompt = 'Select the correct Entra user:'
    )

    $script:LastEntraLookupError = $null
    $script:LastEntraLookupAmbiguous = $false
    if ([string]::IsNullOrWhiteSpace($Mail) -and [string]::IsNullOrWhiteSpace($DisplayName)) {
        Write-AEAutopilotLog -Section 'EntraSearch' -Detail 'Inputs empty: Mail and DisplayName both empty; skipping'
        return [pscustomobject]@{
            User      = $null
            Cancelled = $false
        }
    }
    $safeMail = if ([string]::IsNullOrWhiteSpace($Mail)) { '' } else { $Mail.Trim() -replace "'", "''" }
    $safeDisplay = if ([string]::IsNullOrWhiteSpace($DisplayName)) { '' } else { $DisplayName.Trim() -replace "'", "''" }
    Write-AEAutopilotLog -Section 'EntraSearch' -Detail "Inputs: Mail='$safeMail' DisplayName='$safeDisplay'"
    $select = 'id,userPrincipalName,displayName,mail'

    $attempts = @()
    if (-not [string]::IsNullOrWhiteSpace($safeMail)) {
        $attempts += @{ Api = 'v1.0'; Filter = "mail eq '$safeMail'"; MatchType = 'MailExact' }
        $attempts += @{ Api = 'beta'; Filter = "mail eq '$safeMail'"; MatchType = 'MailExact' }
    }
    if (-not [string]::IsNullOrWhiteSpace($safeDisplay)) {
        $attempts += @{ Api = 'v1.0'; Filter = "displayName eq '$safeDisplay'"; MatchType = 'DisplayNameExact' }
        $attempts += @{ Api = 'beta'; Filter = "displayName eq '$safeDisplay'"; MatchType = 'DisplayNameExact' }
        $attempts += @{ Api = 'v1.0'; Filter = "startswith(displayName,'$safeDisplay')"; MatchType = 'DisplayNameStartsWith' }
        $attempts += @{ Api = 'beta'; Filter = "startswith(displayName,'$safeDisplay')"; MatchType = 'DisplayNameStartsWith' }
    }
    $attemptIndex = 0
    foreach ($a in $attempts) {
        $attemptIndex++
        Write-AEAutopilotLog -Section 'EntraSearch' -Detail "Attempt $attemptIndex ($($a.Api)): Filter=$($a.Filter)"
        try {
            $uri = "https://graph.microsoft.com/$($a.Api)/users?`$filter=$([uri]::EscapeDataString($a.Filter))&`$select=$select"
            $res = Invoke-GraphApi -Method GET -Uri $uri -ErrorAction Stop
            $matches = @()
            $seenIds = New-Object System.Collections.Generic.HashSet[string]
            foreach ($user in @($res.value)) {
                if (-not $user -or -not $user.id) { continue }
                $userId = [string]$user.id
                if ($seenIds.Add($userId)) {
                    $matches += $user
                }
            }
            if ($matches.Count -eq 1) {
                $user = $matches[0]
                $entraUpn = [string]$user.userPrincipalName
                Write-AEAutopilotLog -Section 'EntraSearch' -Detail "Found (attempt ${attemptIndex}) Id=$($user.id) userPrincipalName=$entraUpn"
                return [pscustomobject]@{
                    User      = [pscustomobject]@{
                        Id                = $user.id
                        UserPrincipalName = $user.userPrincipalName
                        DisplayName       = $user.displayName
                        Mail              = $user.mail
                    }
                    Cancelled = $false
                }
            }
            if ($matches.Count -gt 1) {
                $script:LastEntraLookupAmbiguous = $true
                Write-AEAutopilotLog -Section 'EntraSearch' -Detail "Attempt ${attemptIndex} returned $($matches.Count) matches; operator selection required"
                if ($SelectionWidth -gt 0) {
                    $selection = Select-AEEntraUserMatch -Candidates $matches -Width $SelectionWidth -PromptTitle $SelectionPrompt
                    if ($selection.Cancelled) {
                        $script:LastEntraLookupError = 'User selection cancelled'
                        return [pscustomobject]@{
                            User      = $null
                            Cancelled = $true
                        }
                    }
                    if ($selection.User -and $selection.User.id) {
                        $selectedUser = $selection.User
                        Write-AEAutopilotLog -Section 'EntraSearch' -Detail "Selected Id=$($selectedUser.id) userPrincipalName=$($selectedUser.userPrincipalName)"
                        return [pscustomobject]@{
                            User      = [pscustomobject]@{
                                Id                = $selectedUser.id
                                UserPrincipalName = $selectedUser.userPrincipalName
                                DisplayName       = $selectedUser.displayName
                                Mail              = $selectedUser.mail
                            }
                            Cancelled = $false
                        }
                    }
                }

                $script:LastEntraLookupError = "Multiple matching users found for filter: $($a.Filter)"
                return [pscustomobject]@{
                    User      = $null
                    Cancelled = $false
                }
            }
            Write-AEAutopilotLog -Section 'EntraSearch' -Detail "Attempt ${attemptIndex} - no user in response (0 results)"
        }
        catch {
            $script:LastEntraLookupError = $_.Exception.Message
            Write-AEAutopilotLog -Section 'EntraSearch' -Detail ("Attempt $attemptIndex FAIL - " + $_.Exception.Message)
        }
    }
    Write-AEAutopilotLog -Section 'EntraSearch' -Detail "Not found after $attemptIndex attempts. LastError=$($script:LastEntraLookupError)"
    return [pscustomobject]@{
        User      = $null
        Cancelled = $false
    }
}

function Get-AEEntraGroupIdByDisplayName {
    param([string]$DisplayName)
    if ([string]::IsNullOrWhiteSpace($DisplayName)) { return $null }
    $filter = "displayName eq '$($DisplayName -replace "'", "''")'"
    $uri = "https://graph.microsoft.com/v1.0/groups?`$filter=$([uri]::EscapeDataString($filter))&`$select=id"
    try {
        $res = Invoke-GraphApi -Method GET -Uri $uri -ErrorAction Stop
        $grp = @($res.value) | Select-Object -First 1
        if ($grp -and $grp.id) { return $grp.id }
    }
    catch { }
    return $null
}

function Test-AEUserMemberOfGroup {
    param([string]$UserId, [string]$GroupId)
    if ([string]::IsNullOrWhiteSpace($UserId) -or [string]::IsNullOrWhiteSpace($GroupId)) { return $false }
    try {
        $uri = "https://graph.microsoft.com/v1.0/users/$UserId/memberOf?`$filter=id eq '$GroupId'"
        $res = Invoke-GraphApi -Method GET -Uri $uri -ErrorAction Stop
        return ($res.value -and @($res.value).Count -gt 0)
    }
    catch { return $false }
}

function Add-AEUserToGroupAndVerify {
    param(
        [string]$UserId,
        [string]$GroupDisplayName,
        [string]$Serial,
        [string]$TaskName
    )
    $groupId = Get-AEEntraGroupIdByDisplayName -DisplayName $GroupDisplayName
    if (-not $groupId) {
        Write-AdminTaskLog -Task $TaskName -ComputerName $Serial -Target $GroupDisplayName -Result 'FAIL' -Detail 'Group not found'
        Write-AEAutopilotLog -Section 'GroupAdd' -Detail "Serial=$Serial Group='$GroupDisplayName' Result=GroupNotFound"
        return [pscustomobject]@{
            Group  = $GroupDisplayName
            Status = 'Fail'
            Error  = 'Group not found'
        }
    }
    # Explicit idempotency: if user is already a member, skip POST and treat as OK/AlreadyMember
    $already = Test-AEUserMemberOfGroup -UserId $UserId -GroupId $groupId
    if ($already) {
        Write-AdminTaskLog -Task $TaskName -ComputerName $Serial -Target $GroupDisplayName -Result 'OK' -Detail 'Already member'
        Write-AEAutopilotLog -Section 'GroupAdd' -Detail "Serial=$Serial Group='$GroupDisplayName' Result=AlreadyMember (pre-check)"
        return [pscustomobject]@{
            Group  = $GroupDisplayName
            Status = 'AlreadyMember'
            Error  = $null
        }
    }
    $refUri = "https://graph.microsoft.com/v1.0/groups/$groupId/members/`$ref"
    # Use users/ reference for adding a user; body must be exact JSON for Graph (string to avoid ConvertTo-Json quirks with @odata.id)
    $refUrl = "https://graph.microsoft.com/v1.0/users/$UserId"
    $body = '{"@odata.id":"' + $refUrl + '"}'
    try {
        Invoke-GraphApi -Method POST -Uri $refUri -Body $body -ErrorAction Stop
        Write-AEAutopilotLog -Section 'GroupAdd' -Detail "Serial=$Serial Group='$GroupDisplayName' Result=OK"
        Write-AdminTaskLog -Task $TaskName -ComputerName $Serial -Target $GroupDisplayName -Result 'OK' -Detail 'Added'
        return [pscustomobject]@{
            Group  = $GroupDisplayName
            Status = 'Added'
            Error  = $null
        }
    }
    catch {
        $errMsg = $_.Exception.Message
        if ($errMsg -match 'already exist|already a member|added object references already exist') {
            Write-AdminTaskLog -Task $TaskName -ComputerName $Serial -Target $GroupDisplayName -Result 'OK' -Detail 'Already member'
            Write-AEAutopilotLog -Section 'GroupAdd' -Detail "Serial=$Serial Group='$GroupDisplayName' Result=AlreadyMember"
            return [pscustomobject]@{
                Group  = $GroupDisplayName
                Status = 'AlreadyMember'
                Error  = $null
            }
        }
        Write-AdminTaskLog -Task $TaskName -ComputerName $Serial -Target $GroupDisplayName -Result 'FAIL' -Detail $errMsg
        Write-AEAutopilotLog -Section 'GroupAdd' -Detail "Serial=$Serial Group='$GroupDisplayName' Result=FAIL Error=$errMsg"
        if ($errMsg -match '400|Bad Request') {
            Write-Centered "Group '$GroupDisplayName': add failed (may be dynamic or not support members). See log." 'Yellow'
        }
        return [pscustomobject]@{
            Group  = $GroupDisplayName
            Status = 'Fail'
            Error  = $errMsg
        }
    }
}

function Invoke-AutopilotEnrollment {
    $config = Get-AdminConfig
    $credential = if (-not $script:RunningAsConfigAdmin) { Get-AdminCredential } else { $null }

    if (-not $config) {
        Write-Host 'Config not found. Run first-time setup from the main menu.' -ForegroundColor Red
        Wait-KeyEnter
        return
    }

    if ($Global:CloudMode -eq 'Off' -or -not $Global:CloudState.CloudOk) {
        Write-Centered 'Cloud is off or not connected. Connect via [R] Reconnect and ensure Graph is signed in.' 'Yellow'
        Wait-KeyEnter
        return
    }

    if (-not (Get-Command 'Get-BabylonPreferredRecordByEmployeeId' -ErrorAction SilentlyContinue)) {
        $babylonScript = Join-Path $PSScriptRoot 'Babylon.ps1'
        if (Test-Path -LiteralPath $babylonScript) {
            . $babylonScript
        }
    }

    if (-not (Get-Module -Name WindowsAutoPilotIntune)) {
        $modulePath = Join-Path $PSScriptRoot '..\Modules\WindowsAutoPilotIntune'
        $moduleFile = Join-Path $modulePath 'WindowsAutoPilotIntune.psd1'
        if (Test-Path -LiteralPath $moduleFile) {
            Import-Module $modulePath -ErrorAction Stop
        }
        else {
            try {
                Import-Module WindowsAutoPilotIntune -ErrorAction Stop
            } catch {
                Write-Centered 'WindowsAutoPilotIntune module not found.' 'Red'
                Wait-KeyEnter
                return
            }
        }
    }

    $quickEditDisabled = $false
    try {
        Disable-AEQuickEdit
        $quickEditDisabled = $true

        $searchAgain = $true
        while ($searchAgain) {
            $searchAgain = $false
            try {
            Show-TaskScreen -Title 'Autopilot Enrollment' -Description 'Import CSV to Autopilot, assign user, set device name, add Entra groups by group tag.'

            $width = Get-ConsoleWidth
            $searchAgainPrompt = 'Search again? (Y / Enter) || Escape = menu '
            $config = Get-AdminConfig
            $credential = if (-not $script:RunningAsConfigAdmin) { Get-AdminCredential } else { $null }

            $serials = @()
            $deviceResults = @{}
            $preResolvedUserBySerial = @{}
            $deviceTypeBySerial = @{}
            $laptopPrompt = 'Laptop or Desktop? (L/D) '
            Write-Centered 'Opening file picker...' 'Cyan'
            $selectedFiles = Show-AECsvFileDialog
            if (-not $selectedFiles -or $selectedFiles.Count -eq 0) {
                Write-Centered 'No files selected.' 'Yellow'
                if (Read-SearchAgainPrompt -Width $width -Prompt $searchAgainPrompt) { $searchAgain = $true }
                continue
            }
            $csvFiles = @($selectedFiles | ForEach-Object { Get-Item -LiteralPath $_ } | Sort-Object Name -Unique)

            $rowsBySerial = @{}
            foreach ($csvFile in $csvFiles) {
                try {
                    $content = Get-Content -LiteralPath $csvFile.FullName -Raw -Encoding UTF8
                    $csv = $content | ConvertFrom-Csv
                    if (-not $csv) { continue }
                    foreach ($row in @($csv)) {
                        $serial = $null
                        $hash = $null
                        $groupTag = ''
                        $assignedUser = ''
                        if ($row.PSObject.Properties['Device Serial Number']) { $serial = [string]$row.'Device Serial Number'.Trim() }
                        elseif ($row.PSObject.Properties['SerialNumber']) { $serial = [string]$row.SerialNumber.Trim() }
                        if ($row.PSObject.Properties['Hardware Hash']) { $hash = [string]$row.'Hardware Hash'.Trim() }
                        elseif ($row.PSObject.Properties['HardwareHash']) { $hash = [string]$row.HardwareHash.Trim() }
                        if ([string]::IsNullOrWhiteSpace($serial) -or [string]::IsNullOrWhiteSpace($hash)) { continue }
                        if ($row.PSObject.Properties['Group Tag']) { $groupTag = [string]$row.'Group Tag'.Trim() }
                        if ($row.PSObject.Properties['Assigned User']) { $assignedUser = [string]$row.'Assigned User'.Trim() }
                        $key = $serial.ToUpperInvariant()
                        if (-not $rowsBySerial.ContainsKey($key)) {
                            $rowsBySerial[$key] = [pscustomobject]@{
                                SerialNumber = $serial
                                HardwareHash = $hash
                                GroupTag     = $groupTag
                                AssignedUser = $assignedUser
                            }
                        }
                    }
                }
                catch {
                    Write-AdminTaskLog -Task 'Autopilot Enrollment' -ComputerName $csvFile.Name -Target 'CSV' -Result 'FAIL' -Detail $_.Exception.Message
                }
            }

            $serials = @($rowsBySerial.Values)
            if ($serials.Count -eq 0) {
                Write-Centered 'No valid device rows (Device Serial Number, Hardware Hash) found in CSV(s).' 'Red'
                if (Read-SearchAgainPrompt -Width $width -Prompt $searchAgainPrompt) { $searchAgain = $true }
                continue
            }

            # Employee ID per serial (before import)
            $serialsWithEmployee = @()
            foreach ($r in $serials) {
                $serial = $r.SerialNumber
                $empPromptCSV = "Employee ID for serial ${serial} (e.g. E123456 or TC12345): "
                $padEmpCSV = [Math]::Max(0, [int](($width - $empPromptCSV.Length) / 2))
                $userRecord = $null
                try {
                    do {
                        Write-Host (' ' * $padEmpCSV + $empPromptCSV) -ForegroundColor Cyan -NoNewline
                        $empInput = Read-LineWithEscape
                        if ($null -eq $empInput) { return }
                        $empId = $empInput.Trim()
                        if ([string]::IsNullOrWhiteSpace($empId)) {
                            Write-Centered 'Employee ID cannot be empty.' 'Yellow'
                            continue
                        }
                        $empId = $empId.ToUpperInvariant()
                        $userRecord = Get-BabylonPreferredRecordByEmployeeId -EmployeeId $empId -Config $config -Credential $credential
                        if (-not $userRecord) {
                            Write-AdminTaskLog -Task 'Autopilot Enrollment' -ComputerName $serial -Target 'User' -Result 'FAIL' -Detail "No user for $empId"
                            Write-Centered "No user found for Employee ID $empId (or no main account)." 'Red'
                            Write-Centered 'Re-enter Employee ID (Y) or skip this device (N)?' 'Cyan'
                            $key = Read-KeyIncludeKeyDown
                            $ch = Get-KeySelectionChar -KeyInfo $key
                            if ($ch -eq 'N' -or $key.Key -eq 'Escape') {
                                Write-AdminTaskLog -Task 'Autopilot Enrollment' -ComputerName $serial -Target 'User' -Result 'Skip' -Detail 'Skipped before import'
                                break
                            }
                        }
                    } while (-not $userRecord)
                }
                catch {
                    $ux = $_.Exception.Message
                    Write-AdminTaskLog -Task 'Autopilot Enrollment' -ComputerName $serial -Target 'User' -Result 'FAIL' -Detail $ux
                    Write-Centered ("Error resolving user: {0}" -f $(if ($ux.Length -gt 80) { $ux.Substring(0, 80) + '...' } else { $ux })) 'Red'
                    continue
                }
                if ($userRecord) {
                    Add-Member -InputObject $r -NotePropertyName 'EmployeeId' -NotePropertyValue $userRecord.EmployeeId -Force
                    # Device type prompt (L/D)
                    $padLaptop = [Math]::Max(0, [int](($width - $laptopPrompt.Length) / 2))
                    Write-Host (' ' * $padLaptop + $laptopPrompt) -ForegroundColor Cyan -NoNewline
                    $deviceChosen = $false
                    while (-not $deviceChosen) {
                        $keyDevice = Read-KeyIncludeKeyDown
                        if ($keyDevice.Key -eq 'Escape') { return }
                        $charDevice = Get-KeySelectionChar -KeyInfo $keyDevice
                        if ($charDevice -eq 'L' -or $charDevice -eq 'N') {
                            Write-Host $charDevice
                            $deviceTypeBySerial[$serial] = 'N'
                            $deviceChosen = $true
                        }
                        elseif ($charDevice -eq 'D') {
                            Write-Host $charDevice
                            $deviceTypeBySerial[$serial] = 'D'
                            $deviceChosen = $true
                        }
                    }
                    $serialsWithEmployee += $r
                }
            }
            $serials = @($serialsWithEmployee)
            if ($serials.Count -eq 0) {
                Write-Centered 'No devices left (all skipped or user cancelled).' 'Yellow'
                if (Read-SearchAgainPrompt -Width $width -Prompt $searchAgainPrompt) { $searchAgain = $true }
                continue
            }

            $tempCsv = [System.IO.Path]::GetTempFileName() + '.csv'
            $header = "`"Device Serial Number`",`"Hardware Hash`",`"Group Tag`",`"Assigned User`""
            $lines = @($header)
            foreach ($r in $serials) {
                $lines += ('"{0}","{1}","{2}","{3}"' -f ($r.SerialNumber -replace '"', '""'), ($r.HardwareHash -replace '"', '""'), ($r.GroupTag -replace '"', '""'), ($r.AssignedUser -replace '"', '""'))
            }
            $lines | Set-Content -LiteralPath $tempCsv -Encoding UTF8

            Write-AdminTaskLog -Task 'Autopilot Enrollment' -ComputerName 'N/A' -Target 'Import' -Result 'OK' -Detail "Serials: $($serials.Count)"

            $importOk = $false
            try {
                Write-Centered ("Adding {0} device(s) to Autopilot (no tenant-wide wait)..." -f $serials.Count) 'Cyan'
                $importIndex = 0
                foreach ($r in $serials) {
                    if ($importIndex -gt 0) {
                        Start-Sleep -Seconds 4
                    }
                    Add-AutopilotImportedDevice -serialNumber $r.SerialNumber -hardwareIdentifier $r.HardwareHash -groupTag $r.GroupTag -assignedUser $r.AssignedUser -ErrorAction Stop
                    $importIndex++
                }
                $importOk = $true
            }
            catch {
                $importErr = $_.Exception.Message
                Write-AdminTaskLog -Task 'Autopilot Enrollment' -ComputerName 'N/A' -Target 'Import' -Result 'FAIL' -Detail $importErr
                $is429 = $importErr -match '429|TooManyRequests'
                if ($is429) {
                    Write-Centered 'Import rate limited (429 Too Many Requests).' 'Yellow'
                    Write-Centered 'Wait 90 seconds then retry (Y), or return to menu (N)?' 'Cyan'
                }
                else {
                    Write-Centered 'Import failed. See AdminTasks log for details.' 'Red'
                    Write-Centered 'Retry import (Y) or return to menu (N)?' 'Cyan'
                }
                $key = Read-KeyIncludeKeyDown
                $ch = Get-KeySelectionChar -KeyInfo $key
                if ($ch -eq 'Y') {
                    if ($is429) {
                        Write-Centered 'Waiting 90 seconds...' 'Gray'
                        Start-Sleep -Seconds 90
                    }
                    $searchAgain = $true
                }
                try { Remove-Item -LiteralPath $tempCsv -Force -ErrorAction SilentlyContinue } catch { }
                continue
            }
            try { Remove-Item -LiteralPath $tempCsv -Force -ErrorAction SilentlyContinue } catch { }

            if (-not $importOk) { continue }

            $syncOk = $false
            $syncErr = $null
            # Only back off aggressively (4–5 minutes) when we actually hit 429 rate limiting.
            # First attempt is immediate; subsequent retries wait 4 and then 5 minutes.
            $syncRetryDelays = @(0, 240, 300)
            $syncAttempt = 0
            foreach ($syncDelay in $syncRetryDelays) {
                if ($syncDelay -gt 0) {
                    Write-Centered "Sync rate limited (429). Waiting $syncDelay seconds before retry $syncAttempt..." 'Yellow'
                    Start-Sleep -Seconds $syncDelay
                }
                $syncAttempt++
                try {
                    Invoke-AutopilotSync | Out-Null
                    $syncOk = $true
                    $detail = if ($syncAttempt -gt 1) { "Invoked after 429 retry (attempt $syncAttempt)" } else { 'Invoked' }
                    Write-AdminTaskLog -Task 'Autopilot Enrollment' -ComputerName 'N/A' -Target 'Sync' -Result 'OK' -Detail $detail
                    Write-AEAutopilotLog -Section 'Sync' -Detail "Result=OK $detail"
                    break
                }
                catch {
                    $syncErr = $_.Exception.Message
                    Write-AdminTaskLog -Task 'Autopilot Enrollment' -ComputerName 'N/A' -Target 'Sync' -Result 'FAIL' -Detail $syncErr
                    Write-AEAutopilotLog -Section 'Sync' -Detail "Result=FAIL Attempt=$syncAttempt Error=$syncErr"
                    if ($syncErr -notmatch '429|TooManyRequests') { break }
                    if ($syncAttempt -ge $syncRetryDelays.Count) {
                        Write-Centered 'Sync still rate limited after retries. Continuing to wait for devices - they may still appear.' 'Yellow'
                        break
                    }
                }
            }
            if (-not $syncOk -and $syncErr -notmatch '429|TooManyRequests') {
                Write-Centered 'Sync failed (see log). Continuing to wait for devices - they may still appear.' 'Yellow'
            }

            Write-Centered 'Devices submitted. Waiting only for your device(s) by serial (not the whole tenant queue).' 'DarkGray'

            $pollIntervalMinutes = 1
            $maxWaitMinutes = 25
            $extendMinutes = 5
            $deviceResults = @{}
            foreach ($r in $serials) {
                $deviceResults[$r.SerialNumber] = [pscustomobject]@{
                    Found           = $false
                    AutopilotDevice = $null
                    GroupTag        = $r.GroupTag
                    Skipped         = $false
                    Issues          = $false
                }
            }

            foreach ($r in $serials) {
                $serial = $r.SerialNumber
                $apDevice = $null
                try {
                    $devices = @(Get-AutopilotDevice -serial $serial -ErrorAction Stop)
                    $apDevice = $devices | Where-Object { [string]$_.serialNumber -eq $serial } | Select-Object -First 1
                }
                catch { }
                if ($apDevice) {
                    $deviceResults[$serial].Found = $true
                    $deviceResults[$serial].AutopilotDevice = $apDevice
                    Write-AdminTaskLog -Task 'Autopilot Enrollment' -ComputerName $serial -Target 'Autopilot' -Result 'OK' -Detail 'Device found (quick-check)'
                    Write-Centered "Device already in Autopilot: $serial" 'Green'
                    continue
                }
                Write-Centered "Waiting for device (serial: $serial) in Autopilot..." 'Cyan'
                $elapsed = 0
                $giveUp = $false
                $thisMaxWait = $maxWaitMinutes
                while (-not $deviceResults[$serial].Found -and -not $giveUp) {
                    $apDevice = $null
                    try {
                        $devices = @(Get-AutopilotDevice -serial $serial -ErrorAction Stop)
                        $apDevice = $devices | Where-Object { [string]$_.serialNumber -eq $serial } | Select-Object -First 1
                    }
                    catch {
                        $pollErr = $_.Exception.Message
                        Write-AdminTaskLog -Task 'Autopilot Enrollment' -ComputerName $serial -Target 'Autopilot' -Result 'FAIL' -Detail $pollErr
                        $pollShort = if ($pollErr.Length -gt 80) { $pollErr.Substring(0, 80) + '...' } else { $pollErr }
                        Write-Centered ("Poll error (will retry): {0}" -f $pollShort) 'Yellow'
                    }
                    if ($apDevice) {
                        $deviceResults[$serial].Found = $true
                        $deviceResults[$serial].AutopilotDevice = $apDevice
                        Write-AdminTaskLog -Task 'Autopilot Enrollment' -ComputerName $serial -Target 'Autopilot' -Result 'OK' -Detail 'Device found'
                        Write-Centered "Device found: $serial" 'Green'
                        break
                    }
                    if ($elapsed -ge $thisMaxWait) {
                        Write-Centered 'Wait 5 more minutes? (Y / N)' 'Cyan'
                        $key = Read-KeyIncludeKeyDown
                        $ch = Get-KeySelectionChar -KeyInfo $key
                        if ($ch -eq 'Y') {
                            $thisMaxWait += $extendMinutes
                        }
                        else {
                            Write-AdminTaskLog -Task 'Autopilot Enrollment' -ComputerName $serial -Target 'Autopilot' -Result 'Skip' -Detail 'Timeout - device not found'
                            $deviceResults[$serial].Skipped = $true
                            $giveUp = $true
                        }
                    }
                    if (-not $deviceResults[$serial].Found -and -not $giveUp) {
                        Start-Sleep -Seconds ($pollIntervalMinutes * 60)
                        $elapsed += $pollIntervalMinutes
                    }
                }
            }

            foreach ($r in $serials) {
                $serial = $r.SerialNumber
                $res = $deviceResults[$serial]
                if ($res.Skipped -or -not $res.Found -or -not $res.AutopilotDevice) { continue }

                $userRecord = $null
                if ($preResolvedUserBySerial[$serial]) {
                    $userRecord = $preResolvedUserBySerial[$serial]
                }
                elseif (-not [string]::IsNullOrWhiteSpace($r.EmployeeId)) {
                    $userRecord = Get-BabylonPreferredRecordByEmployeeId -EmployeeId $r.EmployeeId -Config $config -Credential $credential
                    if (-not $userRecord) {
                        Write-AdminTaskLog -Task 'Autopilot Enrollment' -ComputerName $serial -Target 'User' -Result 'FAIL' -Detail "No user for $($r.EmployeeId)"
                        Write-Centered "No user found for Employee ID $($r.EmployeeId) (pre-entered for this serial)." 'Red'
                        $res.Issues = $true
                        continue
                    }
                }
                if (-not $userRecord) {
                    $empPrompt = "Employee ID for serial ${serial} (e.g. E123456 or TC12345): "
                    $padEmp = [Math]::Max(0, [int](($width - $empPrompt.Length) / 2))
                    try {
                        do {
                            Write-Host (' ' * $padEmp + $empPrompt) -ForegroundColor Cyan -NoNewline
                            $empInput = Read-LineWithEscape
                            if ($null -eq $empInput) { return }
                            $empId = $empInput.Trim()
                            if ([string]::IsNullOrWhiteSpace($empId)) {
                                Write-Centered 'Employee ID cannot be empty.' 'Yellow'
                                continue
                            }
                            $empId = $empId.ToUpperInvariant()
                            $userRecord = Get-BabylonPreferredRecordByEmployeeId -EmployeeId $empId -Config $config -Credential $credential
                            if (-not $userRecord) {
                                Write-AdminTaskLog -Task 'Autopilot Enrollment' -ComputerName $serial -Target 'User' -Result 'FAIL' -Detail "No user for $empId"
                                Write-Centered "No user found for Employee ID $empId (or no main account)." 'Red'
                                Write-Centered 'Re-enter Employee ID (Y) or skip this device (N)?' 'Cyan'
                                $key = Read-KeyIncludeKeyDown
                                $ch = Get-KeySelectionChar -KeyInfo $key
                                if ($ch -eq 'N' -or $key.Key -eq 'Escape') {
                                    Write-AdminTaskLog -Task 'Autopilot Enrollment' -ComputerName $serial -Target 'User' -Result 'Skip' -Detail 'User skipped'
                                    $res.Skipped = $true
                                    break
                                }
                            }
                        } while (-not $userRecord)
                    }
                    catch {
                        $ux = $_.Exception.Message
                        Write-AdminTaskLog -Task 'Autopilot Enrollment' -ComputerName $serial -Target 'User' -Result 'FAIL' -Detail $ux
                        Write-Centered ("Error resolving user: {0}" -f $(if ($ux.Length -gt 80) { $ux.Substring(0, 80) + '...' } else { $ux })) 'Red'
                        $res.Issues = $true
                        continue
                    }
                }
                if (-not $userRecord) { continue }

                # Device type prompt (L/D) if not already set from pre-entry
                if (-not $deviceTypeBySerial[$serial]) {
                    $padLaptop = [Math]::Max(0, [int](($width - $laptopPrompt.Length) / 2))
                    Write-Host (' ' * $padLaptop + $laptopPrompt) -ForegroundColor Cyan -NoNewline
                    $deviceChosen = $false
                    while (-not $deviceChosen) {
                        $keyDevice = Read-KeyIncludeKeyDown
                        if ($keyDevice.Key -eq 'Escape') { return }
                        $charDevice = Get-KeySelectionChar -KeyInfo $keyDevice
                        if ($charDevice -eq 'L' -or $charDevice -eq 'N') {
                            Write-Host $charDevice
                            $deviceTypeBySerial[$serial] = 'N'
                            $deviceChosen = $true
                        }
                        elseif ($charDevice -eq 'D') {
                            Write-Host $charDevice
                            $deviceTypeBySerial[$serial] = 'D'
                            $deviceChosen = $true
                        }
                    }
                }

                Write-Centered "Device: $serial - Assigning user $($userRecord.EmployeeId)..." 'Cyan'
                try {
                    $apDevice = $res.AutopilotDevice
                    # Prefer device id from v1.0 (by serial) so updateDeviceProperties works; fallback to beta id
                    $apId = Get-AEAutopilotDeviceIdBySerialV1 -Serial $serial
                    if (-not $apId) { $apId = $apDevice.id }
                    $intendedGroupTag = [string]$r.GroupTag
                    if ([string]::IsNullOrWhiteSpace($intendedGroupTag)) { $intendedGroupTag = [string]$apDevice.groupTag }

                    if ([string]::Compare(([string]$apDevice.groupTag), $intendedGroupTag, $true) -ne 0) {
                        try {
                            Invoke-AEUpdateAutopilotDeviceProperties -Id $apId -GroupTag $intendedGroupTag -ErrorAction Stop
                        }
                        catch {
                            Write-AdminTaskLog -Task 'Autopilot Enrollment' -ComputerName $serial -Target 'GroupTag' -Result 'FAIL' -Detail $_.Exception.Message
                        }
                        Start-Sleep -Seconds 2
                        $apDevice = Get-AutopilotDevice -id $apId -ErrorAction SilentlyContinue
                        if ($apDevice -and [string]::Compare(([string]$apDevice.groupTag), $intendedGroupTag, $true) -ne 0) {
                            Write-AdminTaskLog -Task 'Autopilot Enrollment' -ComputerName $serial -Target 'GroupTag' -Result 'FAIL' -Detail 'Verify mismatch'
                            Write-Centered 'Group tag verification failed.' 'Yellow'
                            $res.Issues = $true
                        }
                    }

                    # Entra lookup by mail or display name only; we use that user's UPN for the assignment API (Intune requires UPN for assigned user)
                    $mailForEntra = [string]$userRecord.Mail
                    $displayNameForEntra = [string]$userRecord.EnglishName
                    if ([string]::IsNullOrWhiteSpace($displayNameForEntra)) { $displayNameForEntra = [string]$userRecord.EmployeeId }
                    Write-AEAutopilotLog -Section 'ADRecord' -Detail "Serial=$serial EmployeeId=$($userRecord.EmployeeId) Mail='$mailForEntra' EnglishName='$($userRecord.EnglishName)' AD_UPN='$($userRecord.UserPrincipalName)' -> EntraSearch Mail='$mailForEntra' DisplayName='$displayNameForEntra'"
                    if ([string]::IsNullOrWhiteSpace($mailForEntra) -and [string]::IsNullOrWhiteSpace($displayNameForEntra)) {
                        Write-AEAutopilotLog -Section 'ADRecord' -Detail "Serial=$serial SKIP: No mail or display name on AD record"
                        Write-AdminTaskLog -Task 'Autopilot Enrollment' -ComputerName $serial -Target 'User' -Result 'FAIL' -Detail 'No mail or display name on record'
                        Write-Centered 'User has no E-mail or full name for Entra lookup.' 'Red'
                        $res.Issues = $true
                        continue
                    }

                    $displayName = [string]$userRecord.EnglishName
                    if ([string]::IsNullOrWhiteSpace($displayName)) { $displayName = $userRecord.EmployeeId }

                    $chosenDeviceType = if ($deviceTypeBySerial[$serial]) { $deviceTypeBySerial[$serial] } else { 'N' }
                    $deviceName = Get-AENextDeviceNameGlobal -EmployeeId $userRecord.EmployeeId -DeviceType $chosenDeviceType -Config $config -Credential $credential
                    if ([string]::IsNullOrWhiteSpace($deviceName) -or $deviceName.Length -gt 15) {
                        $fallbackSuffix = if ($chosenDeviceType -eq 'D') { 'D1' } else { 'N' }
                        $deviceName = 'DBGW' + $userRecord.EmployeeId + $fallbackSuffix
                    }
                    Write-Centered "  Assigning device name: $deviceName" 'DarkGray'

                    $entraLookup = Get-AEEntraUserByMailOrDisplayName -Mail $mailForEntra -DisplayName $displayNameForEntra -SelectionWidth $width -SelectionPrompt ("Select the correct Entra user for serial {0}:" -f $serial)
                    $entraUser = if ($entraLookup) { $entraLookup.User } else { $null }
                    if ($entraLookup -and $entraLookup.Cancelled) {
                        Write-Centered 'Entra user selection was cancelled. The device will not be assigned to a user until you retry with a confirmed match.' 'Yellow'
                    }
                    # Only pass UserPrincipalName when we found the user in Entra; passing display name or non-UPN causes 400 Bad Request
                    $upnForAssignment = if ($entraUser) { $entraUser.UserPrincipalName } else { $null }

                    # API: AddressableUserName = user's name; DisplayName = device/computer name in Intune
                    Write-AEAutopilotLog -Section 'Assignment' -Detail "Serial=$serial apId=$apId userPrincipalName='$upnForAssignment' addressableUserName='$displayName' displayName(device)='$deviceName'"
                    $assignmentDone = $false
                    try {
                        Invoke-AEUpdateAutopilotDeviceProperties -Id $apId -UserPrincipalName $upnForAssignment -AddressableUserName $displayName -DisplayName $deviceName -ErrorAction Stop
                        $assignmentDone = $true
                        Write-AEAutopilotLog -Section 'Assignment' -Detail "Serial=$serial Result=OK"
                    }
                    catch {
                        $errMsg = $_.Exception.Message
                        $is404 = $errMsg -match 'NotFound|404|not found'
                        if ($is404) {
                            $apIdRetry = Get-AEAutopilotDeviceIdBySerialV1 -Serial $serial
                            if ($apIdRetry -and $apIdRetry -ne $apId) {
                                try {
                                    Invoke-AEUpdateAutopilotDeviceProperties -Id $apIdRetry -UserPrincipalName $upnForAssignment -AddressableUserName $displayName -DisplayName $deviceName -ErrorAction Stop
                                    $assignmentDone = $true
                                    Write-AEAutopilotLog -Section 'Assignment' -Detail "Serial=$serial Result=OK (retry with apId=$apIdRetry)"
                                }
                                catch {
                                    $errMsg = $_.Exception.Message
                                }
                            }
                        }
                        if (-not $assignmentDone) {
                            Write-AEAutopilotLog -Section 'Assignment' -Detail "Serial=$serial Result=FAIL Error=$errMsg"
                            Write-AdminTaskLog -Task 'Autopilot Enrollment' -ComputerName $serial -Target 'Assignment' -Result 'FAIL' -Detail $errMsg
                            if ($errMsg -match 'NotFound|404|not found') {
                                Write-Centered 'Assignment failed: device not found (404). Check device in Intune or try again in a few minutes.' 'Red'
                            }
                            else {
                                Write-Centered "Failed to set assignment: $errMsg" 'Red'
                            }
                            $res.Issues = $true
                        }
                    }

                    # Verify display name; Intune can sync with delay so retry a few times before treating as failure
                    $verifyAttempts = 3
                    $verifyDelaySeconds = 4
                    $deviceDisplaySet = ''
                    for ($v = 0; $v -lt $verifyAttempts; $v++) {
                        if ($v -gt 0) { Start-Sleep -Seconds $verifyDelaySeconds }
                        $apDevice = Get-AutopilotDevice -id $apId -ErrorAction SilentlyContinue
                        if ($apDevice) {
                            $deviceDisplaySet = [string]$apDevice.displayName
                            if ([string]::Compare($deviceDisplaySet, $deviceName, $true) -eq 0) { break }
                        }
                    }
                    if ($apDevice) {
                        if ([string]::Compare($deviceDisplaySet, $deviceName, $true) -ne 0) {
                            $verifyDetail = "expected '{0}', got '{1}'" -f $deviceName, $deviceDisplaySet
                            Write-AEAutopilotLog -Section 'Verify' -Detail "Serial=$serial DisplayName mismatch - $verifyDetail"
                            Write-AdminTaskLog -Task 'Autopilot Enrollment' -ComputerName $serial -Target 'DisplayName' -Result 'FAIL' -Detail ("Verify mismatch: $verifyDetail")
                            # Assignment succeeded; display name may sync shortly - do not mark as Issues so summary still shows as configured if groups etc. OK
                            if ([string]::IsNullOrWhiteSpace($deviceDisplaySet)) {
                                Write-AEAutopilotLog -Section 'Verify' -Detail "Serial=$serial DisplayName empty after set; assignment succeeded, name may sync shortly"
                            }
                        }
                        if ($entraUser -and $upnForAssignment) {
                            $apUpn = [string]$apDevice.userPrincipalName
                            if ([string]::Compare($apUpn, $upnForAssignment, $true) -ne 0) {
                                Write-AEAutopilotLog -Section 'Verify' -Detail "Serial=$serial UPN mismatch - expected '$upnForAssignment', got '$apUpn'"
                                Write-AdminTaskLog -Task 'Autopilot Enrollment' -ComputerName $serial -Target 'UPN' -Result 'FAIL' -Detail 'Verify mismatch'
                                $res.Issues = $true
                            }
                        }
                    }

                    if (-not $entraUser) {
                        $searched = @()
                        if (-not [string]::IsNullOrWhiteSpace($mailForEntra)) { $searched += "mail=$mailForEntra" }
                        if (-not [string]::IsNullOrWhiteSpace($displayNameForEntra)) { $searched += "displayName=$displayNameForEntra" }
                        $detail = "User not found in Entra (searched: " + ($searched -join "; ") + ")"
                        if ($script:LastEntraLookupError) { $detail += ". Graph error: $($script:LastEntraLookupError)" }
                        Write-AEAutopilotLog -Section 'EntraResult' -Detail "Serial=$serial EntraUser=NOT_FOUND $detail"
                        Write-AdminTaskLog -Task 'Autopilot Enrollment' -ComputerName $serial -Target 'EntraUser' -Result 'FAIL' -Detail $detail
                        $res.Issues = $true
                    }
                    else {
                        Write-AEAutopilotLog -Section 'EntraResult' -Detail "Serial=$serial EntraUser=FOUND Id=$($entraUser.Id) UPN=$($entraUser.UserPrincipalName)"
                        $isRadio = [string]$intendedGroupTag -match 'radio'
                        $groupsToAdd = @('ADDSUsers', 'IT-Enrollment-Team')
                        if (-not $isRadio) {
                            $groupsToAdd += 'E-CIX-All'
                        }
                        $groupStatus = @()
                        foreach ($grp in $groupsToAdd) {
                            $status = Add-AEUserToGroupAndVerify -UserId $entraUser.Id -GroupDisplayName $grp -Serial $serial -TaskName 'Autopilot Enrollment'
                            if (-not $status -or $status.Status -eq 'Fail') { $res.Issues = $true }
                            if ($status) {
                                $groupStatus += $status
                                $msg = switch ($status.Status) { 'Added' { 'added' } 'AlreadyMember' { 'already member' } default { $status.Status.ToLower() } }
                                Write-Centered "  $grp : $msg" 'DarkGray'
                            }
                        }
                        if ($groupStatus.Count -gt 0) {
                            $already = ($groupStatus | Where-Object { $_.Status -eq 'AlreadyMember' }).Group
                            $added   = ($groupStatus | Where-Object { $_.Status -eq 'Added' }).Group
                            $failed  = ($groupStatus | Where-Object { $_.Status -eq 'Fail' }).Group
                            $summaryParts = @()
                            if ($already.Count -gt 0) { $summaryParts += ('AlreadyMember=[' + ($already -join ',') + ']') }
                            if ($added.Count -gt 0)   { $summaryParts += ('Added=[' + ($added -join ',') + ']') }
                            if ($failed.Count -gt 0)  { $summaryParts += ('Fail=[' + ($failed -join ',') + ']') }
                            $summary = if ($summaryParts.Count -gt 0) { $summaryParts -join '; ' } else { 'No groups processed' }
                            Write-AEAutopilotLog -Section 'GroupSummary' -Detail "Serial=$serial $summary"
                            Write-AdminTaskLog -Task 'Autopilot Enrollment' -ComputerName $serial -Target 'Groups' -Result 'OK' -Detail $summary
                        }
                    }
                }
                catch {
                    Write-AdminTaskLog -Task 'Autopilot Enrollment' -ComputerName $serial -Target 'Device' -Result 'FAIL' -Detail $_.Exception.Message
                    $res.Issues = $true
                    Write-Centered 'An error occurred for this device. Check the log.' 'Red'
                }
            }

            $configured = @($deviceResults.Values | Where-Object { $_.Found -and -not $_.Skipped -and -not $_.Issues }).Count
            $skipped = @($deviceResults.Values | Where-Object { $_.Skipped }).Count
            $issues = @($deviceResults.Values | Where-Object { $_.Found -and -not $_.Skipped -and $_.Issues }).Count

            Write-Host ''
            Write-Centered ('Summary: Configured {0}, Skipped {1}, Issues {2}' -f $configured, $skipped, $issues) 'Cyan'
            Write-Centered 'For detailed group membership per device, see GroupSummary entries in the Autopilot log.' 'DarkGray'
            Write-AdminTaskLog -Task 'Autopilot Enrollment' -ComputerName 'N/A' -Target 'End' -Result 'OK' -Detail "Configured=$configured Skipped=$skipped Issues=$issues"
            Write-Host ''
            if (Read-SearchAgainPrompt -Width $width -Prompt $searchAgainPrompt) { $searchAgain = $true }
        }
        catch {
            $errMsg = $_.Exception.Message
            Write-AdminTaskLog -Task 'Autopilot Enrollment' -ComputerName 'N/A' -Target 'Task' -Result 'FAIL' -Detail $errMsg
            Write-Host ''
            if ($errMsg -match '429|TooManyRequests') {
                Write-Centered 'Rate limited (429). Try again in a few minutes. Details in AdminTasks log.' 'Yellow'
            }
            else {
                $shortErr = if ($errMsg.Length -gt 120) { $errMsg.Substring(0, 120) + '...' } else { $errMsg }
                Write-Centered 'An error occurred. Details have been logged.' 'Red'
                Write-Centered $shortErr 'DarkRed'
            }
            Write-Centered 'Retry this task (Y) or return to menu (N)?' 'Cyan'
            $key = Read-KeyIncludeKeyDown
            $ch = Get-KeySelectionChar -KeyInfo $key
            if ($ch -eq 'Y') { $searchAgain = $true }
            Write-Host ''
        }
        }
    }
    finally {
        if ($quickEditDisabled) {
            Restore-AEQuickEdit
        }
    }
}
