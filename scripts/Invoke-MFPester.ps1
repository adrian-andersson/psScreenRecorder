#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '6.3.0' }
<#
    .SYNOPSIS
        Run Pester tests for a ModuleForge project with code coverage.

    .DESCRIPTION
        Locates the ModuleForge project root by walking up from the script's own directory,
        discovers test files, and runs Pester with code coverage enabled across all non-test
        function scripts.

        Test discovery:
          - source\functions, source\public and source\private are always discovered (the
            test-alongside-function convention - put a function's tests next to it), and so are
            source\classes, source\enums and source\validationClasses, where New-MFFunction puts a
            type's tests beside it.
          - If a root-level 'tests' folder exists (matched case-insensitively), it is ALSO
            discovered. This is an optional home for integration tests, or for anyone who prefers
            a separate tests folder.
          - Pass -TestPath to override discovery entirely with one or more explicit locations
            (useful for differentiating local vs CI test runs).

        Code coverage:
          - Measured against source\functions and source\private (the project's PowerShell logic).
            Deliberately excluded: classes, enums, validationClasses (Pester class coverage is
            unreliable, so their tests run but aren't measured) and bin, lib, resource (binaries
            and templates, not logic). The 'tests' folder is never added to coverage.
          - .Tests.ps1 and .Skip.ps1 files are always excluded from coverage measurement.
          - Additional filenames can be excluded via the ExcludeFromCoverage parameter.
          - Pass -SkipCodeCoverage to disable coverage entirely. Required on Constrained
            Language Mode systems, where Pester's coverage instrumentation cannot run.
          - The target is the project's coverageTarget setting, or 75 when it isn't set.
          - Coverage for each file is added to the result, as FileCoverage: each file's percent,
            the average, how many are below the fileCoverageTarget setting (75 when not set),
            the three least covered, and those at 0%. A file with no commands, such as one
            holding only a class or data, has nothing to measure. It's listed in
            NothingToMeasure, and left out of every figure, as it's tested through the code
            that uses it.

        Sets the working directory to the project root before invoking Pester so that
        test files using the existing get-location convention resolve paths correctly.

        Does not import or depend on ModuleForge. Safe to run in a clean CI environment.

    .EXAMPLE
        .\scripts\Invoke-MFPester.ps1

        Run all Pester tests with code coverage from a clean environment. Auto-detects a
        root 'tests' folder if present.

    .EXAMPLE
        .\scripts\Invoke-MFPester.ps1 -ExcludeFromCoverage 'Get-Something.ps1'

        Run all tests, excluding the named file from code coverage metrics.

    .EXAMPLE
        .\scripts\Invoke-MFPester.ps1 -SkipCodeCoverage

        Run all tests without code coverage. Use this on Constrained Language Mode systems.

    .EXAMPLE
        .\scripts\Invoke-MFPester.ps1 -TestPath '.\tests\Integration'

        Run only the tests under .\tests\Integration, overriding auto-detection.

    .EXAMPLE
        .\scripts\Invoke-MFPester.ps1 -AsJson

        Run all tests, and return a JSON summary: the counts, coverage in total and for each file, and each failed test
        with its file and the first line of its error. For a script or an AI assistant, which then needn't read Pester's output.

    .NOTES
        Author: Adrian Andersson
#>
[CmdletBinding()]
PARAM(
    #Filenames (not full paths) to exclude from code coverage measurement
    [Parameter()]
    [string[]]$ExcludeFromCoverage = @(),
    #Pester output verbosity level
    [Parameter()]
    [ValidateSet('None','Normal','Detailed','Diagnostic')]
    [string]$Verbosity = 'Detailed',
    #Explicit test discovery location(s). Overrides the default source\functions + tests auto-detection
    [Parameter()]
    [string[]]$TestPath,
    #Skip code coverage entirely. Required on Constrained Language Mode systems where coverage instrumentation cannot run
    [Parameter()]
    [switch]$SkipCodeCoverage,
    #Return a JSON summary, rather than Pester's result: the counts, coverage, and each failed or skipped test with its
    #file and error. Pester's own output is off, unless -Verbosity is given, so the JSON is all there is to read
    [Parameter()]
    [switch]$AsJson
)
if($AsJson -and !$PSBoundParameters.ContainsKey('Verbosity')){ $Verbosity = 'None' }

# Walk up from this script's directory to find moduleForgeConfig.xml
$searchPath = $PSScriptRoot
$root = $null
while($searchPath)
{
    if(Get-ChildItem -LiteralPath $searchPath -File -ErrorAction SilentlyContinue | Where-Object { $_.Name -ieq 'moduleForgeConfig.xml' })
    {
        $root = $searchPath
        break
    }
    $parent = Split-Path $searchPath -Parent
    if($parent -eq $searchPath){ break }
    $searchPath = $parent
}

if(-not $root)
{
    throw "Unable to locate 'moduleForgeConfig.xml' in '$PSScriptRoot' or any parent directory. Is this a ModuleForge project?"
}

Write-Verbose "Project root: $root"
#The coverage targets, from the project's settings, as the Pester workflows read them. 75 when they aren't set, as that's
#Pester's own default, which every project had before they were settings
$configFile = Get-ChildItem -LiteralPath $root -File | Where-Object { $_.Name -ieq 'moduleForgeConfig.xml' } | Select-Object -First 1
$config = try{ Import-Clixml -LiteralPath $configFile.FullName -ErrorAction Stop }catch{ Write-Verbose "Unable to read $($configFile.Name), so using the default coverage targets: $_"; $null }
$coverageTarget = if($null -ne $config.coverageTarget){ [int]$config.coverageTarget }else{ 75 }
$fileCoverageTarget = if($null -ne $config.fileCoverageTarget){ [int]$config.fileCoverageTarget }else{ 75 }
$rootFull = ([IO.Path]::GetFullPath("$root")).TrimEnd('\','/')
$relative = { param($Path) if("$Path"){ $full = [IO.Path]::GetFullPath("$Path"); if($full.StartsWith("$rootFull", [StringComparison]::OrdinalIgnoreCase)){ $full = $full.Substring($rootFull.Length).TrimStart('\','/') }; $full -replace '\\','/' } }
#Exported functions can be in source/functions, source/public or both
$functionsPaths = @('functions','public' | ForEach-Object { Join-Path $root 'source' $_ } | Where-Object { Test-Path $_ })

if($functionsPaths.Count -eq 0)
{
    throw "No source/functions or source/public folder found under: $root"
}

$privatePath = Join-Path $root 'source' 'private'

# Resolve test discovery path(s)
if($TestPath)
{
    Write-Verbose "Explicit TestPath supplied, overriding auto-detection"
    $runPaths = $TestPath
}
else
{
    $runPaths = @($functionsPaths)
    # source\private is always discovered too, so private tests can live alongside their function
    if(Test-Path $privatePath)
    {
        $runPaths += $privatePath
    }
    # The types' folders, where New-MFFunction puts a class, enum or validation attribute's tests beside it.
    # Matched case-insensitively, so a folder named differently on Linux is still found
    $typeFolders = @(Get-ChildItem -LiteralPath (Join-Path $root 'source') -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -in 'classes','enums','validationClasses' })
    foreach($typeFolder in $typeFolders)
    {
        Write-Verbose "Types folder found at: $($typeFolder.FullName) - adding to discovery"
        $runPaths += $typeFolder.FullName
    }
    # Case-insensitive probe for a root-level 'tests' folder (cross-platform safe)
    $testsFolder = Get-ChildItem -LiteralPath $root -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -ieq 'tests' } | Select-Object -First 1
    if($testsFolder)
    {
        Write-Verbose "Root 'tests' folder detected at: $($testsFolder.FullName) - adding to discovery"
        $runPaths += $testsFolder.FullName
    }
}
Write-Verbose "Test discovery paths: $($runPaths -join ', ')"

$pesterHashtable = @{
    Run    = @{Passthru = $true; Path = $runPaths}
    Output = @{Verbosity = $Verbosity}
}

if($SkipCodeCoverage)
{
    Write-Verbose 'SkipCodeCoverage set - code coverage disabled'
    $pesterHashtable.CodeCoverage = @{Enabled = $false}
}
else
{
    # Coverage spans source\functions and source\private (the project's PowerShell logic). Classes,
    # enums, validationClasses, bin, lib and resource are deliberately excluded - see header notes.
    $coverageFolders = @($functionsPaths)
    if(Test-Path $privatePath){ $coverageFolders += $privatePath }
    $coveragePaths = (Get-ChildItem $coverageFolders -Filter '*.ps1' -Recurse).Where{
        $_.Name -notmatch '\.Tests\.ps1$' -and
        $_.Name -notmatch '\.Skip\.ps1$' -and
        $_.Name -notin $ExcludeFromCoverage
    }.FullName
    Write-Verbose "Coverage files: $($coveragePaths.Count)"
    $pesterHashtable.CodeCoverage = @{Enabled = $true; Path = $coveragePaths; CoveragePercentTarget = $coverageTarget}
}

$pesterConfig = New-PesterConfiguration -hashtable $pesterHashtable

$previousLocation = Get-Location
try
{
    Set-Location $root
    $run = Invoke-Pester -Configuration $pesterConfig

    #Coverage for each file, from the commands Pester ran and missed, so there's no second run. A file with no commands,
    #such as one holding only a class or data, has nothing to measure: it's listed apart, and left out of every figure,
    #as it's tested through the code that uses it. A file with commands and none run is at 0%, and counts
    if($run.CodeCoverage -and $coveragePaths)
    {
        $counts = @{}
        foreach($command in @($run.CodeCoverage.CommandsExecuted)){ if(!$counts[$command.File]){ $counts[$command.File] = @{ Hit = 0; Missed = 0 } }; $counts[$command.File].Hit++ }
        foreach($command in @($run.CodeCoverage.CommandsMissed)){ if(!$counts[$command.File]){ $counts[$command.File] = @{ Hit = 0; Missed = 0 } }; $counts[$command.File].Missed++ }
        $measured = [Collections.Generic.List[object]]::new()
        $nothingToMeasure = [Collections.Generic.List[string]]::new()
        foreach($path in @($coveragePaths))
        {
            $count = $counts[$path]
            if(!$count){ $nothingToMeasure.Add((& $relative $path)); continue }
            $commands = $count.Hit + $count.Missed
            $measured.Add([PSCustomObject][ordered]@{ File = & $relative $path; Commands = $commands; Executed = $count.Hit; Percent = [math]::Round(100 * $count.Hit / $commands, 1) })
        }
        $byPercent = @($measured | Sort-Object -Property Percent, File)
        $fileCoverage = [PSCustomObject][ordered]@{
            Target           = $fileCoverageTarget
            Average          = $(if($byPercent){ [math]::Round(($byPercent | Measure-Object -Property Percent -Average).Average, 1) })
            BelowTarget      = @($byPercent | Where-Object Percent -lt $fileCoverageTarget).Count
            ZeroCoverage     = @($byPercent | Where-Object Percent -eq 0 | ForEach-Object File)
            LeastCovered     = @($byPercent | Select-Object -First 3)
            Files            = $byPercent
            NothingToMeasure = @($nothingToMeasure | Sort-Object)
        }
        $run | Add-Member -NotePropertyName 'FileCoverage' -NotePropertyValue $fileCoverage -Force
    }
    if(!$AsJson){ return $run }

    #A summary to read without Pester's objects: each failed test with its file and the first line of its error, as the
    #pull request comment shows them. Paths are from the project root
    $firstLine = { param($ErrorRecord) if($ErrorRecord){ @("$(@($ErrorRecord)[0].Exception.Message)" -split '\r?\n' | Where-Object { $_.Trim() })[0] } }
    #A test's name with the blocks it's in, and its error, or its setup's, as a test whose BeforeAll failed has none of its own
    $testName = { param($Test) $names = [System.Collections.Generic.List[string]]::new(); $block = $Test.Block; while($block -and !$block.IsRoot){ $names.Insert(0, "$($block.ExpandedName)"); $block = $block.Parent }; $names.Add("$($Test.ExpandedName)"); $names -join " $([char]0x203A) " }
    $testError = { param($Test) $message = & $firstLine $Test.ErrorRecord; $block = $Test.Block; while(!$message -and $block){ $message = & $firstLine $block.ErrorRecord; $block = $block.Parent }; if($message){ $message }else{ 'Didn''t run, as its setup failed' } }
    $summary = [ordered]@{
        Result           = "$($run.Result)"
        Passed           = [int]$run.PassedCount
        Failed           = [int]$run.FailedCount
        Skipped          = [int]$run.SkippedCount
        NotRun           = [int]$run.NotRunCount
        FailedContainers = [int]$run.FailedContainersCount
        Duration         = "$($run.Duration)"
        Coverage         = $(if($run.CodeCoverage){ [math]::Round($run.CodeCoverage.CoveragePercent, 1) })
        CoverageTarget   = $(if($run.CodeCoverage){ $coverageTarget })
        FileCoverage     = $run.FileCoverage
        FailedTests      = @($run.Failed | ForEach-Object { [ordered]@{ Name = & $testName $_; File = & $relative $_.ScriptBlock.File; Error = & $testError $_ } })
        FailedFiles      = @($run.Containers | Where-Object Result -eq 'Failed' | ForEach-Object { [ordered]@{ File = & $relative $(if($_.Item.FullName){ $_.Item.FullName }else{ $_.Item }); Error = & $firstLine $_.ErrorRecord } })
        SkippedTests     = @($run.Skipped | ForEach-Object { [ordered]@{ Name = & $testName $_; File = & $relative $_.ScriptBlock.File } })
    }
    #Characters outside ASCII, such as the arrow between a test's blocks, are escaped, so the JSON reads the same whatever
    #the console's code page
    [regex]::Replace(($summary | ConvertTo-Json -Depth 5), '[^\x00-\x7F]', { param($match) '\u{0:x4}' -f [int][char]$match.Value })
}
finally
{
    Set-Location $previousLocation
}
