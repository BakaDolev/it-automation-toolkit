<#
    Import Phone Numbers - Bulk import mobile numbers from a CSV or Excel file
    into the Babylon phone directory CSV.
    Requires Babylon.ps1 functions (Search-BabylonUsers, Save-BabylonPhoneCsv, etc.).
#>

function Show-ImportFileDialog {
    # Run in a dedicated STA runspace — the only reliable way to show WinForms
    # dialogs from a .bat-launched (MTA) PowerShell session.
    $rs = [System.Management.Automation.Runspaces.RunspaceFactory]::CreateRunspace()
    $rs.ApartmentState = [System.Threading.ApartmentState]::STA
    $rs.Open()

    $ps = [System.Management.Automation.PowerShell]::Create()
    $ps.Runspace = $rs
    [void]$ps.AddScript({
        Add-Type -AssemblyName System.Windows.Forms
        $d = New-Object System.Windows.Forms.OpenFileDialog
        $d.Title       = 'Select CSV or Excel file to import'
        $d.Filter      = 'Supported files (*.csv;*.xlsx;*.xls)|*.csv;*.xlsx;*.xls|CSV files (*.csv)|*.csv|Excel files (*.xlsx;*.xls)|*.xlsx;*.xls'
        $d.Multiselect = $false
        if ($d.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) { $d.FileName }
    })

    $async  = $ps.BeginInvoke()
    $result = $ps.EndInvoke($async)
    $rs.Close()
    $ps.Dispose()

    if ($result -and $result.Count -gt 0) { return [string]$result[0] }
    return $null
}

function Get-ExcelColumnLetter {
    param([int]$Index)   # 1-based
    $letter = ''
    while ($Index -gt 0) {
        $Index--
        $letter = [char](65 + ($Index % 26)) + $letter
        $Index  = [Math]::Floor($Index / 26)
    }
    return $letter
}

function Import-ExcelFile {
    param([string]$Path)

    $excel    = $null
    $workbook = $null
    try {
        $excel = New-Object -ComObject Excel.Application
        $excel.Visible       = $false
        $excel.DisplayAlerts = $false
        $workbook  = $excel.Workbooks.Open($Path, 0, $true)
        $sheet     = $workbook.Sheets.Item(1)
        $usedRange = $sheet.UsedRange
        $rowCount  = $usedRange.Rows.Count
        $colCount  = $usedRange.Columns.Count

        if ($rowCount -lt 2 -or $colCount -lt 1) { return @() }

        # Bulk-read the entire range in ONE COM call (fast)
        $data = $usedRange.Value2

        # Row 1 = headers
        $headers = @()
        for ($c = 1; $c -le $colCount; $c++) {
            $val = $data[1, $c]
            if ([string]::IsNullOrWhiteSpace($val)) { $val = "Column$c" }
            $headers += [string]$val
        }

        # Rows 2..N = data — skip entirely empty rows
        $results = @()
        for ($r = 2; $r -le $rowCount; $r++) {
            $allEmpty = $true
            $props    = [ordered]@{}
            for ($c = 1; $c -le $colCount; $c++) {
                $cellVal = $data[$r, $c]
                if ($null -ne $cellVal -and [string]$cellVal -ne '') { $allEmpty = $false }
                $props[$headers[$c - 1]] = if ($null -ne $cellVal) { [string]$cellVal } else { '' }
            }
            if (-not $allEmpty) { $results += [pscustomobject]$props }
        }
        return $results
    }
    catch { throw "Failed to read Excel file: $($_.Exception.Message)" }
    finally {
        if ($workbook) {
            $workbook.Close($false)
            [System.Runtime.InteropServices.Marshal]::ReleaseComObject($workbook) | Out-Null
        }
        if ($excel) {
            $excel.Quit()
            [System.Runtime.InteropServices.Marshal]::ReleaseComObject($excel) | Out-Null
        }
        [GC]::Collect()
        [GC]::WaitForPendingFinalizers()
    }
}

function Show-ColumnTable {
    param([array]$Headers, [int]$Width)

    # Show just the column letter + header name:  A: Worker name   B: מספר טלפון
    Write-Host ''
    foreach ($i in 0..($Headers.Count - 1)) {
        $letter = Get-ExcelColumnLetter -Index ($i + 1)
        $line   = '{0,2}) {1}: {2}' -f ($i + 1), $letter, $Headers[$i]
        $pad    = [Math]::Max(0, [int](($Width - $line.Length) / 2))
        Write-Host (' ' * $pad + $line) -ForegroundColor White
    }
    Write-Host ''
}

