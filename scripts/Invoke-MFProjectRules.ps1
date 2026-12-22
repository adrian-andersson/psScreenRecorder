<#
    .SYNOPSIS
        Run a ModuleForge project's own PSScriptAnalyzer rules and report the results.

    .DESCRIPTION
        Runs whatever is in the project's root PSScriptAnalyzer folder against its source. The
        files in that folder decide what runs. If there are none, the script does nothing.

        Each of these is a rule set, with its own line in the report:
          - PSScriptAnalyzer\*.psd1      a settings file naming the rules to run
          - PSScriptAnalyzer\rules\*     a folder or .psm1 file containing custom rules

        This is additive to the default PSScriptAnalyzer lint, and never repeats it:
          - A settings file only runs the rules it names, in IncludeRules or Rules. Naming a default
            rule is the one way to run it here.
          - IncludeDefaultRules, CustomRulePath and RecurseCustomRulePath are ignored in settings
            files. Custom rules belong in the rules folder.
          - A PSScriptAnalyzerSettings.psd1 sitting beside a source file is not picked up.

        PSUseCompatibleSyntax, PSUseCompatibleCommands and PSUseCompatibleTypes check against the
        MinimumPsVersion in moduleForgeConfig.xml, unless the settings give their TargetVersions or
        TargetProfiles. PSScriptAnalyzer knows of no changes after PowerShell 7.0, so for a later
        minimum there is nothing to check, and the report says so rather than showing it as checked.

        Scans source\functions, public, private, classes, enums and validationClasses, unlike the
        default lint, because a class anywhere in a module can matter as much as a function. -Path
        checks only the files it names from those folders, such as the ones a change touched.

        Rule sets in PSScriptAnalyzer\testRules check the project's Pester tests instead: the
        *.Tests.ps1 files in those folders and in tests. Settings files and custom rules go there
        the same way as above:
          - PSScriptAnalyzer\testRules\*.psd1   a settings file
          - PSScriptAnalyzer\testRules\*        a folder or .psm1 file containing custom rules

        Findings, and rule sets that could not run, are reported and never throw. The report says
        which sets -MustPass names, the projectRulesMustPass setting, whose findings fail the check
        in CI; the rest are advisory.
        A rule set that reports nothing is only shown as clean if it can be shown to have run:
        a misspelled rule name or a missing Enable = $true also produce zero findings.

        Custom rules are PowerShell code, and they run here with the access of whoever runs this
        script. The CI templates run it in a job with no write token for that reason.

        Rule sets run several at once, each in a process of its own, when there is enough to check
        for that to save time: more than one rule set, and at least 300 scans, a scan being one
        rule set over one file. Fewer than that, such as a few changed files with -Path, runs one
        after another, as starting the processes would take longer than the scans. The results are
        the same either way. -ThrottleLimit sets how many run at once, and 1 turns it off.

    .EXAMPLE
        .\scripts\Invoke-MFProjectRules.ps1

        Run the project's rule sets, printing each finding with its line number.

    .EXAMPLE
        .\scripts\Invoke-MFProjectRules.ps1 -ThrottleLimit 1

        Run the rule sets one after another, in this process, such as to debug a custom rule.

    .EXAMPLE
        (.\scripts\Invoke-MFProjectRules.ps1).Report

        Run the project's rule sets, and show the same markdown report CI posts to a pull request.

    .EXAMPLE
        .\scripts\Invoke-MFProjectRules.ps1 -InstallPSScriptAnalyzer -ReportPath .\projectRules.md

        Install the latest PSScriptAnalyzer if there is anything to run, and save the report.

    .EXAMPLE
        .\scripts\Invoke-MFProjectRules.ps1 -Path source/functions/Get-Thing.ps1, source/private/Get-Helper.ps1

        Run the project's rule sets over two files only.

    .OUTPUTS
        [PSCustomObject] - HasRuleSets, ThreadStatus (active or closed), Report (markdown), RuleSets, each with its Target
        (Source or Tests), and Files, the number of files checked

    .NOTES
        Author: Adrian Andersson
#>
[CmdletBinding()]
PARAM(
    #Root path of the project. Walks up from this script's directory to moduleForgeConfig.xml by default
    [Parameter()]
    [string]$ProjectPath,
    #Where to save the markdown report. Nothing is saved if this is omitted, or if there are no rule sets
    [Parameter()]
    [string]$ReportPath,
    #Install the latest PSScriptAnalyzer, only if there are rule sets to run. Used by the CI templates
    [Parameter()]
    [switch]$InstallPSScriptAnalyzer,
    #Maximum rows in each report table
    [Parameter()]
    [ValidateRange(1,100)]
    [int]$Top = 5,
    #Only these files, from the project root or in full. Files outside the folders it scans, or that are gone, are left out
    [Parameter()]
    [AllowEmptyCollection()]
    [string[]]$Path,
    #The rule sets whose findings fail the check, as projectRulesMustPass names them, matched without regard to case. Only
    #changes the report's wording and each set's MustPass: this script never throws for findings
    [Parameter()]
    [AllowEmptyCollection()]
    [string[]]$MustPass,
    #How many rule sets run at once, each in a process of its own. 0, the default, is one for each processor, and only
    #when there is enough to check for that to save time. 1 runs them one after another. 2 or more always runs that many at once
    [Parameter()]
    [ValidateRange(0,64)]
    [int]$ThrottleLimit = 0
)

