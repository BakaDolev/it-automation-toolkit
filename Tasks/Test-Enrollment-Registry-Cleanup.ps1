<#
    Test Enrollment Registry Cleanup: isolated Step 7 registry cleanup test from Fix Ded Computer.
    Uses the same matching and delete rules as Fix Ded Step 7 against a chosen remote PC via SCCM Run Script.
    Called from main.ps1 via the secret test menu.
#>

function Show-TestEnrollmentRegistryCleanupYesNoPrompt {
    param(
        [Parameter(Mandatory)]
        [string]$PromptText,
        [string]$Color = 'Yellow'
    )

    $width = Get-ConsoleWidth
    $pad = [Math]::Max(0, [int](($width - $PromptText.Length) / 2))
    Write-Host (' ' * $pad + $PromptText) -ForegroundColor $Color -NoNewline
    while ($true) {
        $k = Read-KeyIncludeKeyDown
        $ch = Get-KeySelectionChar -KeyInfo $k
        if ($ch -eq 'Y') { Write-Host ''; return $true }
        if ($ch -eq 'N') { Write-Host ''; return $false }
    }
}

function Invoke-TestEnrollmentRegistryCleanup {

    $taskName = 'Test Enrollment Registry Cleanup'
    $config = Get-AdminConfig
    $credential = if (-not $script:RunningAsConfigAdmin) { Get-AdminCredential } else { $null }

    if (-not $config) {
        Write-Host 'Config not found. Run first-time setup from the main menu.' -ForegroundColor Red
        Write-AdminTaskLog -Task $taskName -ComputerName 'N/A' -Target 'N/A' -Result 'FAIL' -Detail 'Config missing'
        Wait-KeyEnter
        return
    }

    Disable-QuickEdit
    try {
        $searchAgain = $true
        while ($searchAgain) {
            $searchAgain = $false

            Show-TaskScreen -Title 'Test Enrollment Registry Cleanup' -Description 'Run only the Fix Ded Step 7 enrollment-registry cleanup rules on a remote PC.'
            $width = Get-ConsoleWidth
            $inputPromptText = 'Computer Name: '
            $padInput = [Math]::Max(0, [int](($width - $inputPromptText.Length - 10) / 2))

            Write-Host (' ' * $padInput + $inputPromptText) -ForegroundColor Cyan -NoNewline
            $inputName = Read-LineWithEscape
            if ($null -eq $inputName) { return }
            $inputName = $inputName.Trim()

            if ([string]::IsNullOrWhiteSpace($inputName)) {
                Write-Centered 'Computer name cannot be empty.' 'Yellow'
                if (Read-BabylonSearchAgain -Width $width) { $searchAgain = $true } else { return }
                continue
            }

            $ComputerName = ($inputName -split '\.')[0].Trim()

            Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Start' -Result 'OK' -Detail 'Registry cleanup test started'
            Write-Host ''
            Write-Centered 'Using the same registry-match and delete rules as Fix Ded Step 7.' 'DarkGray'
            Write-Centered 'Only keys under HKLM:\SOFTWARE\Microsoft\Enrollments with more than 5 values qualify.' 'DarkGray'

            $regScript = @'
$p = 'HKLM:\SOFTWARE\Microsoft\Enrollments'
if (-not (Test-Path -LiteralPath $p)) {
    [pscustomobject]@{
        MatchCount   = 0
        DeletedCount = 0
        Alert        = $false
        Keys         = @()
        Message      = 'Deleted 0 enrollment keys'
    } | ConvertTo-Json -Compress -Depth 4
    return
}

$found = New-Object System.Collections.Generic.List[object]
foreach ($k in (Get-ChildItem -LiteralPath $p)) {
    $valueCount = $k.GetValueNames().Count
    if ($valueCount -gt 5) {
        [void]$found.Add([pscustomobject]@{
            Name       = $k.PSChildName
            Path       = $k.PSPath
            ValueCount = $valueCount
        })
    }
}

$count = $found.Count
if ($count -gt 2) {
    [pscustomobject]@{
        MatchCount   = $count
        DeletedCount = 0
        Alert        = $true
        Keys         = @($found)
        Message      = "ALERT:$count enrollment keys found (>5 values each) - review manually"
    } | ConvertTo-Json -Compress -Depth 4
}
else {
    foreach ($k in $found) {
        Remove-Item -LiteralPath $k.Path -Recurse -Force
    }
    [pscustomobject]@{
        MatchCount   = $count
        DeletedCount = $count
        Alert        = $false
        Keys         = @($found)
        Message      = "Deleted $count enrollment keys"
    } | ConvertTo-Json -Compress -Depth 4
}
'@

            Write-ProgressLine 'Running enrollment registry cleanup test...' 'DarkGray'
            try {
                $regResult = Invoke-SccmRunScript -Command $regScript -ComputerName $ComputerName -Description 'TestRegistryCleanup' -TimeoutSeconds 60 -WaitForResult
            }
            finally {
                Write-ProgressLine -Clear
            }

            if (-not $regResult.Success) {
                $failureDetail = Get-SccmFailureDetail -Result $regResult -DefaultMessage 'Registry cleanup test failed'
                Write-Centered "Registry cleanup test failed: $failureDetail" 'Red'
                Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Registry' -Result 'FAIL' -Detail $failureDetail
                Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'End' -Result 'FAIL' -Detail 'Registry cleanup test failed'
                if (Read-BabylonSearchAgain -Width $width) { $searchAgain = $true } else { return }
                continue
            }

            if (-not $regResult.Output) {
                $noOutputDetail = Get-SccmResultSummary -Result $regResult
                Write-Centered 'Registry cleanup test returned no output.' 'Red'
                Write-Centered $noOutputDetail 'DarkGray'
                Write-Centered 'Expected JSON with MatchCount / DeletedCount did not come back from SCCM.' 'Yellow'
                Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Registry' -Result 'FAIL' -Detail $noOutputDetail
                Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'End' -Result 'FAIL' -Detail 'Registry cleanup test returned no output'
                if (Read-BabylonSearchAgain -Width $width) { $searchAgain = $true } else { return }
                continue
            }

            try {
                $regData = ConvertFrom-SccmJsonOutput -Raw ([string]$regResult.Output)
            }
            catch {
                $parseFailure = "Unreadable registry cleanup test output: $(Get-SccmResultSummary -Result $regResult)"
                Write-Centered $parseFailure 'Red'
                Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Registry' -Result 'FAIL' -Detail $parseFailure
                Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'End' -Result 'FAIL' -Detail 'Registry cleanup test output unreadable'
                if (Read-BabylonSearchAgain -Width $width) { $searchAgain = $true } else { return }
                continue
            }

            if ($regData.Alert) {
                Write-Centered "ALERT: $($regData.MatchCount) matching enrollment keys found." 'Red'
                Write-Centered 'These are the keys with more than 5 values:' 'Red'
                foreach ($regKey in @($regData.Keys)) {
                    Write-Centered "$($regKey.Name) ($($regKey.ValueCount) values)" 'DarkGray'
                }
                Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Registry' -Result 'FAIL' -Detail ([string]$regData.Message)

                if (Show-TestEnrollmentRegistryCleanupYesNoPrompt -PromptText 'Delete matching enrollment keys anyway? (Y/N) ' -Color 'Yellow') {
                    $pathLiterals = @()
                    foreach ($regKey in @($regData.Keys)) {
                        if ($regKey.Path) {
                            $escapedPath = [string]$regKey.Path
                            $escapedPath = $escapedPath -replace "'", "''"
                            $pathLiterals += "'$escapedPath'"
                        }
                    }

                    if ($pathLiterals.Count -eq 0) {
                        $overrideFailure = 'Override delete requested, but no registry key paths were returned'
                        Write-Centered $overrideFailure 'Red'
                        Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Registry Override' -Result 'FAIL' -Detail $overrideFailure
                        Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'End' -Result 'FAIL' -Detail 'Override delete failed'
                    }
                    else {
                        $overrideScript = @"
`$paths = @($($pathLiterals -join ', '))
foreach (`$path in `$paths) {
    Remove-Item -LiteralPath `$path -Recurse -Force
}
[pscustomobject]@{
    DeletedCount = `$paths.Count
    Message      = "Deleted `$(`$paths.Count) enrollment keys (override)"
} | ConvertTo-Json -Compress
"@

                        Write-ProgressLine 'Deleting matching enrollment registry keys...' 'DarkGray'
                        try {
                            $overrideResult = Invoke-SccmRunScript -Command $overrideScript -ComputerName $ComputerName -Description 'TestRegistryCleanupOverride' -TimeoutSeconds 60 -WaitForResult
                        }
                        finally {
                            Write-ProgressLine -Clear
                        }

                        if ($overrideResult.Success -and $overrideResult.Output) {
                            try {
                                $overrideData = ConvertFrom-SccmJsonOutput -Raw ([string]$overrideResult.Output)
                                $overrideMessage = [string]$overrideData.Message
                            }
                            catch {
                                $overrideMessage = [string]$overrideResult.Output
                            }
                            Write-Centered $overrideMessage 'Green'
                            Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Registry Override' -Result 'OK' -Detail $overrideMessage
                            Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'End' -Result 'OK' -Detail 'Override delete completed'
                        }
                        elseif ($overrideResult.Success) {
                            Write-Centered 'Deleted matching enrollment keys (override, no output).' 'Green'
                            Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Registry Override' -Result 'OK' -Detail 'Deleted matching enrollment keys (override, no output)'
                            Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'End' -Result 'OK' -Detail 'Override delete completed'
                        }
                        else {
                            $overrideFailure = Get-SccmFailureDetail -Result $overrideResult -DefaultMessage 'Override registry cleanup failed'
                            Write-Centered $overrideFailure 'Red'
                            Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Registry Override' -Result 'FAIL' -Detail $overrideFailure
                            Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'End' -Result 'FAIL' -Detail 'Override delete failed'
                        }
                    }
                }
                else {
                    Write-Centered 'Override delete declined. No keys were deleted.' 'Yellow'
                    Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Registry Override' -Result 'Skip' -Detail 'Operator declined override delete'
                    Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'End' -Result 'OK' -Detail 'Alert only; no delete override chosen'
                }
            }
            else {
                Write-Centered ([string]$regData.Message) 'Green'
                Write-Centered "MatchCount: $($regData.MatchCount) | DeletedCount: $($regData.DeletedCount)" 'DarkGray'
                Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'Registry' -Result 'OK' -Detail ([string]$regData.Message)
                Write-AdminTaskLog -Task $taskName -ComputerName $ComputerName -Target 'End' -Result 'OK' -Detail 'Registry cleanup test finished'
            }

            if (Read-BabylonSearchAgain -Width $width) { $searchAgain = $true } else { return }
        }
    }
    finally {
        Restore-QuickEdit
    }
}
