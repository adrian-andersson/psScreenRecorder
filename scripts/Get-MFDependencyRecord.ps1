<#
    .SYNOPSIS
        Record the modules in a folder: each one's version, hashes, where it came from and what it depends on.

    .DESCRIPTION
        Walks the modules Save-PSResource or Install-PSResource put in a folder, and gives one entry for each,
        keyed by name and version, so a module needed twice appears once, two versions of one module are two
        entries, and modules that depend on each other need no special case.

        Each entry has:
          - Name, Version   the module, with any prerelease label
          - Repository      the repository it came from, as PSResourceGet recorded it when it was saved
          - RepositoryUri   only for PSGallery and MAR, and only when the address it came from is theirs. Another
                            feed is named, never located, as its address can name an organisation
          - Psd1SHA256      the manifest's hash. Empty when there is none
          - Psm1SHA256      the root module's hash. Empty when the module has no .psm1, as a compiled one hasn't
          - ContentSHA256   one hash over every file in the module's folder: each file's SHA-256 and its path from
                            the folder, with forward slashes, one per line, in ordinal path order, then hashed.
                            PSGetModuleInfo.xml is left out, as the install writes it. Covers a compiled module,
                            and a .psm1 that loads other files
          - DependsOn       the entries it needs, as Name@Version, from its manifest's RequiredModules and
                            ExternalModuleDependencies
          - Direct          whether the project names it itself, with -Direct
          - Installed       false for a module something needs that isn't in the folder, such as one skipped with
                            skipDependencyCheck. Its version is then what was asked for

        With -Expected, it also checks where each module came from. A module the project lists must have come
        from the repository its entry names, at that repository's address. A module it doesn't list, which
        arrived as something else's dependency, must have come from the same repository as a module that needs
        it, as PSResourceGet looks for a package's dependencies only where the package came from. A module
        nothing lists or needs is a problem too. Each is named in Problems.

        Does not import or depend on ModuleForge or PSResourceGet. It reads files only.

    .EXAMPLE
        .\scripts\Get-MFDependencyRecord.ps1 -Path $env:RUNNER_TEMP/mfModules

        The record of every module saved in the folder.

    .EXAMPLE
        .\scripts\Get-MFDependencyRecord.ps1 -Path ./saved -Direct ImportExcel -Expected @{ ImportExcel = @{ Repository = 'Vetted'; Uri = 'https://registry.example.org' } } -FailOnProblem

        The same, marking ImportExcel as named by the project, and failing unless it came from Vetted, at that address.

    .OUTPUTS
        [PSCustomObject] - Entries and Problems

    .NOTES
        Author: Adrian Andersson
#>
[CmdletBinding()]
PARAM(
    #A folder of saved modules, as Save-PSResource lays them out: a folder for each module, holding one for each version
    [Parameter()]
    [string]$Path,
    #Module version folders to record as well, or instead, such as an installed build tool's ModuleBase
    [Parameter()]
    [string[]]$ModuleBase,
    #The modules the project names itself
    [Parameter()]
    [string[]]$Direct,
    #Where each module the project lists should have come from: its name, with the Repository its entry names and, when known, that repository's Uri
    [Parameter()]
    [hashtable]$Expected,
    #Fail, naming every problem, when a module came from somewhere it shouldn't have
    [Parameter()]
    [switch]$FailOnProblem
)

$psGalleryUri = 'https://www.powershellgallery.com/api/v2'
$marUri = 'https://mcr.microsoft.com'

function ConvertTo-MFFeedUri
{
    #Lowercase scheme and host, and no trailing slash, so the same feed always reads the same
    PARAM([object]$Uri)
    $parsed = $null
    if("$Uri" -and [uri]::TryCreate("$Uri", [System.UriKind]::Absolute, [ref]$parsed)){ $parsed.GetLeftPart([System.UriPartial]::Path).TrimEnd('/') }else{ "$Uri" }
}