function Read-ColumnChoice {
    param([string]$Prompt, [array]$Headers, [int]$Width, [bool]$AllowSkip = $false)

    $pad = [Math]::Max(0, [int](($Width - $Prompt.Length) / 2))
    Write-Host (' ' * $pad + $Prompt) -ForegroundColor Cyan -NoNewline
    $inputVal = Read-LineWithEscape
    if ($null -eq $inputVal) { return $null }
    $trimmed = $inputVal.Trim()
    if ($AllowSkip -and $trimmed -ieq 'S') { return 'SKIP' }
    $idx = 0
    if ([int]::TryParse($trimmed, [ref]$idx) -and $idx -ge 1 -and $idx -le $Headers.Count) {
        return $Headers[$idx - 1]
    }
    Write-Centered 'Invalid — enter a column number or S to skip.' 'Red'
    return $null
}

function Find-ImportColumns {
    param([array]$Headers, [int]$Width)

    Write-Centered 'File columns:' 'Cyan'
    Show-ColumnTable -Headers $Headers -Width $Width

    Write-Centered '-- Type the column NUMBER for each field, or S to skip --' 'Yellow'
    Write-Host ''

    # --- Name column ---
    $nameColResult = Read-ColumnChoice `
        -Prompt  ('Name column  (1-{0})  S=none: ' -f $Headers.Count) `
        -Headers $Headers -Width $Width -AllowSkip $true
    if ($null -eq $nameColResult) { return $null }
    $nameCol = if ($nameColResult -eq 'SKIP') { $null } else { $nameColResult }

    # --- Second name column (only if name col selected) ---
    $secondNameCol = $null
    if ($nameCol) {
        $splitResult = Read-ColumnChoice `
            -Prompt  ('Last name column (1-{0})  S=not split: ' -f $Headers.Count) `
            -Headers $Headers -Width $Width -AllowSkip $true
        if ($null -eq $splitResult) { return $null }
        if ($splitResult -ne 'SKIP') { $secondNameCol = $splitResult }
    }

    # --- Phone column ---
    $combinedMode = $false
    $phoneColResult = Read-ColumnChoice `
        -Prompt  ('Phone column (1-{0})  S=inside name: ' -f $Headers.Count) `
        -Headers $Headers -Width $Width -AllowSkip $true
    if ($null -eq $phoneColResult) { return $null }
    if ($phoneColResult -eq 'SKIP') {
        if (-not $nameCol) {
            Write-Centered 'Need at least a name or phone column.' 'Red'
            return $null
        }
        $combinedMode   = $true
        $phoneColResult = $nameCol
    }
    $phoneCol = $phoneColResult

    # --- ID column ---
    $idColResult = Read-ColumnChoice `
        -Prompt  ('ID column    (1-{0})  S=none: ' -f $Headers.Count) `
        -Headers $Headers -Width $Width -AllowSkip $true
    if ($null -eq $idColResult) { return $null }
    $idCol = if ($idColResult -eq 'SKIP') { $null } else { $idColResult }

    if (-not $phoneCol) {
        Write-Centered 'Phone column is required.' 'Red'
        return $null
    }
    if (-not $nameCol -and -not $idCol) {
        Write-Centered 'Need at least a name or ID column to identify employees.' 'Red'
        return $null
    }

    return [pscustomobject]@{
        NameColumn       = $nameCol
        SecondNameColumn = $secondNameCol
        PhoneColumn      = $phoneCol
        IdColumn         = $idCol
        CombinedMode     = $combinedMode
    }
}

function Split-NameAndPhone {
    param([string]$Text)

    $phonePattern = '(0[2-9]\d{7,8}|\+972\d{8,9}|972\d{8,9})'
    if ($Text -match $phonePattern) {
        $phone = $Matches[1]
        $name  = ($Text -replace [regex]::Escape($phone), '').Trim()
        $name  = ($name -replace '[-:,;/\\]+$', '').Trim()
        return [pscustomobject]@{ Name = $name; Phone = $phone }
    }
    return $null
}

