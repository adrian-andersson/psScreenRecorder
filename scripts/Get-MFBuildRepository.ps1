<#
    .SYNOPSIS
        Read a ModuleForge project's repository policy and feeds, and check its dependencies against them.

    .DESCRIPTION
        Reads BuildRepositories.psd1 and BuildDependencies.psd1 from the project root, as data, and says which
        repositories a build may take modules from, where each dependency comes from, and anything that breaks
        the rules. It reads files only: nothing is registered, installed or looked up.

        BuildRepositories.psd1 holds the repository policy and any feeds beyond PSGallery and MAR:

            @{
                Policy = 'Default'
                Feeds  = @(
                    @{ Name = 'Community'; Uri = 'https://feeds.example.org/powershell/v3/index.json' }
                    @{ Name = 'Vetted'; Uri = 'https://registry.example.org'; Type = 'ContainerRegistry'; Priority = 20 }
                )
            }

        A project without the file has the Default policy and no feeds of its own.

        The policies:
          - Default     everything may come from PSGallery, MAR or a feed
          - SemiStrict  the build tools may come from PSGallery, so a hosted runner builds with no setup.
                        Everything else comes from MAR or a feed the file declares
          - Strict      nothing comes from PSGallery. The build tools come from a feed the file declares, or
                        are already on the runner

        The build tools are ModuleForge, Pester, PSScriptAnalyzer, Microsoft.PowerShell.PlatyPS,
        Microsoft.PowerShell.SecretManagement and Microsoft.PowerShell.PSResourceGet.

        A feed has:
          - Name      the repository name BuildDependencies.psd1 refers to. PSGallery and MAR are taken
          - Uri       where it is. HTTPS, with no user name, password, query string or fragment
          - Type      NuGet, the default, or ContainerRegistry
          - Priority  a whole number from 0 to 100, where lower wins. 30 by default, ahead of MAR, 40, and
                      PSGallery, 50. Every dependency names its repository, so this only decides a lookup
                      that names none

        This version reads feeds that need no sign-in. A feed with a Credential is reported as a problem.

        Each of these is a problem, named in Problems:
          - a key the file or a feed doesn't have, so a misspelt one is never silently ignored
          - a feed with no name, a name used twice, or the name PSGallery or MAR
          - a feed whose Uri isn't plain HTTPS, or is PSGallery's or MAR's under another name
          - under SemiStrict or Strict, a dependency that names no repository, one that isn't declared, or
            PSGallery for anything but a build tool, and under Strict for a build tool too

        Under Default, a dependency that names no repository is a warning, as PSResourceGet then looks in
        every registered repository, and one that names a repository the file doesn't declare is left to
        whatever registers it, such as a step in the workflow.

        Does not import or depend on ModuleForge. Safe to run in a clean CI environment.

    .EXAMPLE
        .\scripts\Get-MFBuildRepository.ps1

        The policy, the repositories a build may use, where each dependency comes from, and any problems.

    .EXAMPLE
        .\scripts\Get-MFBuildRepository.ps1 -FailOnProblem

        The same, and an error naming every problem when there is one, as a workflow step uses it.

    .OUTPUTS
        [PSCustomObject] - Policy, File, Feeds, Dependencies, Problems, Warnings and Valid

    .NOTES
        Author: Adrian Andersson
#>
[CmdletBinding()]
PARAM(
    #Root path of the project. Walks up from this script's directory to moduleForgeConfig.xml by default
    [Parameter()]
    [string]$ProjectPath,
    #Fail, naming every problem, when the files break a rule
    [Parameter()]
    [switch]$FailOnProblem,
    #Name of the repository file in the project root
    [Parameter(DontShow)]
    [string]$RepositoryFile = 'BuildRepositories.psd1',
    #Name of the dependency file in the project root
    [Parameter(DontShow)]
    [string]$DependencyFile = 'BuildDependencies.psd1'
)

#The two public feeds every policy knows. A feed counts as one of these by where it is, never by its name
$psGalleryUri = 'https://www.powershellgallery.com/api/v2'
$marUri = 'https://mcr.microsoft.com'
$psGalleryHosts = 'www.powershellgallery.com', 'powershellgallery.com'
$marHosts = @('mcr.microsoft.com')
$buildTools = 'ModuleForge', 'Pester', 'PSScriptAnalyzer', 'Microsoft.PowerShell.PlatyPS', 'Microsoft.PowerShell.SecretManagement', 'Microsoft.PowerShell.PSResourceGet'
$policies = 'Default', 'SemiStrict', 'Strict'
$feedKeys = 'Name', 'Uri', 'Type', 'Priority', 'Credential'
$defaultPriority = 30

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

$problems = [System.Collections.Generic.List[string]]::new()
$warnings = [System.Collections.Generic.List[string]]::new()