if(!$PSBoundParameters.ContainsKey('InformationAction'))
{
    $InformationPreference = 'Continue'
}

function Get-MFChildFolder
{
    #Case-insensitive folder probe, so this stays cross-platform safe
    PARAM([string]$Path,[string]$Name)
    Get-ChildItem -LiteralPath $Path -Directory -Force -ErrorAction SilentlyContinue | Where-Object { $_.Name -ieq $Name } | Select-Object -First 1
}

function Get-MFFindingKey
{
    #Identifies one finding, so the same parser note can be recognised in every rule set's results
    PARAM([object]$Finding)
    "$($Finding.ScriptPath)|$($Finding.Line)|$($Finding.RuleName)|$($Finding.Message)"
}

function Get-MFMinimumPsVersion
{
    #The project's MinimumPsVersion from moduleForgeConfig.xml, as a version, or nothing if it has none
    PARAM([string]$ProjectPath)
    $configFile = Get-ChildItem -LiteralPath $ProjectPath -File | Where-Object { $_.Name -ieq 'moduleForgeConfig.xml' } | Select-Object -First 1
    if(!$configFile){ return }
    try
    {
        $raw = "$((Import-Clixml -LiteralPath $configFile.FullName -ErrorAction Stop).MinimumPsVersion)"
    }
    catch
    {
        Write-Warning "Unable to read $($configFile.Name): $($_.Exception.Message)"
        return
    }
    $version = $null
    #A [version] needs a minor version, so 7 is read as 7.0
    foreach($text in $raw, "$raw.0")
    {
        if([version]::TryParse($text, [ref]$version)){ return $version }
    }
}

function Get-MFCompatibilityProfile
{
    #The Windows profile PSScriptAnalyzer ships for the oldest version at or above the minimum within its major
    #version, such as 5.1 for 5.0, as a profile for a later major version would report what the minimum does have
    PARAM([version]$Minimum)
    $folder = Join-Path -Path (Get-Module PSScriptAnalyzer | Select-Object -First 1).ModuleBase -ChildPath 'compatibility_profiles'
    $wanted = [version]"$($Minimum.Major).$($Minimum.Minor)"
    Get-ChildItem -LiteralPath $folder -File -ErrorAction SilentlyContinue | Where-Object { $_.Name -like 'win-*' } | ForEach-Object {
        #Such as win-8_x64_10.0.17763.0_5.1.17763.316_x64_4.0.30319.42000_framework: the fourth part is PowerShell's
        $version = $null
        if([version]::TryParse(($_.BaseName -split '_')[3], [ref]$version))
        {
            [PSCustomObject]@{ Name = $_.BaseName; Version = [version]"$($version.Major).$($version.Minor)" }
        }
    } | Where-Object { $_.Version.Major -eq $Minimum.Major -and $_.Version -ge $wanted } |
        Sort-Object -Property @{ Expression = 'Version'; Ascending = $true }, @{ Expression = 'Name'; Descending = $true } |
        Select-Object -First 1 -ExpandProperty Name
}

#One rule set over every file it checks, in a process of its own, for a run with several rule sets at once. A script
#block, as Start-Job runs its text there. It gives one line of JSON: each finding as plain values, which is all that
#comes back from another process, or the error a rule stopped the scan with
$scanInJob = {
    PARAM([string]$AnalyzerPath,[string]$SplatText,[string[]]$SourceFile)
    try
    {
        #The same copy of PSScriptAnalyzer the run itself has loaded
        Import-Module -Name $AnalyzerPath -ErrorAction Stop
        #An array comes back from the text as a list, which PSScriptAnalyzer's settings refuse, so each is made an array
        #again, of strings where it holds only strings, as IncludeRules must be
        #Each table is built again too, with Add, as the ones read from the text hold wrapped values, which the settings
        #refuse as well
        $restore = {
            PARAM($Value)
            if($Value -is [System.Collections.IDictionary])
            {
                $table = @{}
                foreach($key in @($Value.Keys)){ $table.Add($key, (& $restore $Value[$key])) }
                return $table
            }
            if($Value -is [System.Collections.IList])
            {
                $items = [System.Collections.Generic.List[object]]::new()
                foreach($item in $Value){ $items.Add((& $restore $item)) }
                if($items.Count -and !$items.Where{ $_ -isnot [string] }){ return ,[string[]]$items.ToArray() }
                return ,$items.ToArray()
            }
            $Value
        }
        $splat = & $restore ([System.Management.Automation.PSSerializer]::Deserialize($SplatText))
        $position = { PARAM($At) if($At){ @{ Line = $At.LineNumber; Column = $At.ColumnNumber; Text = "$($At.Line)"; Offset = $At.Offset } } }
        $found = foreach($file in $SourceFile)
        {
            Invoke-ScriptAnalyzer -Path $file @splat -ErrorAction Stop | Sort-Object -Property Line, Column, RuleName, Message | ForEach-Object {
                @{
                    Message = "$($_.Message)"
                    RuleName = "$($_.RuleName)"
                    Severity = "$($_.Severity)"
                    ScriptPath = "$($_.ScriptPath)"
                    RuleSuppressionID = $_.RuleSuppressionID
                    Start = & $position $_.Extent.StartScriptPosition
                    End = & $position $_.Extent.EndScriptPosition
                    Text = $_.Extent.Text
                    Corrections = @($_.SuggestedCorrections | Where-Object { $_ } | ForEach-Object {
                        @{ StartLine = $_.StartLineNumber; EndLine = $_.EndLineNumber; StartColumn = $_.StartColumnNumber; EndColumn = $_.EndColumnNumber; Text = "$($_.Text)"; File = "$($_.File)"; Description = "$($_.Description)" }
                    })
                }
            }
        }
        ConvertTo-Json -InputObject @{ Findings = @($found) } -Depth 6 -Compress
    }
    catch
    {
        ConvertTo-Json -InputObject @{ Error = ($_.Exception.Message -split "`r?`n")[0] } -Compress
    }
}