function Get-MFContentHash
{
    #One hash over the folder: every file's hash and path, in ordinal path order. The same lines sha256sum writes
    PARAM([string]$Folder)
    $root = (Resolve-Path -LiteralPath $Folder).ProviderPath.TrimEnd('\', '/')
    #-Force, as a file whose name starts with a dot is hidden on Linux and macOS
    #Typed, as sorting an untyped array sorts a copy of it, and leaves this one in the order the disk gave
    [string[]]$files = @(Get-ChildItem -LiteralPath $root -File -Recurse -Force | ForEach-Object { $_.FullName.Substring($root.Length + 1).Replace('\', '/') } | Where-Object { $_ -ne 'PSGetModuleInfo.xml' })
    [Array]::Sort($files, [System.StringComparer]::Ordinal)
    $lines = foreach($file in $files){ "$((Get-FileHash -LiteralPath (Join-Path -Path $root -ChildPath $file) -Algorithm SHA256).Hash.ToLower())  $file" }
    $bytes = [System.Text.Encoding]::UTF8.GetBytes((($lines -join "`n") + "`n"))
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try{ [System.BitConverter]::ToString($sha.ComputeHash($bytes)).Replace('-', '').ToLower() }finally{ $sha.Dispose() }
}

function Get-MFFileHashOrEmpty
{
    PARAM([string]$File)
    if($File -and (Test-Path -LiteralPath $File -PathType Leaf)){ (Get-FileHash -LiteralPath $File -Algorithm SHA256).Hash.ToLower() }else{ '' }
}

#Every module version folder to record
$folders = [System.Collections.Generic.List[string]]::new()
if($Path)
{
    $root = (Resolve-Path -LiteralPath $Path -ErrorAction Stop).ProviderPath
    foreach($moduleFolder in Get-ChildItem -LiteralPath $root -Directory)
    {
        foreach($versionFolder in Get-ChildItem -LiteralPath $moduleFolder.FullName -Directory)
        {
            #Only a folder that holds a module: its manifest, or what the install wrote about it
            if(Get-ChildItem -LiteralPath $versionFolder.FullName -File | Where-Object { $_.Name -ieq "$($moduleFolder.Name).psd1" -or $_.Name -eq 'PSGetModuleInfo.xml' })
            {
                $folders.Add($versionFolder.FullName)
            }
        }
    }
}
foreach($base in $ModuleBase | Where-Object { $_ })
{
    $resolved = (Resolve-Path -LiteralPath $base -ErrorAction Stop).ProviderPath
    if($resolved -notin $folders){ $folders.Add($resolved) }
}

#Read each module as it is on disk
$modules = foreach($folder in $folders)
{
    $infoFile = Join-Path -Path $folder -ChildPath 'PSGetModuleInfo.xml'
    #What PSResourceGet recorded when it saved the module. Clixml is data, so reading it runs nothing
    $info = if(Test-Path -LiteralPath $infoFile -PathType Leaf){ try{ Import-Clixml -LiteralPath $infoFile -ErrorAction Stop }catch{ Write-Verbose "Can't read $($infoFile): $($_.Exception.Message)" } }
    #Named by what recorded it, or by its folder: the one above a version folder, or its own when a module has no version folder, as one that ships with PowerShell hasn't
    $ownName = Split-Path -Path $folder -Leaf
    $name = if($info.Name){ "$($info.Name)" }
        elseif(Get-ChildItem -LiteralPath $folder -File | Where-Object { $_.Name -ieq "$ownName.psd1" }){ $ownName }
        else{ Split-Path -Path (Split-Path -Path $folder -Parent) -Leaf }
    $manifestFile = Get-ChildItem -LiteralPath $folder -File | Where-Object { $_.Name -ieq "$name.psd1" } | Select-Object -First 1
    #A manifest is read as data, so nothing in it runs. One that isn't plain data leaves what the package declared
    $manifest = if($manifestFile){ try{ Import-PowerShellDataFile -LiteralPath $manifestFile.FullName -ErrorAction Stop }catch{ Write-Verbose "Can't read $($manifestFile.FullName) as data: $($_.Exception.Message)" } }

    $version = if($manifest.ModuleVersion){ "$($manifest.ModuleVersion)" }elseif($info.Version){ "$($info.Version)" }else{ Split-Path -Path $folder -Leaf }
    $prerelease = if($manifest){ "$($manifest.PrivateData.PSData.Prerelease)" }else{ "$($info.Prerelease)" }
    if($prerelease){ $version = "$version-$($prerelease.TrimStart('-'))" }

    #What it needs: each with the version asked for, and whether that is an exact one
    $needs = @(
        if($manifest)
        {
            foreach($required in @($manifest.RequiredModules))
            {
                if($required -is [System.Collections.IDictionary])
                {
                    [PSCustomObject]@{ Name = "$($required.ModuleName)"; Exact = "$($required.RequiredVersion)"; Minimum = "$($required.ModuleVersion)"; Maximum = "$($required.MaximumVersion)"; External = $false }
                }elseif($required){
                    [PSCustomObject]@{ Name = "$required"; Exact = ''; Minimum = ''; Maximum = ''; External = $false }
                }
            }
            foreach($external in @($manifest.PrivateData.PSData.ExternalModuleDependencies) | Where-Object { $_ })
            {
                [PSCustomObject]@{ Name = "$external"; Exact = ''; Minimum = ''; Maximum = ''; External = $true }
            }
        }else{
            foreach($dependency in @($info.Dependencies) | Where-Object { $_.Name })
            {
                [PSCustomObject]@{ Name = "$($dependency.Name)"; Exact = ''; Minimum = ''; Maximum = ''; External = $false }
            }
        }
    )

    $rootModule = if("$($manifest.RootModule)" -like '*.psm1'){ Join-Path -Path $folder -ChildPath $manifest.RootModule }
        else{ (Get-ChildItem -LiteralPath $folder -File | Where-Object { $_.Name -ieq "$name.psm1" } | Select-Object -First 1).FullName }
    $sourceUri = ConvertTo-MFFeedUri -Uri $info.RepositorySourceLocation
    [PSCustomObject]@{
        Name = $name
        Version = $version
        Repository = "$($info.Repository)"
        SourceUri = $sourceUri
        RepositoryUri = if($sourceUri -in $psGalleryUri, $marUri){ $sourceUri }else{ '' }
        Psd1SHA256 = Get-MFFileHashOrEmpty -File $manifestFile.FullName
        Psm1SHA256 = Get-MFFileHashOrEmpty -File $rootModule
        ContentSHA256 = Get-MFContentHash -Folder $folder
        Needs = $needs
    }
}
$modules = @($modules)

function Find-MFNeededModule
{
    #The module in the folder that meets a need: the exact version asked for, or the newest one in the range, as Import-Module takes
    PARAM([object]$Need)
    $candidates = @($modules | Where-Object { $_.Name -eq $Need.Name })
    if(!$candidates){ return }
    $asVersion = { param([string]$Text) $parsed = $null; if([version]::TryParse(($Text -split '-')[0], [ref]$parsed)){ $parsed } }
    if($Need.Exact)
    {
        $exact = & $asVersion $Need.Exact
        return $candidates | Where-Object { (& $asVersion $_.Version) -eq $exact } | Select-Object -First 1
    }
    $minimum = if($Need.Minimum){ & $asVersion $Need.Minimum }
    $maximum = if($Need.Maximum){ & $asVersion ($Need.Maximum -replace '\*', '65535') }
    $candidates | Where-Object {
        $candidate = & $asVersion $_.Version
        (!$minimum -or $candidate -ge $minimum) -and (!$maximum -or $candidate -le $maximum)
    } | Sort-Object -Property @{ Expression = { & $asVersion $_.Version } } -Descending | Select-Object -First 1
}

$entries = [ordered]@{}
$missing = [ordered]@{}
#The modules that need each module, for the check of where an unlisted one came from
$neededBy = @{}
foreach($module in $modules | Sort-Object -Property Name, Version)
{
    $dependsOn = foreach($need in $module.Needs)
    {
        $found = Find-MFNeededModule -Need $need
        if($found)
        {
            $key = "$($found.Name)@$($found.Version)"
            if(!$neededBy[$key]){ $neededBy[$key] = [System.Collections.Generic.List[object]]::new() }
            $neededBy[$key].Add($module)
            $key
        }else{
            #Declared, not installed: listed with the version asked for, so the record still says it was needed
            $asked = if($need.Exact){ $need.Exact }elseif($need.Minimum){ $need.Minimum }else{ 'any' }
            $key = "$($need.Name)@$asked"
            if(!$missing.Contains($key))
            {
                $missing[$key] = [ordered]@{
                    Name = $need.Name; Version = $asked; Repository = ''; RepositoryUri = ''; Psd1SHA256 = ''; Psm1SHA256 = ''; ContentSHA256 = ''
                    DependsOn = @(); Direct = $need.Name -in $Direct; Installed = $false
                }
            }
            $key
        }
    }
    $entries["$($module.Name)@$($module.Version)"] = [ordered]@{
        Name = $module.Name
        Version = $module.Version
        Repository = $module.Repository
        RepositoryUri = $module.RepositoryUri
        Psd1SHA256 = $module.Psd1SHA256
        Psm1SHA256 = $module.Psm1SHA256
        ContentSHA256 = $module.ContentSHA256
        DependsOn = @($dependsOn | Sort-Object -Unique)
        Direct = $module.Name -in $Direct
        Installed = $true
    }
}
#A module the project names that isn't in the folder at all, such as an ExternalModuleDependencies entry
foreach($name in $Direct | Where-Object { $_ -and $_ -notin $modules.Name -and $_ -notin @($missing.Values.ForEach{ $_.Name }) })
{
    $missing["$name@any"] = [ordered]@{
        Name = $name; Version = 'any'; Repository = ''; RepositoryUri = ''; Psd1SHA256 = ''; Psm1SHA256 = ''; ContentSHA256 = ''
        DependsOn = @(); Direct = $true; Installed = $false
    }
}

$problems = [System.Collections.Generic.List[string]]::new()
if($Expected)
{
    foreach($module in $modules | Sort-Object -Property Name, Version)
    {
        $label = "$($module.Name) $($module.Version)"
        $expectedName = $Expected.Keys | Where-Object { $_ -eq $module.Name } | Select-Object -First 1
        if($expectedName)
        {
            $want = $Expected[$expectedName]
            #An entry that names no repository is left to wherever PSResourceGet found it
            if(!$want.Repository){ continue }
            if(!$module.Repository)
            {
                $problems.Add("$label has no record of where it came from, so it can't be checked against $($want.Repository), the repository it should come from")
            }elseif($module.Repository -ne $want.Repository){
                $problems.Add("$label came from $($module.Repository), not $($want.Repository), the repository it should come from")
            }elseif($want.Uri -and $module.SourceUri -ne (ConvertTo-MFFeedUri -Uri $want.Uri)){
                $problems.Add("$label came from a repository called $($want.Repository) that isn't at the address expected for it")
            }
            continue
        }
        #Not listed, so it arrived as a dependency, and PSResourceGet looks for those only where the module that needs them came from
        $parents = @($neededBy["$($module.Name)@$($module.Version)"])
        if(!$parents)
        {
            $problems.Add("$label is there, but the project doesn't list it and nothing there needs it")
        }elseif(!($parents | Where-Object { $_.Repository -eq $module.Repository -and $_.SourceUri -eq $module.SourceUri })){
            $problems.Add("$label came from $(if($module.Repository){ $module.Repository }else{ 'an unknown repository' }), not from the repository of $(($parents.Name | Sort-Object -Unique) -join ', '), which needs it")
        }
    }
}

$result = [PSCustomObject][ordered]@{
    Entries = @(@($entries.Values) + @($missing.Values) | ForEach-Object { [PSCustomObject]$_ })
    Problems = @($problems)
}
if($FailOnProblem -and $problems.Count)
{
    throw "$($problems.Count) module$(if($problems.Count -ne 1){ 's' }) didn't come from where the project says:`n - $($problems -join "`n - ")"
}
$result
