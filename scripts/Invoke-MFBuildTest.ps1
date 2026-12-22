<#
    .SYNOPSIS
        Run the tests in buildTest/ against the built module, as a user would install it.

    .DESCRIPTION
        Unit tests load functions from source/, so they can't see what the build changes: the manifest's export
        lists, the compiled .psm1, and how the package installs. This runs every *.Tests.ps1 in buildTest/
        against the built module instead.

        Where the module comes from:
          - -Repository and -Version  saves that version from a package repository, such as the local one Build and
                                      Release publishes to, into a folder of its own, so the package tested is the
                                      one released. Build and Release does this
          - -ModuleFolder             a folder holding the module, build/ by default, as Invoke-MFPreFlight uses

        Either way that folder goes first on PSModulePath, and the run stops if the module is found anywhere else.

        Before any test runs, every module in the manifest's RequiredModules must be listed in
        BuildDependencies.psd1, as that is what CI installs: one that isn't fails the run, naming it.

        Does not import or depend on ModuleForge. Safe to run in a clean CI environment, once the modules the
        tests need are installed, such as with Install-MFBuildDependencies.ps1 -ForBuildTest.

    .EXAMPLE
        .\scripts\Invoke-MFBuildTest.ps1

        Run buildTest/ against the module in build/, after Build-MFProject or Invoke-MFBuildPreRelease.

    .EXAMPLE
        .\scripts\Invoke-MFBuildTest.ps1 -Repository LocalTestRepository -Version 1.2.0-prev003 -Output Detailed

        Save 1.2.0-prev003 from LocalTestRepository into a folder of its own, then run buildTest/ against it.

    .OUTPUTS
        [PSCustomObject] - Result (Passed, Failed or Skipped), the counts, each failed test, any RequiredModules
        not in BuildDependencies.psd1, and where the module tested was

    .NOTES
        Author: Adrian Andersson
#>
#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '6.3.0' }
[CmdletBinding(DefaultParameterSetName = 'Folder')]
PARAM(
    #A folder holding the module to test. build/ in the project by default
    [Parameter(ParameterSetName = 'Folder')]
    [string]$ModuleFolder,
    #A registered package repository to save the module from, such as the local one Build and Release publishes to
    [Parameter(Mandatory, ParameterSetName = 'Repository')]
    [string]$Repository,
    #The version to save from -Repository, prerelease label included
    [Parameter(Mandatory, ParameterSetName = 'Repository')]
    [string]$Version,
    #The Pester version to import, such as the one Install-MFBuildDependencies.ps1 reported. The newest installed by default
    [Parameter()]
    [string]$PesterVersion,
    #How much Pester writes as it runs
    [Parameter()]
    [ValidateSet('None','Normal','Detailed','Diagnostic')]
    [string]$Output = 'Normal',
    #Root path of the project. Walks up from this script's directory to moduleForgeConfig.xml by default
    [Parameter()]
    [string]$ProjectPath
)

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
$ProjectPath = (Resolve-Path -LiteralPath $ProjectPath).ProviderPath
Write-Verbose "Project root: $ProjectPath"
$configFile = Get-ChildItem -LiteralPath $ProjectPath -File | Where-Object { $_.Name -ieq 'moduleForgeConfig.xml' } | Select-Object -First 1
$moduleName = (Import-Clixml -LiteralPath $configFile.FullName).moduleName

$result = [ordered]@{
    Result = 'Skipped'
    Passed = 0
    Failed = 0
    Skipped = 0
    FailedContainers = 0
    FailedTests = @()
    MissingDependencies = @()
    ModuleBase = $null
    Note = $null
}

$testFolder = Join-Path -Path $ProjectPath -ChildPath 'buildTest'
if(!@(Get-ChildItem -LiteralPath $testFolder -Filter '*.Tests.ps1' -File -Recurse -ErrorAction SilentlyContinue).Count)
{
    $result.Note = 'No *.Tests.ps1 in buildTest/, so there is no build test'
    Write-Warning $result.Note
    return [PSCustomObject]$result
}