#Where a finding is, for one that came back from another process. PowerShell's own extent works its text out from the
#first and last lines, so one that spans lines would lose the lines between
class MFRuleExtent : System.Management.Automation.Language.IScriptExtent
{
    [string]$File
    [System.Management.Automation.Language.IScriptPosition]$StartScriptPosition
    [System.Management.Automation.Language.IScriptPosition]$EndScriptPosition
    [int]$StartLineNumber
    [int]$StartColumnNumber
    [int]$EndLineNumber
    [int]$EndColumnNumber
    [string]$Text
    [int]$StartOffset
    [int]$EndOffset
    [string] ToString(){ return $this.Text }
}

function ConvertTo-MFDiagnosticRecord
{
    #A finding that came back from another process as plain values, as the record PSScriptAnalyzer gave there, so a run
    #gives the same type, with the same values, however its rule sets ran
    PARAM([object]$Finding)
    $extent = $null
    if($Finding.Start -and $Finding.End)
    {
        $extent = [MFRuleExtent]@{
            File = $Finding.ScriptPath
            StartScriptPosition = [System.Management.Automation.Language.ScriptPosition]::new($Finding.ScriptPath, $Finding.Start.Line, $Finding.Start.Column, $Finding.Start.Text)
            EndScriptPosition = [System.Management.Automation.Language.ScriptPosition]::new($Finding.ScriptPath, $Finding.End.Line, $Finding.End.Column, $Finding.End.Text)
            StartLineNumber = $Finding.Start.Line
            StartColumnNumber = $Finding.Start.Column
            EndLineNumber = $Finding.End.Line
            EndColumnNumber = $Finding.End.Column
            Text = $Finding.Text
            StartOffset = $Finding.Start.Offset
            EndOffset = $Finding.End.Offset
        }
    }
    $corrections = [System.Collections.Generic.List[Microsoft.Windows.PowerShell.ScriptAnalyzer.Generic.CorrectionExtent]]::new()
    foreach($correction in @($Finding.Corrections))
    {
        if($correction){ $corrections.Add([Microsoft.Windows.PowerShell.ScriptAnalyzer.Generic.CorrectionExtent]::new($correction.StartLine, $correction.EndLine, $correction.StartColumn, $correction.EndColumn, $correction.Text, $correction.File, $correction.Description)) }
    }
    #Set as a whole, as a list taken from an expression comes out as its items, which a record with one correction refuses
    $suggested = $null
    if($corrections.Count){ $suggested = $corrections }
    [Microsoft.Windows.PowerShell.ScriptAnalyzer.Generic.DiagnosticRecord]::new(
        $Finding.Message, $extent, $Finding.RuleName, [Microsoft.Windows.PowerShell.ScriptAnalyzer.Generic.DiagnosticSeverity]$Finding.Severity,
        $Finding.ScriptPath, $Finding.RuleSuppressionID, $suggested
    )
}

function Invoke-MFRuleSetScan
{
    #Runs one rule set over every source file, and turns the outcome into a status
    PARAM([hashtable]$RuleSet,[string[]]$SourceFile,[hashtable]$ParserNoise = @{})

    $found = [System.Collections.Generic.List[object]]::new()
    try
    {
        $splat = $RuleSet.Splat
        foreach($file in $SourceFile)
        {
            #-ErrorAction Stop as a rule that throws is otherwise only a printed error and zero findings
            #By column and rule as well as line, as PSScriptAnalyzer runs its rules at once, so two findings on one line
            #come back in either order
            Invoke-ScriptAnalyzer -Path $file @splat -ErrorAction Stop | Sort-Object -Property Line, Column, RuleName, Message | ForEach-Object { $found.Add($_) }
        }
    }
    catch
    {
        Set-MFRuleSetResult -RuleSet $RuleSet -ErrorText $_.Exception.Message
        return
    }
    Set-MFRuleSetResult -RuleSet $RuleSet -Finding $found.ToArray() -ParserNoise $ParserNoise
}