function Read-MFDataFile
{
    #A data file, so loading it can't run code. One that doesn't load is a problem, not a crash, so every problem is reported together
    PARAM([string]$FileName)
    $file = Get-ChildItem -LiteralPath $ProjectPath -File -ErrorAction SilentlyContinue | Where-Object { $_.Name -ieq $FileName } | Select-Object -First 1
    if(!$file){ return }
    try{
        $data = Import-PowerShellDataFile -LiteralPath $file.FullName -ErrorAction Stop
        [PSCustomObject]@{ Path = $file.FullName; Data = $data }
    }catch{
        $problems.Add("$FileName can't be read as a data file: $(("$($_.Exception.Message)" -split '\r?\n')[0])")
        [PSCustomObject]@{ Path = $file.FullName; Data = @{} }
    }
}

$repositories = Read-MFDataFile -FileName $RepositoryFile
$dependencies = Read-MFDataFile -FileName $DependencyFile

$policy = 'Default'
$declared = [System.Collections.Generic.List[object]]::new()
if($repositories)
{
    $data = $repositories.Data
    foreach($key in $data.Keys | Where-Object { $_ -notin 'Policy', 'Feeds' })
    {
        $problems.Add("$RepositoryFile has a key it doesn't read, '$key'. It reads Policy and Feeds")
    }
    if($data.ContainsKey('Policy'))
    {
        if($data.Policy -is [string] -and $data.Policy -in $policies)
        {
            #As the list spells it, whatever case the file used
            $policy = $policies | Where-Object { $_ -eq $data.Policy }
        }else{
            $problems.Add("Policy in $RepositoryFile is '$($data.Policy)'. It should be $($policies -join ', ' -replace ', (?=[^,]+$)', ' or ')")
            #The strictest, so a misspelt policy never reads as a looser one in what follows
            $policy = 'Strict'
        }
    }

    $position = 0
    #A file with no Feeds, or an empty one, declares none
    foreach($feed in @($data.Feeds | Where-Object { $null -ne $_ }))
    {
        $position++
        if($feed -isnot [System.Collections.IDictionary])
        {
            $problems.Add("Feed $position in $RepositoryFile isn't a hashtable, such as @{ Name = 'Community'; Uri = 'https://feeds.example.org/v3/index.json' }")
            continue
        }
        $label = if($feed.Name -is [string] -and $feed.Name){ "Feed '$($feed.Name)'" }else{ "Feed $position" }
        $usable = $true
        foreach($key in $feed.Keys | Where-Object { $_ -notin $feedKeys })
        {
            $problems.Add("$label in $RepositoryFile has a key it doesn't read, '$key'. A feed has $($feedKeys -join ', ')")
        }

        if($feed.Name -isnot [string] -or $feed.Name -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]*$')
        {
            $problems.Add("$label in $RepositoryFile needs a Name of letters, numbers, dots, dashes and underscores, as BuildDependencies.psd1 refers to it")
            $usable = $false
        }elseif($feed.Name -in 'PSGallery', 'MAR'){
            $problems.Add("$label in $RepositoryFile uses a name that is taken. PSGallery and MAR are always the public ones, so a feed of your own needs another name")
            $usable = $false
        }elseif($declared.Name -contains $feed.Name){
            $problems.Add("$label is in $RepositoryFile more than once")
            $usable = $false
        }

        #A URI with a token in it would be committed, and PSResourceGet records it in every module it installs
        $uri = $null
        $uriProblem = if($feed.Uri -isnot [string] -or ![uri]::TryCreate($feed.Uri, [System.UriKind]::Absolute, [ref]$uri)){ 'needs a Uri, such as https://feeds.example.org/v3/index.json' }
            elseif($uri.Scheme -ne 'https'){ "has a Uri that isn't HTTPS" }
            elseif($uri.UserInfo){ 'has a user name or password in its Uri' }
            elseif($uri.Query){ 'has a query string in its Uri' }
            elseif($uri.Fragment){ 'has a fragment in its Uri' }
            elseif($uri.Host -in $psGalleryHosts){ "has PSGallery's Uri. Name PSGallery in $DependencyFile instead, so the policy applies to it" }
            elseif($uri.Host -in $marHosts){ "has MAR's Uri. Name MAR in $DependencyFile instead" }
        if($uriProblem)
        {
            $problems.Add("$label in $RepositoryFile $uriProblem")
            $usable = $false
        }

        $type = 'NuGet'
        if($feed.ContainsKey('Type'))
        {
            if($feed.Type -is [string] -and $feed.Type -in 'NuGet', 'ContainerRegistry')
            {
                $type = 'NuGet', 'ContainerRegistry' | Where-Object { $_ -eq $feed.Type }
            }else{
                $problems.Add("$label in $RepositoryFile has the Type '$($feed.Type)'. It should be NuGet or ContainerRegistry")
                $usable = $false
            }
        }

        $priority = $defaultPriority
        if($feed.ContainsKey('Priority'))
        {
            if($feed.Priority -is [int] -and $feed.Priority -ge 0 -and $feed.Priority -le 100)
            {
                $priority = $feed.Priority
            }else{
                $problems.Add("$label in $RepositoryFile has the Priority '$($feed.Priority)'. It should be a whole number from 0 to 100, without quotes, where lower wins")
                $usable = $false
            }
        }

        if($feed.ContainsKey('Credential'))
        {
            $problems.Add("$label in $RepositoryFile has a Credential. This version reads only feeds that need no sign-in")
            $usable = $false
        }

        if($usable)
        {
            $declared.Add([PSCustomObject][ordered]@{
                Name = $feed.Name
                #Lowercase scheme and host, and no trailing slash, so the same feed always reads the same
                Uri = $uri.GetLeftPart([System.UriPartial]::Path).TrimEnd('/')
                Type = $type
                Priority = $priority
                Kind = 'Declared'
                UsedFor = 'Everything'
            })
        }
    }
}

