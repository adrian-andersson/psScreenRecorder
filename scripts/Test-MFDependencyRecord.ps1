<#
    .SYNOPSIS
        Checks the dependencies a job saved against the record in a package's manifest: the same modules, with the same content.

    .DESCRIPTION
        Build and Release's build job saves the project's dependencies, builds against them, and writes what it
        saved into the manifest inside the package, with Add-MFDependencyRecord. Its test job, on another machine,
        saves them again with Install-MFBuildDependencies.ps1 -SavePath, and runs this before the build test. So
        the record describes what the module was tested with, not only what it was built with, and a module that
        changed in its repository between the two jobs is caught.

        The record is PrivateData.ModuleForge in the manifest: Dependencies, what the module needs when it runs,
        and BuildToolDependencies, what built and tested it. Each entry is one module at one version, with the
        SHA256 of its whole content. They are compared with the lists in the build setup file, mfBuildSetup.json,
        that this job's save wrote.

        For Dependencies, each of these is a problem:
          - a module in the record that wasn't saved here, or one saved here that isn't in the record, which is
            what a version range gives when a newer version was published between the two jobs
          - a module whose content isn't what the record has, or that came from another repository

        The same differences in BuildToolDependencies are warnings, as build tools come from the runner, and the
        test job can use another runner image.

        A package with no record, as one built by a ModuleForge older than Add-MFDependencyRecord has, is not a
        problem: Recorded is false, with a warning, and nothing is compared.

        The manifest is read from the package as data, so nothing in it runs. Needs only PowerShell: it does not
        import or depend on ModuleForge.

    .EXAMPLE
        ./scripts/Test-MFDependencyRecord.ps1 -PackagePath ./handover/MyModule.1.2.0.nupkg -SetupFile $env:RUNNER_TEMP/mfModules/mfBuildSetup.json -FailOnProblem

        Stops the job when what was saved here isn't what the package's record says it was built with.

    .OUTPUTS
        [PSCustomObject] - Recorded, Compared and Matched, how many entries of both lists, and Problems and Warnings, each naming a module

    .NOTES
        Author: Adrian Andersson
#>
[CmdletBinding()]
[OutputType([PSCustomObject])]
PARAM(
    #The package whose manifest holds the record
    [Parameter(Mandatory)]
    [string]$PackagePath,
    #The build setup file, mfBuildSetup.json, written by this job's Install-MFBuildDependencies.ps1 -SavePath
    [Parameter(Mandatory)]
    [string]$SetupFile,
    #Throw when there are problems, naming each
    [Parameter()]
    [switch]$FailOnProblem
)

$package = Get-Item -LiteralPath $PackagePath -ErrorAction Stop
$setupItem = Get-Item -LiteralPath $SetupFile -ErrorAction Stop
$setup = Get-Content -LiteralPath $setupItem.FullName -Raw | ConvertFrom-Json -AsHashtable -ErrorAction Stop
if($setup -isnot [System.Collections.IDictionary] -or "$($setup.SchemaVersion)" -ne '1')
{
    throw "$($setupItem.FullName) isn't a build setup file this script reads: its SchemaVersion should be 1"
}

#The manifest, straight from the package, which is a zip
Add-Type -AssemblyName System.IO.Compression.FileSystem
$readEntry = {
    param($Entry)
    $reader = [System.IO.StreamReader]::new($Entry.Open())
    try{ $reader.ReadToEnd() }finally{ $reader.Dispose() }
}
$zip = [System.IO.Compression.ZipFile]::OpenRead($package.FullName)
try{
    $nuspec = @($zip.Entries | Where-Object { $_.FullName -notmatch '[\\/]' -and $_.FullName -like '*.nuspec' })
    if($nuspec.Count -ne 1)
    {
        throw "$($package.FullName) should hold one .nuspec file, and holds $($nuspec.Count)"
    }
    $moduleName = "$(([xml](& $readEntry $nuspec[0])).package.metadata.id)"
    $manifestEntry = @($zip.Entries | Where-Object { $_.FullName -eq "$moduleName.psd1" })
    if(!$moduleName -or $manifestEntry.Count -ne 1)
    {
        throw "$($package.FullName) has no manifest named for its package, '$moduleName.psd1'"
    }
    $manifestText = & $readEntry $manifestEntry[0]
}finally{
    $zip.Dispose()
}
$errors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseInput($manifestText, [ref]$null, [ref]$errors)
if($errors)
{
    throw "The manifest in $($package.Name) can't be read: $($errors[0].Message)"
}
$table = $ast.Find({ param($node) $node -is [System.Management.Automation.Language.HashtableAst] }, $false)
if(!$table)
{
    throw "The manifest in $($package.Name) isn't a hashtable"
}
#As data: nothing in the manifest runs, and one holding anything but data is refused
$manifest = $table.SafeGetValue()