function Set-MFRuleSetResult
{
    #Turns a scan's findings, or the error that stopped it, into the rule set's status, wherever the scan ran
    PARAM([hashtable]$RuleSet,[object[]]$Finding = @(),[string]$ErrorText,[hashtable]$ParserNoise = @{})

    if($ErrorText)
    {
        $RuleSet.Status = 'Failed'
        $RuleSet.Detail = ($ErrorText -split "`r?`n")[0]
        return
    }
    #Parser notes such as TypeNotFound come back with every rule set, but no rule set asked for them
    $findings = @($Finding | Where-Object { $_ -and !$ParserNoise.ContainsKey((Get-MFFindingKey $_)) })

    $RuleSet.Findings = $findings
    if($findings.Count -ge 1)
    {
        $RuleSet.Status = 'Findings'
    }
    elseif($RuleSet.Unconfirmed)
    {
        $RuleSet.Status = 'Unconfirmed'
        $RuleSet.Detail = "no Enable = `$true for $($RuleSet.Unconfirmed -join ', ')"
    }
    else
    {
        $RuleSet.Status = 'Clean'
    }
}

function ConvertTo-MFTableCell
{
    #Rule and exception text is not ours, so stop it breaking the table
    PARAM([string]$Text)
    (($Text -replace '\|','\|') -replace '\s+',' ').Trim()
}

function New-MFReport
{
    PARAM([object[]]$RuleSet,[int]$Top,[string]$AnalyzerVersion,[string]$AnalyzerSource,[string[]]$MustPass)

    #Matched by the Azure DevOps comment job to find this report's thread
    $marker = '<!-- moduleforge:project-rules -->'
    $title = '### 🧭 Project Rules'
    #The same runtime details as the Pester and PSScriptAnalyzer comments
    $footer = @(
        '<details><summary>ℹ️ Runtime info</summary>'
        ''
        "**PSScriptAnalyzer:** $AnalyzerVersion$(if($AnalyzerSource){" · $AnalyzerSource"})"
        "**PSVersion:** $($PSVersionTable.PSVersion.ToString()) $($PSVersionTable.PSEdition)"
        "**OS:** $($PSVersionTable.OS) $($PSVersionTable.Platform)"
        ''
        '</details>'
        ''
        '_This comment was generated automatically by the CI pipeline._'
    ) -join "`n"

    if(!($RuleSet.Where{$_.Status -ne 'Clean'}))
    {
        $cleanNames = ($RuleSet.Name | ForEach-Object { '`{0}`' -f $_ }) -join ', '
        return @(
            $marker
            $title
            ''
            "✅ All rule sets clean: $cleanNames"
            ''
            #Such as Compatibility with nothing to check, so clean isn't read as checked
            $RuleSet.Where{ $_.Detail }.ForEach{ "_$($_.Name): $(ConvertTo-MFTableCell $_.Detail)._"; '' }
            $footer
            ''
        ) -join "`n"
    }

    #The sets whose findings fail the check, as projectRulesMustPass names them
    $named = @(foreach($set in $RuleSet){ if($set.Name -in $MustPass){ $set.Name } })
    $statusText = @{
        Clean = {param($item) if($item.Detail){ "✅ Clean: $(ConvertTo-MFTableCell $item.Detail)" }else{ '✅ Clean' }}
        Findings = {'⚠️ Findings'}
        Unconfirmed = {param($item) "⚠️ May not have run: $(ConvertTo-MFTableCell $item.Detail)"}
        NotRun = {param($item) "❌ Not run: $(ConvertTo-MFTableCell $item.Detail)"}
        Failed = {param($item) "❌ Failed: $(ConvertTo-MFTableCell $item.Detail)"}
    }

    $sections = foreach($item in $RuleSet.Where{$_.Status -eq 'Findings'})
    {
        #With one rule its name adds nothing to the status table, so show what it found instead
        $byMessage = @($item.Findings.RuleName | Sort-Object -Unique).Count -eq 1
        $groupBy = if($byMessage){'Message'}else{'RuleName'}
        $topItems = $item.Findings | Group-Object -Property $groupBy | Sort-Object -Property @{Expression='Count';Descending=$true},'Name' | Select-Object -First $Top
        $topFiles = $item.Findings | Group-Object -Property 'ScriptName' | Sort-Object -Property @{Expression='Count';Descending=$true},'Name' | Select-Object -First $Top
        ''
        "#### $($item.Name)"
        ''
        "|$(if($byMessage){'Finding'}else{'Rule'})|Occurrence|"
        '|-|-|'
        $topItems.ForEach{ "|$(ConvertTo-MFTableCell $_.Name)|$($_.Count)|" }
        ''
        '|Filename|Findings|'
        '|-|-|'
        $topFiles.ForEach{ "|$($_.Name)|$($_.Count)|" }
    }

    @(
        $marker
        $title
        ''
        $(if($named){ "_Your project's own standards. Findings in $(($named | ForEach-Object { '`{0}`' -f $_ }) -join ', ') fail the check, as projectRulesMustPass names them. The rest are advisory._" }else{ "_Your project's own standards. Advisory only._" })
        ''
        '|Rule set|Type|Status|Findings|'
        '|-|-|-|-|'
        $RuleSet.ForEach{ "|$($_.Name)|$($_.Type)|$(& $statusText[$_.Status] $_)|$(if($_.Status -in 'NotRun','Failed'){'-'}else{@($_.Findings).Count})|" }
        $sections
        ''
        "_Up to $Top items per table. See the workflow output for line numbers._"
        ''
        $footer
        ''
    ) -join "`n"
}