function Invoke-ImportPhoneNumbers {
    Show-TaskScreen -Title 'Import Phone Numbers' -Description 'Import mobile numbers from a CSV or Excel file into the Babylon phone directory.'

    Disable-QuickEdit

    $config     = Get-AdminConfig
    $credential = if (-not $script:RunningAsConfigAdmin) { Get-AdminCredential } else { $null }

    if (-not $config) {
        Write-Centered 'Config not found. Run first-time setup from the main menu.' 'Red'
        Wait-KeyEnter; Restore-QuickEdit
        return
    }

    if (-not (Get-Command 'Search-BabylonUsers' -ErrorAction SilentlyContinue)) {
        $babylonPath = Join-Path $PSScriptRoot 'Babylon.ps1'
        if (Test-Path $babylonPath) { . $babylonPath }
        else {
            Write-Centered 'Babylon.ps1 not found. Cannot import.' 'Red'
            Wait-KeyEnter; Restore-QuickEdit
            return
        }
    }

    Import-BabylonPhoneCsv

    $width = Get-ConsoleWidth

    Write-Centered 'Opening file picker...' 'Cyan'
    $importFilePath = Show-ImportFileDialog
    if (-not $importFilePath) {
        Write-Centered 'No file selected.' 'Yellow'
        Wait-KeyEnter; Restore-QuickEdit
        return
    }

    Write-AdminTaskLog -Task 'ImportPhone' -ComputerName 'N/A' -Target 'File' -Result 'OK' -Detail $importFilePath

    # ── Read file ────────────────────────────────────────────────────────────
    $rows    = $null
    $fileExt = [System.IO.Path]::GetExtension($importFilePath).ToLower()

    if ($fileExt -eq '.xlsx' -or $fileExt -eq '.xls') {
        Write-Centered 'Reading Excel file...' 'Cyan'
        try { $rows = @(Import-ExcelFile -Path $importFilePath) }
        catch {
            Write-Centered ("Failed to read Excel file: {0}" -f $_.Exception.Message) 'Red'
            Write-AdminTaskLog -Task 'ImportPhone' -ComputerName 'N/A' -Target 'File' -Result 'FAIL' -Detail $_.Exception.Message
            Wait-KeyEnter; Restore-QuickEdit; return
        }
    }
    else {
        Write-Centered 'Reading CSV file...' 'Cyan'
        try { $rows = @(Import-Csv -Path $importFilePath -Encoding UTF8) }
        catch {
            Write-Centered ("Failed to read CSV: {0}" -f $_.Exception.Message) 'Red'
            Wait-KeyEnter; Restore-QuickEdit; return
        }
        if ($rows.Count -gt 0) {
            $firstRowValues = ($rows[0].PSObject.Properties | ForEach-Object { [string]$_.Value }) -join ' '
            if ($firstRowValues -match '[\xC3\xC2][\x80-\xBF]') {
                try { $rows = @(Import-Csv -Path $importFilePath -Encoding Default) } catch { }
            }
        }
    }

    if (-not $rows -or $rows.Count -eq 0) {
        Write-Centered 'No data rows found in file.' 'Yellow'
        Wait-KeyEnter; Restore-QuickEdit; return
    }

    Write-Centered ("Loaded {0} rows." -f $rows.Count) 'Green'

    $headers = @($rows[0].PSObject.Properties | ForEach-Object { $_.Name })

    Show-TaskScreen -Title 'Import Phone Numbers' -Description ('File: {0}  ({1} rows)' -f (Split-Path $importFilePath -Leaf), $rows.Count)

    # ── Column selection (always manual) ────────────────────────────────────
    $columns = Find-ImportColumns -Headers $headers -Width $width
    if (-not $columns) {
        Write-Centered 'Import cancelled.' 'Yellow'
        Wait-KeyEnter; Restore-QuickEdit; return
    }

    Write-Host ''
    $nameInfo = if ($columns.NameColumn) { $columns.NameColumn } else { '(none)' }
    if ($columns.SecondNameColumn) { $nameInfo += ' + ' + $columns.SecondNameColumn }
    $detectedLine = 'Name=[{0}]  Phone=[{1}]  ID=[{2}]{3}' -f `
        $nameInfo, $columns.PhoneColumn,
        $(if ($columns.IdColumn) { $columns.IdColumn } else { 'none' }),
        $(if ($columns.CombinedMode) { '  (phone inside name)' } else { '' })
    Write-Centered $detectedLine 'DarkGray'
    Write-Host ''

    # ── Processing ──────────────────────────────────────────────────────────
    $imported     = 0
    $updated      = 0
    $skipped      = 0
    $unresolved   = 0
    $invalidPhone = 0
    $fixedZero    = 0
    $total        = $rows.Count

    for ($rowIdx = 0; $rowIdx -lt $rows.Count; $rowIdx++) {
        $row = $rows[$rowIdx]

        if ($rowIdx -gt 0 -and $rowIdx % 10 -eq 0) {
            Write-Centered ("Processing row {0} of {1}..." -f ($rowIdx + 1), $total) 'DarkGray'
        }

        $rawName  = ''
        $rawPhone = ''
        $rawId    = ''

        if ($columns.CombinedMode) {
            $cellValue = [string]$row.($columns.NameColumn)
            $split = Split-NameAndPhone -Text $cellValue
            if ($split) { $rawName = $split.Name; $rawPhone = $split.Phone }
            else         { $skipped++; continue }
        }
        else {
            if ($columns.NameColumn) {
                $rawName = [string]$row.($columns.NameColumn)
                if ($columns.SecondNameColumn) {
                    $part2   = ([string]$row.($columns.SecondNameColumn)).Trim()
                    $rawName = ($rawName.Trim() + ' ' + $part2).Trim()
                }
            }
            $rawPhone = [string]$row.($columns.PhoneColumn)
        }

        if ($columns.IdColumn) { $rawId = [string]$row.($columns.IdColumn) }

        $rawName  = $rawName.Trim()
        $rawPhone = $rawPhone.Trim()
        $rawId    = $rawId.Trim()

        if (-not $columns.CombinedMode -and [string]::IsNullOrWhiteSpace($rawPhone)) {
            $split = Split-NameAndPhone -Text $rawName
            if ($split) { $rawName = $split.Name; $rawPhone = $split.Phone }
        }

        if ([string]::IsNullOrWhiteSpace($rawPhone)) { $skipped++; continue }
        if ([string]::IsNullOrWhiteSpace($rawName) -and [string]::IsNullOrWhiteSpace($rawId)) { $skipped++; continue }

        # ── Auto-fix missing leading 0 (e.g. 521234567 → 0521234567) ───────
        $digitsOnly = $rawPhone -replace '[^\d]', ''
        if ($digitsOnly.Length -eq 9 -and $digitsOnly -match '^5') {
            $rawPhone = '0' + $digitsOnly
            $fixedZero++
        }

        $mobileResult = ConvertTo-BabylonMobileInput -InputValue $rawPhone
        if (-not $mobileResult.IsValid) {
            $invalidPhone++
            Write-AdminTaskLog -Task 'ImportPhone' -ComputerName 'N/A' -Target 'Validate' -Result 'Skip' `
                -Detail ("Row {0}: Invalid phone '{1}'" -f ($rowIdx + 1), $rawPhone)
            continue
        }
        $normalizedPhone = $mobileResult.Value

        # ── Resolve employee ─────────────────────────────────────────────────
        $employeeId  = $null
        $displayName = if ($rawName) { $rawName } else { '' }

        if (-not [string]::IsNullOrWhiteSpace($rawId)) {
            $normId = $rawId.ToUpperInvariant().Trim()
            if ($normId -match '^\d{6}$') { $normId = 'E' + $normId }

            $idCandidates = @(Search-BabylonUsers -Query $normId -Config $config -Credential $credential)
            if ($idCandidates.Count -gt 0) {
                $rec         = Get-BabylonUserRecord -User $idCandidates[0]
                $employeeId  = $rec.EmployeeId
                $displayName = if ($rec.EnglishName) { $rec.EnglishName } else { $rawName }

                if (-not [string]::IsNullOrWhiteSpace($rawName) -and $rec.EnglishName) {
                    $nameLower    = $rawName.ToLower() -replace '[^a-z ]', ''
                    $recNameLower = $rec.EnglishName.ToLower() -replace '[^a-z ]', ''
                    $nameTokens   = $nameLower -split '\s+' | Where-Object { $_.Length -gt 1 }
                    $matchCount   = ($nameTokens | Where-Object { $recNameLower -match [regex]::Escape($_) }).Count
                    if ($nameTokens.Count -gt 0 -and $matchCount -eq 0) {
                        Write-Host ''
                        Write-Centered ("Row {0}: ID {1} resolved to '{2}' but file name is '{3}'" -f ($rowIdx + 1), $normId, $rec.EnglishName, $rawName) 'Yellow'
                        $warnPrompt = '[U]se anyway / [S]kip row: '
                        $warnPad    = [Math]::Max(0, [int](($width - $warnPrompt.Length) / 2))
                        Write-Host (' ' * $warnPad + $warnPrompt) -ForegroundColor Cyan -NoNewline
                        $warnKey  = Read-KeyIncludeKeyDown
                        $warnChar = Get-KeySelectionChar -KeyInfo $warnKey
                        Write-Host ''
                        if ($warnChar -ine 'U') { $skipped++; continue }
                    }
                }
            }
            else {
                Write-Host ''
                Write-Centered ("Row {0}: ID '{1}' not found in directory" -f ($rowIdx + 1), $normId) 'Yellow'
                if (-not [string]::IsNullOrWhiteSpace($rawName)) {
                    Write-Centered ("  Name in file: {0}" -f $rawName) 'DarkGray'
                }
                $notFoundPrompt = '[S]kip row: '
                $nfPad          = [Math]::Max(0, [int](($width - $notFoundPrompt.Length) / 2))
                Write-Host (' ' * $nfPad + $notFoundPrompt) -ForegroundColor Cyan -NoNewline
                Read-KeyIncludeKeyDown | Out-Null
                Write-Host ''
                $unresolved++
                continue
            }
        }
        else {
            if ([string]::IsNullOrWhiteSpace($rawName)) { $unresolved++; continue }

            $searchCandidates = @(Search-BabylonUsers -Query $rawName -Config $config -Credential $credential)
            if ($searchCandidates.Count -eq 0) {
                Write-Host ''
                Write-Centered ("Row {0}: No match for '{1}'" -f ($rowIdx + 1), $rawName) 'Yellow'
                $nmPad = [Math]::Max(0, [int](($width - 14) / 2))
                Write-Host (' ' * $nmPad + '[S]kip row: ') -ForegroundColor Cyan -NoNewline
                Read-KeyIncludeKeyDown | Out-Null
                Write-Host ''
                Write-AdminTaskLog -Task 'ImportPhone' -ComputerName 'N/A' -Target 'Resolve' -Result 'Skip' -Detail ("No match: {0}" -f $rawName)
                $unresolved++
                continue
            }

            $queryContext = Get-BabylonQueryContext -Query $rawName
            $scored = @(foreach ($candidate in $searchCandidates) {
                $rec   = Get-BabylonUserRecord -User $candidate
                $score = Get-BabylonUserScore -Record $rec -QueryContext $queryContext
                if ($score -gt 0) { [pscustomobject]@{ Score = $score; Record = $rec } }
            })
            $scored = @($scored | Sort-Object @{ Expression = 'Score'; Descending = $true })

            if ($scored.Count -eq 0) {
                $unresolved++
                Write-AdminTaskLog -Task 'ImportPhone' -ComputerName 'N/A' -Target 'Resolve' -Result 'Skip' -Detail ("No scored match: {0}" -f $rawName)
                continue
            }
            elseif ($scored.Count -eq 1) {
                $rec = $scored[0].Record
                Write-Host ''
                Write-Centered ("Row {0}: '{1}'  ->  {2} ({3})" -f ($rowIdx + 1), $rawName, $rec.EnglishName, $rec.EmployeeId) 'Cyan'
                $confirmPrompt = '[Y]es use this / [S]kip row: '
                $cPad          = [Math]::Max(0, [int](($width - $confirmPrompt.Length) / 2))
                Write-Host (' ' * $cPad + $confirmPrompt) -ForegroundColor Cyan -NoNewline
                $cKey  = Read-KeyIncludeKeyDown
                $cChar = Get-KeySelectionChar -KeyInfo $cKey
                Write-Host ''
                if (-not (Test-KeyIsAffirmativeOrEnter -KeyInfo $cKey)) { $skipped++; continue }
                $employeeId  = $rec.EmployeeId
                $displayName = if ($rec.EnglishName) { $rec.EnglishName } else { $rawName }
            }
            else {
                Write-Host ''
                Write-Centered ("Row {0}: Multiple matches for '{1}':" -f ($rowIdx + 1), $rawName) 'Cyan'
                $showCount = [Math]::Min([int]$scored.Count, 20)
                for ($m = 0; $m -lt $showCount; $m++) {
                    $rec       = $scored[$m].Record
                    $matchLine = '[{0}] {1} ({2}){3}' -f ($m + 1), $rec.EnglishName, $rec.EmployeeId, $(if ($rec.HebrewName) { '  ' + $rec.HebrewName } else { '' })
                    Write-Centered $matchLine 'White'
                }
                $selectPrompt = 'Pick (1-{0}) or S to skip: ' -f $showCount
                $sPad = [Math]::Max(0, [int](($width - $selectPrompt.Length) / 2))
                Write-Host (' ' * $sPad + $selectPrompt) -ForegroundColor Cyan -NoNewline
                $pickInput = Read-LineWithEscape
                if ($null -eq $pickInput -or $pickInput.Trim() -ieq 'S') { $skipped++; continue }
                $pickIdx = 0
                if ([int]::TryParse($pickInput.Trim(), [ref]$pickIdx) -and $pickIdx -ge 1 -and $pickIdx -le $showCount) {
                    $picked      = $scored[$pickIdx - 1].Record
                    $employeeId  = $picked.EmployeeId
                    $displayName = if ($picked.EnglishName) { $picked.EnglishName } else { $rawName }
                }
                else { $skipped++; continue }
            }
        }

        if ([string]::IsNullOrWhiteSpace($employeeId)) { $unresolved++; continue }

        # ── Duplicate check ──────────────────────────────────────────────────
        $existingMobile = Get-BabylonCsvMobile -EmployeeId $employeeId
        if ($existingMobile -and $existingMobile -ne $normalizedPhone) {
            Write-Host ''
            Write-Centered ("Duplicate: {0} ({1})" -f $displayName, $employeeId) 'Yellow'
            Write-Centered ("Existing:  {0}" -f $existingMobile) 'DarkGray'
            Write-Centered ("Import:    {0}" -f $normalizedPhone) 'Green'
            $dupPrompt = '[K]eep existing / [R]eplace / [S]kip: '
            $dPad = [Math]::Max(0, [int](($width - $dupPrompt.Length) / 2))
            Write-Host (' ' * $dPad + $dupPrompt) -ForegroundColor Cyan -NoNewline
            $dupKey  = Read-KeyIncludeKeyDown
            $dupChar = Get-KeySelectionChar -KeyInfo $dupKey
            Write-Host ''
            if ($dupChar -ieq 'K' -or $dupChar -ieq 'S') { $skipped++; continue }
            elseif ($dupChar -ine 'R')                    { $skipped++; continue }
        }

        # ── Save ─────────────────────────────────────────────────────────────
        $isUpdate = [bool]$existingMobile
        $saved    = Save-BabylonPhoneCsv -Name $displayName -EmployeeID $employeeId -Mobile $normalizedPhone
        if ($saved) {
            if ($isUpdate) { $updated++ } else { $imported++ }
            Write-AdminTaskLog -Task 'ImportPhone' -ComputerName $employeeId -Target 'Save' -Result 'OK' `
                -Detail ("Phone={0}" -f $normalizedPhone)
        }
        else {
            $skipped++
            Write-AdminTaskLog -Task 'ImportPhone' -ComputerName $employeeId -Target 'Save' -Result 'FAIL' -Detail 'CSV write failed'
        }
    }

    # ── Summary ──────────────────────────────────────────────────────────────
    Write-Host ''
    Write-Host ''
    $border = '=' * 32
    Write-Centered $border 'DarkGray'
    Write-Centered 'Import Summary' 'Cyan'
    Write-Centered $border 'DarkGray'
    Write-Centered ("Total rows:      {0}" -f $total)        'White'
    Write-Centered ("Imported:        {0}" -f $imported)     'Green'
    Write-Centered ("Updated:         {0}" -f $updated)      'Green'
    if ($fixedZero -gt 0) {
        Write-Centered ("Fixed leading 0: {0}" -f $fixedZero) 'Cyan'
    }
    Write-Centered ("Skipped:         {0}" -f $skipped)      'DarkGray'
    Write-Centered ("Unresolved:      {0}" -f $unresolved)   'Yellow'
    Write-Centered ("Invalid phone:   {0}" -f $invalidPhone) 'Yellow'
    Write-Centered $border 'DarkGray'

    Write-AdminTaskLog -Task 'ImportPhone' -ComputerName 'N/A' -Target 'Summary' -Result 'OK' `
        -Detail ("Total={0} Imported={1} Updated={2} Fixed0={3} Skipped={4} Unresolved={5} Invalid={6}" -f `
            $total, $imported, $updated, $fixedZero, $skipped, $unresolved, $invalidPhone)

    Restore-QuickEdit
    Wait-KeyEnter -Prompt 'Press any key to return to menu'
}