if($PSCmdlet.ParameterSetName -eq 'Repository')
{
    #Into a folder of its own, so the package tested is the one released, and nothing installed already gets in the way.
    #Its dependencies are the ones already installed, so none are looked for in the repository
    $ModuleFolder = Join-Path -Path ([IO.Path]::GetTempPath()) -ChildPath "mfBuildTest-$([guid]::NewGuid().Guid.Substring(0,8))"
    New-Item -ItemType Directory -Path $ModuleFolder -Force | Out-Null
    Save-PSResource -Name $moduleName -Version $Version -Prerelease -Repository $Repository -Path $ModuleFolder -TrustRepository -SkipDependencyCheck -ErrorAction Stop
}elseif(!$ModuleFolder){
    $ModuleFolder = Join-Path -Path $ProjectPath -ChildPath 'build'
}
$ModuleFolder = (Resolve-Path -LiteralPath $ModuleFolder -ErrorAction Stop).ProviderPath

#Import-Module finds the folder by the module's name, and Linux is case-sensitive. Some feeds lowercase the package id
$saved = Get-ChildItem -LiteralPath $ModuleFolder -Directory | Where-Object { $_.Name -ieq $moduleName }
if(!$saved){ throw "❌ No $moduleName folder in $ModuleFolder" }
if($saved.Name -cne $moduleName){ Rename-Item -LiteralPath $saved.FullName -NewName $moduleName }

$env:PSModulePath = "$ModuleFolder$([IO.Path]::PathSeparator)$env:PSModulePath"
$moduleFound = Get-Module -Name $moduleName -ListAvailable | Select-Object -First 1
if(!$moduleFound -or !$moduleFound.ModuleBase.StartsWith($ModuleFolder)){ throw "❌ $moduleName was found at $($moduleFound.ModuleBase), not in $ModuleFolder" }
$result.ModuleBase = $moduleFound.ModuleBase
Write-Verbose "Testing $moduleName from $($moduleFound.ModuleBase)"

#What CI installs is BuildDependencies.psd1, so a required module it doesn't list can't be there when the tests import the module
$manifest = Import-PowerShellDataFile -LiteralPath $moduleFound.Path
$required = @($manifest.RequiredModules | ForEach-Object { if($_ -is [hashtable]){ $_.ModuleName }else{ "$_" } } | Where-Object { $_ })
if($required)
{
    $dependencyFile = Get-ChildItem -LiteralPath $ProjectPath -File | Where-Object { $_.Name -ieq 'BuildDependencies.psd1' } | Select-Object -First 1
    $listed = if($dependencyFile){ @((Import-PowerShellDataFile -LiteralPath $dependencyFile.FullName).Keys) }else{ @() }
    $result.MissingDependencies = @($required | Where-Object { $_ -notin $listed })
    if($result.MissingDependencies)
    {
        $result.Result = 'Failed'
        $result.Note = "$moduleName's RequiredModules lists $($result.MissingDependencies -join ', '), not in BuildDependencies.psd1, so CI doesn't install it and the module can't import. Add it there, with the version range it needs"
        Write-Warning $result.Note
        return [PSCustomObject]$result
    }
}

$pesterSplat = @{ Name = 'Pester' }
if($PesterVersion){ $pesterSplat.RequiredVersion = $PesterVersion }else{ $pesterSplat.MinimumVersion = '6.3.0' }
Import-Module @pesterSplat
$config = New-PesterConfiguration
$config.Run.Path = $testFolder
$config.Run.PassThru = $true
$config.Output.Verbosity = $Output
$run = Invoke-Pester -Configuration $config

$result.Passed = $run.PassedCount
$result.Failed = $run.FailedCount
$result.Skipped = $run.SkippedCount
$result.FailedContainers = $run.FailedContainersCount
#Result also catches a test file that failed to load, which FailedCount does not count
$result.Result = if($run.FailedCount -eq 0 -and $run.FailedContainersCount -eq 0 -and $run.Result -eq 'Passed'){ 'Passed' }else{ 'Failed' }
$result.FailedTests = @(
    foreach($test in $run.Failed)
    {
        $where = if($test.ScriptBlock.File){ "$([IO.Path]::GetRelativePath($ProjectPath, $test.ScriptBlock.File).Replace('\', '/')):$($test.ScriptBlock.StartPosition.StartLine)" }
        "$($test.ExpandedPath)$(if($where){ " ($where)" }): $(("$($test.ErrorRecord[0].Exception.Message)" -split '\r?\n')[0])"
    }
    foreach($container in $run.Containers | Where-Object { $_.Result -eq 'Failed' -and $_.ErrorRecord })
    {
        "$($container.Item): $(("$($container.ErrorRecord[0].Exception.Message)" -split '\r?\n')[0])"
    }
)
[PSCustomObject]$result