if(!$ProjectPath)
{
    # Walk up from this script's directory to find moduleForgeConfig.xml
    $searchPath = $PSScriptRoot
    while($searchPath)
    {
        if(Get-ChildItem -LiteralPath $searchPath -File -ErrorAction SilentlyContinue | Where-Object { $_.Name -ieq 'moduleForgeConfig.xml' })
        {
            $ProjectPath = $searchPath
            break
        }
        $parent = Split-Path $searchPath -Parent
        if($parent -eq $searchPath){ break }
        $searchPath = $parent
    }
    if(!$ProjectPath)
    {
        throw "Unable to locate 'moduleForgeConfig.xml' in '$PSScriptRoot' or any parent directory. Is this a ModuleForge project?"
    }
}
Write-Verbose "Project root: $ProjectPath"

$noRuleSets = [PSCustomObject]@{
    HasRuleSets = $false
    ThreadStatus = $null
    Report = $null
    RuleSets = @()
    Files = 0
}

$rulesFolder = Get-MFChildFolder -Path $ProjectPath -Name 'PSScriptAnalyzer'
if(!$rulesFolder)
{
    Write-Verbose 'No PSScriptAnalyzer folder, nothing to run'
    return $noRuleSets
}

#Found first and run later, so a project with nothing to run never installs anything. Each is a hashtable of the
#file or folder and its Target: Source, or Tests for the ones in testRules, which check *.Tests.ps1 files instead
$settingsFiles = [System.Collections.Generic.List[hashtable]]::new()
$customRules = [System.Collections.Generic.List[hashtable]]::new()
$testRulesFolder = Get-MFChildFolder -Path $rulesFolder.FullName -Name 'testRules'
$places = @(
    @{ Settings = $rulesFolder; Custom = (Get-MFChildFolder -Path $rulesFolder.FullName -Name 'rules'); Target = 'Source' }
    if($testRulesFolder){ @{ Settings = $testRulesFolder; Custom = $testRulesFolder; Target = 'Tests' } }
)
foreach($place in $places)
{
    Get-ChildItem -LiteralPath $place.Settings.FullName -File | Where-Object { $_.Extension -eq '.psd1' } | ForEach-Object {
        $settingsFiles.Add(@{ Item = $_; Target = $place.Target })
    }
    if(!$place.Custom){ continue }
    Get-ChildItem -LiteralPath $place.Custom.FullName | Where-Object {
        if($_.PSIsContainer)
        {
            Get-ChildItem -LiteralPath $_.FullName -File -Recurse | Where-Object { $_.Extension -in '.psm1','.psd1' }
        }
        else
        {
            $_.Extension -eq '.psm1'
        }
    } | ForEach-Object { $customRules.Add(@{ Item = $_; Target = $place.Target }) }
}

if(($settingsFiles.Count + $customRules.Count) -lt 1)
{
    Write-Verbose 'No active files in the PSScriptAnalyzer folder, nothing to run'
    return $noRuleSets
}

$analyzerSource = 'already installed'
$analyzerImportVersion = $null
if($InstallPSScriptAnalyzer)
{
    #The shared installer pins PSScriptAnalyzer to BuildDependencies.psd1, as the other workflows do
    $sharedInstaller = Join-Path -Path $PSScriptRoot -ChildPath 'Install-MFBuildDependencies.ps1'
    if(Test-Path -LiteralPath $sharedInstaller)
    {
        $installed = & $sharedInstaller -ProjectPath $ProjectPath -Name PSScriptAnalyzer
        $analyzerImportVersion = $installed.ModuleVersion
        $analyzerSource = $installed.Description
    }
    else
    {
        #Only if there is something newer. Reinstalling the version a runner already has warns that it is in use
        $installed = Get-Module -ListAvailable -Name PSScriptAnalyzer | Sort-Object -Property Version -Descending | Select-Object -First 1
        if(!$installed -or $installed.Version -lt [version](Find-Module -Name PSScriptAnalyzer).Version)
        {
            Install-Module -Name PSScriptAnalyzer -Force -SkipPublisherCheck -Scope CurrentUser
        }
        $analyzerSource = 'latest from PSGallery'
    }
}
if(!(Get-Module -ListAvailable -Name PSScriptAnalyzer))
{
    throw 'PSScriptAnalyzer must be installed to run project rules. Use -InstallPSScriptAnalyzer to install it.'
}
if($analyzerImportVersion)
{
    #Exactly the version the installer resolved, so a newer copy elsewhere can't take its place
    Import-Module PSScriptAnalyzer -RequiredVersion $analyzerImportVersion -ErrorAction Stop
}
else
{
    Import-Module PSScriptAnalyzer
}
$analyzerVersion = (Get-Module PSScriptAnalyzer | Sort-Object -Property Version -Descending | Select-Object -First 1).Version.ToString()
$knownRules = @((Get-ScriptAnalyzerRule).RuleName)