$problems = [System.Collections.Generic.List[string]]::new()
$warnings = [System.Collections.Generic.List[string]]::new()
$section = if($manifest.PrivateData -is [System.Collections.IDictionary]){ $manifest.PrivateData.ModuleForge }
$recorded = $section -is [System.Collections.IDictionary] -and $section.ContainsKey('Dependencies')
$compared = 0
$matched = 0
if(!$recorded)
{
    $warnings.Add("The manifest in $($package.Name) has no dependency record, so there is nothing to compare what was saved here with. Add-MFDependencyRecord writes one, in a build with a ModuleForge that has it")
}else{
    foreach($list in 'Dependencies', 'BuildToolDependencies')
    {
        #A difference in what the module runs with is a problem. One in the build tools is a warning
        #Assigned, not returned from an if, which would unroll an empty list into nothing
        $found = $warnings
        if($list -eq 'Dependencies'){ $found = $problems }
        $inRecord = [ordered]@{}
        foreach($entry in @($section[$list] | Where-Object { $_ -is [System.Collections.IDictionary] })){ $inRecord["$($entry.Name)@$($entry.Version)"] = $entry }
        $savedHere = [ordered]@{}
        foreach($entry in @($setup[$list] | Where-Object { $_ -is [System.Collections.IDictionary] })){ $savedHere["$($entry.Name)@$($entry.Version)"] = $entry }
        foreach($key in $inRecord.Keys)
        {
            $compared++
            $was = $inRecord[$key]
            $now = $savedHere[$key]
            if(!$now)
            {
                #Declared and never installed, in both jobs, such as with SkipDependencyCheck, has nothing to compare
                $other = @($savedHere.Values | Where-Object { $_.Name -eq $was.Name } | ForEach-Object { $_.Version })
                $found.Add("$key is in the record's $list, and wasn't saved here$(if($other){ ", where $($was.Name) is $($other -join ', ')" })")
                continue
            }
            if([bool]$was.Installed -ne [bool]$now.Installed)
            {
                $found.Add("$key was $(if($was.Installed){ 'installed' }else{ 'declared, and not installed,' }) when the module was built, and is $(if($now.Installed){ 'installed' }else{ 'not installed' }) here")
                continue
            }
            if("$($was.Repository)" -ne "$($now.Repository)")
            {
                $found.Add("$key came from $(if($was.Repository){ $was.Repository }else{ 'no named repository' }) when the module was built, and from $(if($now.Repository){ $now.Repository }else{ 'no named repository' }) here")
                continue
            }
            if("$($was.ContentSHA256)" -ne "$($now.ContentSHA256)")
            {
                $found.Add("$key isn't what the module was built with: its content is $($now.ContentSHA256) here, and $($was.ContentSHA256) in the record")
                continue
            }
            $matched++
        }
        foreach($key in $savedHere.Keys)
        {
            if(!$inRecord.Contains($key))
            {
                $found.Add("$key was saved here, and isn't in the record's $list")
            }
        }
    }
}

if($FailOnProblem -and $problems.Count)
{
    throw "What was saved here isn't what $($package.Name) was built with:`n  $($problems -join "`n  ")"
}
[PSCustomObject]@{
    Package = $package.FullName
    Module = $moduleName
    Recorded = $recorded
    Compared = $compared
    Matched = $matched
    Problems = @($problems)
    Warnings = @($warnings)
}