$feeds = @(
    $declared
    [PSCustomObject][ordered]@{ Name = 'MAR'; Uri = $marUri; Type = 'ContainerRegistry'; Priority = 40; Kind = 'MAR'; UsedFor = 'Everything' }
    [PSCustomObject][ordered]@{
        Name = 'PSGallery'; Uri = $psGalleryUri; Type = 'NuGet'; Priority = 50; Kind = 'PSGallery'
        UsedFor = switch($policy){ 'Default' { 'Everything' } 'SemiStrict' { 'BuildTools' } 'Strict' { 'Nothing' } }
    }
) | Sort-Object -Property Priority, Name

$entries = @(
    if($dependencies)
    {
        foreach($name in $dependencies.Data.Keys | Sort-Object)
        {
            $entry = $dependencies.Data[$name]
            #A bare version is read as one, as Install-PSResource reads it
            if($entry -isnot [System.Collections.IDictionary]){ $entry = @{ version = $entry } }
            $repository = if($entry.repository -is [string] -and $entry.repository){ $entry.repository }
            $isTool = $name -in $buildTools
            $feed = if(!$repository){ 'Unnamed' }
                elseif($repository -eq 'PSGallery'){ 'PSGallery' }
                elseif($repository -eq 'MAR'){ 'MAR' }
                elseif($declared.Name -contains $repository){ 'Declared' }
                else{ 'Undeclared' }

            switch($feed)
            {
                'Unnamed' {
                    if($policy -eq 'Default')
                    {
                        $warnings.Add("$name in $DependencyFile names no repository, so PSResourceGet looks in every registered repository, in priority order. Add repository = 'PSGallery', or the one it should come from")
                    }else{
                        $problems.Add("$name in $DependencyFile names no repository. Under the $policy policy every entry names one: MAR, or a feed $RepositoryFile declares$(if($isTool -and $policy -eq 'SemiStrict'){ ', or PSGallery, as it is a build tool' })")
                    }
                }
                'Undeclared' {
                    if($policy -ne 'Default')
                    {
                        $problems.Add("$name in $DependencyFile comes from '$repository', which $RepositoryFile doesn't declare. Under the $policy policy a repository is MAR or a declared feed$(if($policy -eq 'SemiStrict'){ ', or PSGallery for a build tool' })")
                    }
                }
                'PSGallery' {
                    if($policy -eq 'Strict')
                    {
                        $problems.Add("$name in $DependencyFile comes from PSGallery. Under the Strict policy nothing does: name MAR or a declared feed$(if($isTool){ ', or leave it out when the runner already has it' })")
                    }elseif($policy -eq 'SemiStrict' -and !$isTool){
                        $problems.Add("$name in $DependencyFile comes from PSGallery. Under the SemiStrict policy only the build tools do: name MAR or a declared feed")
                    }
                }
            }

            [PSCustomObject][ordered]@{
                Name = $name
                Version = if($entry.version){ "$($entry.version)" }
                Prerelease = "$($entry.prerelease)" -eq 'true'
                Repository = $repository
                Feed = $feed
                SkipDependencyCheck = "$($entry.skipDependencyCheck)" -eq 'true'
                BuildTool = $isTool
            }
        }
    }
)

$result = [PSCustomObject][ordered]@{
    Policy = $policy
    #The file the policy and feeds came from. Empty when the project has none, which means Default and no feeds
    File = if($repositories){ $repositories.Path }
    Feeds = @($feeds)
    Dependencies = $entries
    Problems = @($problems)
    Warnings = @($warnings)
    Valid = $problems.Count -eq 0
}

if($FailOnProblem -and $problems.Count)
{
    throw "The project's repositories break $($problems.Count) rule$(if($problems.Count -ne 1){ 's' }):`n - $($problems -join "`n - ")"
}
$result