$sourceFolders = 'functions','public','private','classes','enums','validationClasses'
$sourcePath = Get-MFChildFolder -Path $ProjectPath -Name 'source'
$scriptFiles = @(foreach($folder in $sourceFolders)
{
    $found = if($sourcePath){ Get-MFChildFolder -Path $sourcePath.FullName -Name $folder }
    if($found)
    {
        Get-ChildItem -LiteralPath $found.FullName -File -Recurse | Where-Object { $_.Extension -eq '.ps1' }
    }
})
$sourceFiles = @($scriptFiles | Where-Object { $_.Name -notmatch '\.(Tests|Skip)\.ps1$' } | ForEach-Object { $_.FullName })
#Tests beside the source, in the types' folders too, and in the tests folder
$testsFolder = Get-MFChildFolder -Path $ProjectPath -Name 'tests'
$testFiles = @(
    @($scriptFiles) + @(if($testsFolder){ Get-ChildItem -LiteralPath $testsFolder.FullName -File -Recurse }) |
        Where-Object { $_ -and $_.Name -match '\.Tests\.ps1$' } | ForEach-Object { $_.FullName }
)
if($PSBoundParameters.ContainsKey('Path'))
{
    $wanted = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach($item in $Path.Where{ $_ })
    {
        #Full paths, as .NET resolves a relative one from the process's folder, not the project's
        $null = $wanted.Add([System.IO.Path]::GetFullPath($item, $ProjectPath))
    }
    $sourceFiles = @($sourceFiles.Where{ $wanted.Contains([System.IO.Path]::GetFullPath($_)) })
    $testFiles = @($testFiles.Where{ $wanted.Contains([System.IO.Path]::GetFullPath($_)) })
}
Write-Verbose "Source files: $($sourceFiles.Count). Test files: $($testFiles.Count)"
$filesFor = @{ Source = $sourceFiles; Tests = $testFiles }

$ruleSets = [System.Collections.Generic.List[hashtable]]::new()
#Read once, when a settings file first needs it
$minimumPsVersion = $null

foreach($entry in $settingsFiles)
{
    $file = $entry.Item
    $type = if($entry.Target -eq 'Tests'){ 'Test settings' }else{ 'Settings' }
    $ruleSet = @{ Name = $file.BaseName; Type = $type; Target = $entry.Target; Status = 'NotRun'; Detail = $null; Unconfirmed = @(); Findings = @(); Splat = $null }
    $ruleSets.Add($ruleSet)
    try
    {
        $settings = Import-PowerShellDataFile -LiteralPath $file.FullName -ErrorAction Stop
    }
    catch
    {
        $ruleSet.Detail = "unable to read $($file.Name)"
        continue
    }

    $ruleNames = @(@($settings.IncludeRules) + @(if($settings.Rules){ $settings.Rules.Keys }) | Where-Object { $_ } | Sort-Object -Unique)
    if($ruleNames.Count -lt 1)
    {
        $ruleSet.Detail = 'it does not name any rules'
        continue
    }

    #Exact names only. This catches a typo, a wildcard, or a PSScriptAnalyzer too old to have the rule
    $unknownRules = @($ruleNames.Where{ $_ -notin $knownRules })
    if($unknownRules)
    {
        $ruleSet.Detail = "$($unknownRules -join ', ') not found"
        continue
    }

    #Default-off rules need Enable, and PSScriptAnalyzer can't say which rules those are, so this only flags
    #the rule set if it finds nothing
    $ruleSet.Unconfirmed = @($ruleNames.Where{ !($settings.Rules -and $settings.Rules[$_] -and $settings.Rules[$_].Enable) })

    #The compatibility rules check against the project's MinimumPsVersion, unless the settings name their own targets
    $targetKey = @{ PSUseCompatibleSyntax = 'TargetVersions'; PSUseCompatibleCommands = 'TargetProfiles'; PSUseCompatibleTypes = 'TargetProfiles' }
    $compatible = @($ruleNames.Where{ $targetKey.ContainsKey($_) -and !($settings.Rules -and $settings.Rules[$_] -and $settings.Rules[$_][$targetKey[$_]]) })
    if($compatible)
    {
        if(!$minimumPsVersion){ $minimumPsVersion = Get-MFMinimumPsVersion -ProjectPath $ProjectPath }
        if(!$minimumPsVersion)
        {
            $ruleSet.Detail = 'no MinimumPsVersion in moduleForgeConfig.xml to check against'
            continue
        }
        if(!$settings.Rules){ $settings.Rules = @{} }
        #PSScriptAnalyzer knows of no syntax added after PowerShell 7.0, and has a profile only for some versions
        $nothingToCheck = @(foreach($rule in $compatible)
        {
            if(!$settings.Rules[$rule]){ $settings.Rules[$rule] = @{} }
            $target = if($rule -eq 'PSUseCompatibleSyntax')
            {
                if($minimumPsVersion -lt [version]'7.0'){ "$($minimumPsVersion.Major).$($minimumPsVersion.Minor)" }
            }
            else
            {
                Get-MFCompatibilityProfile -Minimum $minimumPsVersion
            }
            if($target){ $settings.Rules[$rule][$targetKey[$rule]] = @($target) }else{ $rule }
        })
        if($nothingToCheck)
        {
            $ruleNames = @($ruleNames.Where{ $_ -notin $nothingToCheck })
            $ruleSet.Unconfirmed = @($ruleSet.Unconfirmed.Where{ $_ -notin $nothingToCheck })
            foreach($rule in $nothingToCheck){ $settings.Rules.Remove($rule) }
            Write-Verbose "$($file.Name): nothing to check for $($nothingToCheck -join ', ') against PowerShell $minimumPsVersion"
        }
        if($ruleNames.Count -lt 1)
        {
            #Said in the report, so a clean result isn't mistaken for code checked and found compatible
            $ruleSet.Status = 'Clean'
            $ruleSet.Detail = "nothing to check, as MinimumPsVersion is $minimumPsVersion and PSScriptAnalyzer knows of no changes after PowerShell 7.0"
            continue
        }
    }

    #An explicit rule list is what keeps the default rules out
    #A loop, not 'a','b','c'.ForEach{}, which only acts on the last name and writes the others to the output
    foreach($key in 'IncludeDefaultRules','CustomRulePath','RecurseCustomRulePath')
    {
        $settings.Remove($key)
    }
    $settings.IncludeRules = [string[]]$ruleNames
    $ruleSet.Splat = @{ Settings = $settings }
}

foreach($entry in $customRules)
{
    $item = $entry.Item
    $ruleSets.Add(@{
        Name = $item.BaseName
        Type = if($entry.Target -eq 'Tests'){ 'Test rules' }else{ 'Custom rules' }
        Target = $entry.Target
        Status = 'NotRun'
        Detail = $null
        Unconfirmed = @()
        Findings = @()
        #The empty Settings stops a settings file beside a source file bringing the default rules back
        Splat = @{ CustomRulePath = $item.FullName; RecurseCustomRulePath = $true; Settings = @{} }
    })
}

#PSScriptAnalyzer reports some parser notes, such as TypeNotFound for a class defined in another file, whatever
#rules run. A rule name that matches nothing returns only those notes, so they can be removed from each rule set
$parserNoise = @{}
#Only the files a rule set checks: test files only when there is a rule set for them
$checkedFiles = @(@($ruleSets | ForEach-Object { $_.Target }) | Sort-Object -Unique | ForEach-Object { $filesFor[$_] })
if($ruleSets.Where{ $_.Splat })
{
    foreach($file in $checkedFiles)
    {
        Invoke-ScriptAnalyzer -Path $file -Settings @{ IncludeRules = @('MFNoRuleMatchesThisName') } -ErrorAction SilentlyContinue | ForEach-Object {
            $parserNoise[(Get-MFFindingKey $_)] = $true
        }
    }
}

#Several at once only when it saves time: a process takes a second or two to start and load PSScriptAnalyzer, which a
#few scans don't repay. -ThrottleLimit 2 or more asks for it whatever the size
$toScan = @($ruleSets.Where{ $_.Splat })
$scans = 0
foreach($ruleSet in $toScan){ $scans += @($filesFor[$ruleSet.Target]).Count }
$atOnce = if($ThrottleLimit -eq 1 -or $toScan.Count -lt 2){ 1 }
    elseif($ThrottleLimit -ge 2){ $ThrottleLimit }
    elseif($scans -ge 300){ [Math]::Max([Environment]::ProcessorCount, 2) }
    else{ 1 }
$atOnce = [Math]::Min($atOnce, [Math]::Max($toScan.Count, 1))
Write-Verbose "$($toScan.Count) rule sets to run, $scans scans, $atOnce at once"

$showRuleSet = {
    PARAM([hashtable]$RuleSet)
    Write-Information "$($RuleSet.Name): $($RuleSet.Status) $(if($RuleSet.Detail){"- $($RuleSet.Detail)"}else{"($(@($RuleSet.Findings).Count))"})"
    $RuleSet.Findings.ForEach{ Write-Information "  $($_.ScriptName):$($_.Line) [$($_.RuleName)] $($_.Message)" }
}

if($atOnce -lt 2)
{
    foreach($ruleSet in $ruleSets)
    {
        if($ruleSet.Splat)
        {
            Invoke-MFRuleSetScan -RuleSet $ruleSet -SourceFile $filesFor[$ruleSet.Target] -ParserNoise $parserNoise
        }
        & $showRuleSet $ruleSet
    }
}
else
{
    #By its manifest, which adds each finding's Line and Column. The module's own Path is its code alone, without them
    $analyzerPath = Join-Path -Path (Get-Module PSScriptAnalyzer | Sort-Object -Property Version -Descending | Select-Object -First 1).ModuleBase -ChildPath 'PSScriptAnalyzer.psd1'
    $waiting = [System.Collections.Generic.Queue[hashtable]]::new()
    foreach($ruleSet in $toScan){ $waiting.Enqueue($ruleSet) }
    $running = @{}
    $finished = @{}
    $shown = 0
    try
    {
        while($waiting.Count -or $running.Count)
        {
            while($waiting.Count -and $running.Count -lt $atOnce)
            {
                $ruleSet = $waiting.Dequeue()
                $job = try
                {
                    #From the temp folder, as Start-Job can't start in a folder whose name has brackets. Every path it's given is full
                    Start-Job -ScriptBlock $scanInJob -WorkingDirectory ([System.IO.Path]::GetTempPath()) -ErrorAction Stop -ArgumentList @(
                        $analyzerPath
                        [System.Management.Automation.PSSerializer]::Serialize($ruleSet.Splat, 10)
                        ,[string[]]@($filesFor[$ruleSet.Target])
                    )
                }
                catch
                {
                    Write-Verbose "$($ruleSet.Name): unable to start a process for it, so it runs here: $($_.Exception.Message)"
                    $null
                }
                if($job){ $running[$job.Id] = @{ Job = $job; RuleSet = $ruleSet } }
                else
                {
                    Invoke-MFRuleSetScan -RuleSet $ruleSet -SourceFile $filesFor[$ruleSet.Target] -ParserNoise $parserNoise
                    $finished[$ruleSets.IndexOf($ruleSet)] = $true
                }
            }
            if($running.Count)
            {
                $done = Wait-Job -Job @($running.Values.Job) -Any
                $entry = $running[$done.Id]
                $running.Remove($done.Id)
                $ruleSet = $entry.RuleSet
                $text = @(Receive-Job -Job $done -ErrorAction SilentlyContinue | Where-Object { $_ -is [string] }) | Select-Object -Last 1
                Remove-Job -Job $done -Force
                $scan = try{ ConvertFrom-Json -InputObject "$text" -ErrorAction Stop }catch{ $null }
                if($scan.Error){ Set-MFRuleSetResult -RuleSet $ruleSet -ErrorText $scan.Error }
                elseif($scan)
                {
                    Set-MFRuleSetResult -RuleSet $ruleSet -Finding @($scan.Findings | Where-Object { $_ } | ForEach-Object { ConvertTo-MFDiagnosticRecord -Finding $_ }) -ParserNoise $parserNoise
                }
                else
                {
                    #The process gave nothing to read, so the scan runs here, where an error can be seen
                    Write-Verbose "$($ruleSet.Name): its process gave no result, so it runs here"
                    Invoke-MFRuleSetScan -RuleSet $ruleSet -SourceFile $filesFor[$ruleSet.Target] -ParserNoise $parserNoise
                }
                $finished[$ruleSets.IndexOf($ruleSet)] = $true
            }
            #Each rule set's lines as soon as every one before it is done, so they read in the same order every run
            while($shown -lt $ruleSets.Count -and (!$ruleSets[$shown].Splat -or $finished[$shown]))
            {
                & $showRuleSet $ruleSets[$shown]
                $shown++
            }
        }
    }
    finally
    {
        #Only if the run was stopped part way
        foreach($entry in @($running.Values)){ Remove-Job -Job $entry.Job -Force -ErrorAction SilentlyContinue }
    }
}

#MustPass: whether -MustPass names the set, so its findings fail the check
$results = @($ruleSets | Sort-Object -Property { $_.Name } | ForEach-Object { $_.MustPass = $_.Name -in $MustPass; [PSCustomObject]$_ })
$report = New-MFReport -RuleSet $results -Top $Top -AnalyzerVersion $analyzerVersion -AnalyzerSource $analyzerSource -MustPass $MustPass
if($ReportPath)
{
    $report | Out-File -FilePath $ReportPath -Encoding UTF8
}

[PSCustomObject]@{
    HasRuleSets = $true
    ThreadStatus = if($results.Where{$_.Status -ne 'Clean'}){'active'}else{'closed'}
    Report = $report
    RuleSets = $results
    Files = $checkedFiles.Count
}
