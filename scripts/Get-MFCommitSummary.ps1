<#
    .SYNOPSIS
        Summarise a branch's commits as the release notes will read them, for a pull request comment.

    .DESCRIPTION
        Reads the commits since the branch left -Base, and sorts each one the way ModuleForge's changelog does:
          - a ! after the prefix, or a BREAKING CHANGE: line in the body, is a breaking change, whatever its prefix
          - a prefix the project lists, such as feat: or fix:, goes under its heading
          - a prefix the project knows but leaves out, such as chore:, is left out on purpose
          - a skip-changelog: true line in the body leaves the commit out on purpose
          - no prefix, or a prefix the project doesn't know, leaves the commit out, which may be a mistake, so it's named to check

        The report has a table of how many commits went each way, names the commits to check, names the Release
        choice and the version a release made now would get, and previews its release notes. The Release choice counts
        everything since the last stable, as Get-MFNextRelease does, not only the branch: a series already under way
        carries on with Next Prerelease. It reads the version tags, so CI needs them fetched.

        Standalone, so CI can run it without installing ModuleForge. It reads the project's changeLogTypes from
        moduleForgeConfig.xml, and keeps its own copy of ModuleForge's default prefixes, from Get-MFChangeLogPrefix.
        Merge commits are left out, and a squash's ' (#12)' or 'Merged PR 12:' is read past, as the changelog does.

        Advisory only. It never throws for what it finds, only when git or the project can't be read.

    .EXAMPLE
        .\scripts\Get-MFCommitSummary.ps1 -Base origin/main

        Summarise the commits on this branch since it left main.

    .EXAMPLE
        (.\scripts\Get-MFCommitSummary.ps1 -Base origin/main).Report

        Show the same markdown report CI posts to a pull request.

    .OUTPUTS
        [PSCustomObject] - Commits, Counts, LeftOut, Release (major, minor, patch or none, for this branch alone),
        NextRelease (Choice, Version, PromoteVersion, Latest and LastStable) and Report (markdown)

    .NOTES
        Author: Adrian Andersson
#>
[CmdletBinding()]
PARAM(
    #The branch the pull request goes into, such as origin/main. The commits counted are those since HEAD left it
    [Parameter(Mandatory)]
    [string]$Base,
    #Root path of the project. Walks up from this script's directory to moduleForgeConfig.xml by default
    [Parameter()]
    [string]$ProjectPath,
    #Where to save the markdown report. Nothing is saved if this is omitted
    [Parameter()]
    [string]$ReportPath,
    #Most commits named in each list of the report
    [Parameter()]
    [ValidateRange(1,100)]
    [int]$Top = 20
)

if(!$ProjectPath)
{
    #Walk up from this script's directory to find moduleForgeConfig.xml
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
$ProjectPath = (Resolve-Path -LiteralPath $ProjectPath -ErrorAction Stop).Path
Write-Verbose "Project root: $ProjectPath"

#ModuleForge's default prefixes, as Get-MFChangeLogPrefix has them. A test checks the two agree
$prefixes = [ordered]@{
    feat     = @{ Heading = 'New Features'; Included = $true }
    fix      = @{ Heading = 'Bug Fixes'; Included = $true }
    perf     = @{ Heading = 'Performance Improvements'; Included = $true }
    refactor = @{ Heading = 'Code Rewrite/Refactor'; Included = $true }
    docs     = @{ Heading = 'Documentation Changes'; Included = $true }
    chore    = @{ Heading = 'Chores'; Included = $false }
    ci       = @{ Heading = 'CI and Pipeline Changes'; Included = $false }
    test     = @{ Heading = 'Testing'; Included = $false }
}

#The project's changes to the defaults: prefix = $true, $false or a heading. Anything else is skipped, as Get-MFChangeLogPrefix does
$configFile = Get-ChildItem -LiteralPath $ProjectPath -File | Where-Object { $_.Name -ieq 'moduleForgeConfig.xml' } | Select-Object -First 1
$change = if($configFile){ (Import-Clixml -LiteralPath $configFile.FullName).changeLogTypes }
if($change -is [hashtable])
{
    foreach($key in @($change.Keys | Sort-Object))
    {
        $prefix = "$key"
        $value = $change[$key]
        if($prefix -cnotmatch '^[a-z][a-z0-9-]*$'){ continue }
        if($value -is [bool])
        {
            if($prefixes.Contains($prefix)){ $prefixes[$prefix].Included = $value }
        }elseif($value -is [string] -and $value.Trim()){
            $prefixes[$prefix] = @{ Heading = $value.Trim(); Included = $true }
        }
    }
}

#Git writes UTF-8. Read it as UTF-8, so names and messages outside ASCII come through intact on every platform
$previousEncoding = [Console]::OutputEncoding
try
{
    [Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false)
    Push-Location -LiteralPath $ProjectPath
    $mergeBase = "$(git merge-base HEAD $Base 2>$null)".Trim()
    if(!$mergeBase)
    {
        throw "Couldn't find where this branch left $Base. Is it fetched, with the full history, such as fetch-depth: 0?"
    }
    $log = (@(git log "$mergeBase..HEAD" --no-merges --format=%h%x1f%s%x1f%b%x1e) -join "`n")

    #The version tags, as Build and Release reads them: semantic versions exactly, from semver.org, with an optional leading v
    $semverTag = '^v?(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)(-(0|[1-9]\d*|\d*[a-zA-Z-][0-9a-zA-Z-]*)(\.(0|[1-9]\d*|\d*[a-zA-Z-][0-9a-zA-Z-]*))*)?(\+[0-9a-zA-Z-]+(\.[0-9a-zA-Z-]+)*)?\z'
    $tags = @(@(git tag --list 2>$null) | Where-Object { "$_" -cmatch $semverTag } | ForEach-Object { [PSCustomObject]@{ Tag = "$_"; Version = [semver]("$_" -replace '^v','') } } | Sort-Object -Property Version -Descending)
    $stableTag = $tags.Where({ !$_.Version.PreReleaseLabel }, 'First')[0]
    #What a release made now would hold: this branch, and everything merged into the base since the last stable,
    #prereleased or not, as Get-MFNextRelease counts it. The branch is checked out at its own head, not the merge
    $seriesRange = @('HEAD', $Base) + @(if($stableTag){ "^$($stableTag.Tag)" })
    $seriesLog = (@(git log @seriesRange --no-merges --format=%h%x1f%s%x1f%b%x1e) -join "`n")
}
finally
{
    Pop-Location
    [Console]::OutputEncoding = $previousEncoding
}

$subjectPattern = '^(?<type>[A-Za-z]+)(?:\((?<scope>[^()]*)\))?(?<breaking>!)?\s*:\s*(?<message>\S.*?)\s*$'
#Reads git log records the way the changelog does. Used for the branch's commits, and for everything a release now would hold
$readCommits = { param([string]$Log)
foreach($record in ($Log -split [char]0x1e))
{
    $record = $record.Trim("`r","`n")
    if(!$record){ continue }
    $shortHash, $subject, $body = $record -split [char]0x1f, 3
    #A squash's own marker, as the changelog reads past it
    if($subject -match '^Merged PR \d+:\s*(?<rest>.*)$'){ $subject = $Matches.rest }
    elseif($subject -match '^(?<rest>.*\S)\s+\(#\d+\)$'){ $subject = $Matches.rest }

    $item = [ordered]@{ ShortHash = $shortHash; Subject = $subject; Prefix = $null; Scope = $null; Message = $null; Outcome = $null; Heading = $null }
    if("$body" -match '(?im)^skip-changelog:\s*true\s*$')
    {
        $item.Outcome = 'Skipped'
    }elseif($subject -notmatch $subjectPattern){
        $item.Outcome = 'NoPrefix'
    }else{
        $item.Prefix = $Matches.type.ToLowerInvariant()
        $item.Scope = "$($Matches.scope)".Trim()
        $item.Message = $Matches.message
        if($Matches.breaking -or "$body" -match '(?m)^BREAKING[ -]CHANGE:\s*\S'){
            $item.Outcome = 'Breaking'
            $item.Heading = 'Breaking Changes'
        }elseif(!$prefixes.Contains($item.Prefix)){
            $item.Outcome = 'UnknownPrefix'
        }elseif($prefixes[$item.Prefix].Included){
            $item.Outcome = 'Listed'
            $item.Heading = $prefixes[$item.Prefix].Heading
        }else{
            $item.Outcome = 'LeftOut'
        }
    }
    [PSCustomObject]$item
}
}
$commits = @(& $readCommits $log)
$seriesCommits = @(& $readCommits $seriesLog)

#Commit text was written in the pull request, so it can't add HTML, break a table or mention anyone
$escape = {
    param([string]$Text, [switch]$Cell)
    $Text = $Text -replace '<','&lt;' -replace '>','&gt;' -replace '@',"@$([char]0x200B)"
    if($Cell){ $Text = $Text -replace '\\','\\' -replace '\|','\|' -replace '`',"'" }
    $Text
}
$plural = { param([int]$Count, [string]$Word) "$Count $Word$(if($Count -ne 1){ 's' })" }

$mistakes = @($commits.Where({ $_.Outcome -in 'NoPrefix','UnknownPrefix' }))
$breaking = @($commits.Where({ $_.Outcome -eq 'Breaking' })).Count
$features = @($commits.Where({ $_.Outcome -ne 'Breaking' -and $_.Prefix -eq 'feat' -and $_.Outcome -ne 'Skipped' })).Count
$inNotes = $breaking + @($commits.Where({ $_.Outcome -eq 'Listed' })).Count
$onPurpose = @($commits.Where({ $_.Outcome -in 'LeftOut','Skipped' })).Count
#A branch with nothing for the release notes, and nothing to check, needs no release of its own
$release = if(!$commits -or (!$inNotes -and !$mistakes -and !$features)){ 'none' }elseif($breaking){ 'major' }elseif($features){ 'minor' }else{ 'patch' }

#One row per prefix used, in the order changelog sections come, then the commits that aren't under a prefix
$rows = [Collections.Generic.List[string]]::new()
if($breaking){ $rows.Add("| ⚠️ Breaking changes | $breaking | Yes, at the top |") }
foreach($prefix in $prefixes.Keys)
{
    $count = @($commits.Where({ $_.Prefix -eq $prefix -and $_.Outcome -in 'Listed','LeftOut' })).Count
    if(!$count){ continue }
    $listed = if($prefixes[$prefix].Included){ "Yes, under $(& $escape $prefixes[$prefix].Heading -Cell)" }else{ 'No, on purpose' }
    $rows.Add("| ``$prefix`` | $count | $listed |")
}
$unknown = @($commits.Where({ $_.Outcome -eq 'UnknownPrefix' })).Count
$noPrefix = @($commits.Where({ $_.Outcome -eq 'NoPrefix' })).Count
$skipped = @($commits.Where({ $_.Outcome -eq 'Skipped' })).Count
if($unknown){ $rows.Add("| ⚠️ A prefix this project doesn't know | $unknown | No, check it |") }
if($noPrefix){ $rows.Add("| ⚠️ No prefix | $noPrefix | No, check it |") }
if($skipped){ $rows.Add("| ``skip-changelog: true`` | $skipped | No, on purpose |") }

$status = if(!$commits){
    "✅ **No commits** since this branch left ``$(& $escape $Base -Cell)``"
}elseif($mistakes){
    "⚠️ **$(& $plural $mistakes.Count 'commit') of $($commits.Count) would be left out of the release notes, with no prefix this project knows**"
}else{
    $where = if(!$onPurpose){ if($commits.Count -eq 1){ 'in the release notes' }else{ 'each in the release notes' } }
        elseif(!$inNotes){ 'left out of the release notes on purpose' }
        else{ "$inNotes in the release notes, $onPurpose left out on purpose" }
    "✅ **$(& $plural $commits.Count 'commit')**, $where"
}
#Commits with no prefix it knows can't be counted, so the release line says so, rather than claim more than it can tell
$known = $commits.Count - $mistakes.Count
$uncounted = if($mistakes){ ". Not counted: $(& $plural $mistakes.Count 'commit') with no prefix this project knows, so check $(if($mistakes.Count -eq 1){ 'it' }else{ 'them' }) before choosing the release" }
#The Release choice and version a release made now would get, as Build and Release and Get-MFNextRelease work them out.
#It counts everything since the last stable, not only this branch, so a series already under way carries on with
#Next Prerelease, rather than a New Prerelease Series that would skip a version. A test keeps it in step with Get-MFNextRelease
$latestTag = $tags[0]
$seriesCounted = @($seriesCommits.Where({ $_.Outcome -ne 'Skipped' }))
$needs = if($seriesCounted.Where({ $_.Outcome -eq 'Breaking' })){ 'major' }elseif($seriesCounted.Where({ $_.Prefix -eq 'feat' })){ 'minor' }else{ $null }
$seriesStarted = $latestTag -and $latestTag.Version.PreReleaseLabel
$seriesLevel = if(!$seriesStarted){ $null }
    elseif(!$stableTag -or $latestTag.Version.Major -gt $stableTag.Version.Major){ 'major' }
    elseif($latestTag.Version.Minor -gt $stableTag.Version.Minor){ 'minor' }
    else{ 'patch' }
$rank = @{ patch = 0; minor = 1; major = 2 }
#Next Prerelease: the next number of a series under way, keeping its label, or a patch series from a stable, as Get-MFNextSemver does
$nextPrerelease = { param([semver]$From)
    $core = "$($From.Major).$($From.Minor).$($From.Patch)"
    if($From.PreReleaseLabel -match '^(?<label>.+)v(?<counter>\d+)$'){ "$core-$($Matches.label)v$('{0:d3}' -f ([int]$Matches.counter + 1))" }
    elseif($From.PreReleaseLabel){ "$core-prev001" }
    else{ "$($From.Major).$($From.Minor).$($From.Patch + 1)-prev001" }
}
$nextChoice = $null
$nextVersion = $null
$promoteVersion = $null
if(!$latestTag)
{
    #The first release starts at the startVersion in moduleForgeConfig.xml, as Build and Release does
    $startVersion = if($configFile){ "$((Import-Clixml -LiteralPath $configFile.FullName).startVersion)" }
    $startVersion = if(!$startVersion){ '1.0.0' }elseif($startVersion -match '^[0-9]+$'){ "$startVersion.0.0" }else{ $startVersion }
    $nextChoice = 'Next Prerelease'
    $nextVersion = "$startVersion-prev001"
}elseif($needs -and (!$seriesStarted -or $rank[$seriesLevel] -lt $rank[$needs])){
    $nextChoice = "New Prerelease Series: $needs"
    $from = $latestTag.Version
    $nextVersion = if($needs -eq 'major'){ "$($from.Major + 1).0.0-prev001" }else{ "$($from.Major).$($from.Minor + 1).0-prev001" }
}else{
    $nextChoice = 'Next Prerelease'
    $nextVersion = & $nextPrerelease $latestTag.Version
    if($seriesStarted){ $promoteVersion = "$($latestTag.Version.Major).$($latestTag.Version.Minor).$($latestTag.Version.Patch)" }
}

#Breaking changes and features merged into the base since the last stable that aren't in this branch, as they count too
$branchHashes = [Collections.Generic.HashSet[string]]::new([string[]]@($commits.ShortHash))
$others = @($seriesCounted.Where({ !$branchHashes.Contains($_.ShortHash) }))
$otherBreaking = @($others.Where({ $_.Outcome -eq 'Breaking' })).Count
$otherFeatures = @($others.Where({ $_.Outcome -ne 'Breaking' -and $_.Prefix -eq 'feat' })).Count
$sinceStable = if($stableTag){ "since $(& $escape $stableTag.Tag)" }else{ 'so far' }
$branchWhat = if($breaking){ "$(& $plural $breaking 'breaking change') in this branch" }elseif($features){ "$(& $plural $features 'new feature') in this branch" }elseif($release -eq 'none'){ 'Nothing in this branch reaches the release notes' }else{ 'No new features or breaking changes in this branch' }
$branchWhat = $branchWhat.Substring(0,1).ToUpper() + $branchWhat.Substring(1)
$alsoMerged = if($otherBreaking){ ", and $(& $plural $otherBreaking 'breaking change') already merged $sinceStable" }elseif($otherFeatures){ ", and $(& $plural $otherFeatures 'new feature') already merged $sinceStable" }
#Three lines: why, the choice, and the version it makes from the latest. Two trailing spaces break the line in
#GitHub's and Azure DevOps' markdown alike, where a bare newline doesn't in every renderer
$seriesName = if($latestTag){ "v$($latestTag.Version.Major).$($latestTag.Version.Minor).$($latestTag.Version.Patch)" }
$changeName = if($needs -eq 'major'){ 'a breaking change' }else{ 'a new feature' }
$why = if(!$latestTag){
    "$branchWhat. There's no version tag yet, so this is the first release. _If the project has released before, its tags weren't fetched_"
}elseif($nextChoice -like 'New Prerelease Series*' -and $seriesStarted){
    "$branchWhat$alsoMerged. The $seriesName series is a $seriesLevel series, so it shouldn't take $changeName"
}elseif($nextChoice -like 'New Prerelease Series*'){
    "$branchWhat$alsoMerged"
}elseif($seriesStarted -and !$stableTag){
    "$branchWhat$alsoMerged. The $seriesName series is the first, as there's no stable release yet"
}elseif($seriesStarted -and $needs){
    "$branchWhat$alsoMerged. The $seriesName series is already a $seriesLevel series, which covers that"
}elseif($seriesStarted){
    "$branchWhat$alsoMerged. The $seriesName series is under way"
}else{
    "$branchWhat. The latest release, $(& $escape $latestTag.Tag), is stable, so this starts a patch series"
}
$fromTag = if($latestTag){ & $escape $latestTag.Tag }else{ 'no release yet' }
#Promote to Stable stops if any commit has landed since the prerelease it promotes, and merging this branch adds one, so it
#always comes after a Next Prerelease with this branch in it, never instead of one
$recommend = if($promoteVersion){ "**$nextChoice**, then **Promote to Stable** once it's tested and nothing else is coming for the series" }else{ "**$nextChoice**" }
$impact = "$fromTag → v$nextVersion$(if($promoteVersion){ ", then → v$promoteVersion when promoted" })"
#How: the option to pick, word for word, from the project's own Build and Release file, as a project can change them.
#The platform running this first, as a project can have both. Without one, the choice's name
$releaseFiles = @(
    @{ Folder = '.github/workflows'; Name = 'buildandrelease.yml' }
    @{ Folder = '.azuredevops/pipelines'; Name = 'buildandrelease.yml' }
)
if($env:TF_BUILD){ [array]::Reverse($releaseFiles) }
$releaseOptions = foreach($releaseFile in $releaseFiles)
{
    $folder = Join-Path $ProjectPath $releaseFile.Folder
    $file = if(Test-Path -LiteralPath $folder){ Get-ChildItem -LiteralPath $folder -File | Where-Object { $_.Name -ieq $releaseFile.Name } | Select-Object -First 1 }
    if(!$file){ continue }
    #Options are '-' list items in single quotes, '' for a quote. Commented ones start with #, so don't match
    $options = @(Get-Content -LiteralPath $file.FullName | ForEach-Object { if($_ -match "^\s*-\s*'(?<option>(?:[^']|'')+)'\s*$"){ $Matches.option.Replace("''", "'") } })
    if($options.Where({ $_ -like 'Next Prerelease*' })){ $options; break }
}
$optionFor = { param([string]$Choice)
    $option = @($releaseOptions).Where({ $_ -eq $Choice -or $_.StartsWith("$Choice (") }, 'First')
    #A code span shows <, > and @ as they are, so only a backtick needs changing
    if($option){ "``$($option[0].Replace('``', "'"))``" }else{ "**$Choice**" }
}
#Two runs, in order, as a numbered list. The blank line starts the list in every renderer
$how = if($promoteVersion){
    "run Build and Release:`n`n1. $(& $optionFor $nextChoice): a prerelease with this branch in it`n2. $(& $optionFor 'Promote to Stable'): once that's tested and nothing else is coming for the series"
}else{
    "run Build and Release, and choose $(& $optionFor $nextChoice)"
}
#A branch with nothing for the release notes still says what the next release needs, as a chore can be what's merged before it
if($release -eq 'none'){ $recommend = "nothing for this branch. The next release needs $recommend" }
$releaseLine = if(!$commits){ $null }
elseif($mistakes -and !$known){
    "**Situation:** none of the commits has a prefix this project knows$uncounted  `n**Recommend:** nothing yet: check the commits listed below first"
}else{
    "**Situation:** $why$uncounted  `n**Recommend:** $recommend  `n**Impact if followed:** $impact  `n**How:** $how"
}

#The release notes as the changelog lays them out: breaking changes, then each heading, commits with no scope first, then each scope
$notes = [Collections.Generic.List[string]]::new()
$sections = @('Breaking Changes') + @($prefixes.Keys | Where-Object { $prefixes[$_].Included } | ForEach-Object { $prefixes[$_].Heading })
foreach($heading in ($sections | Select-Object -Unique))
{
    $inSection = @($commits.Where({ $_.Heading -eq $heading }))
    if(!$inSection){ continue }
    $notes.Add('')
    $notes.Add("#### $(& $escape $heading)")
    $notes.Add('')
    $inSection.Where({ !$_.Scope }).ForEach({ $notes.Add("- $(& $escape $_.Message)") })
    foreach($scopeGroup in ($inSection.Where({ $_.Scope }) | Group-Object -Property { $_.Scope.ToLowerInvariant() } | Sort-Object -Property Name))
    {
        $notes.Add("- $(& $escape $scopeGroup.Group[0].Scope)")
        $scopeGroup.Group.ForEach({ $notes.Add("  - $(& $escape $_.Message)") })
    }
}

$report = [Collections.Generic.List[string]]::new()
$report.Add('### 📝 Commit Summary')
$report.Add('')
$report.Add($status)
if($commits)
{
    $report.Add('')
    $report.Add('| Commits | Count | In the release notes |')
    $report.Add('|-|-|-|')
    foreach($row in $rows){ $report.Add($row) }
    $report.Add('')
    $report.Add($releaseLine)
    #The same, for a workflow or an agent to read, without parsing the sentence
    if($releaseLine -like '*Impact if followed*'){ $report.Add("<!-- moduleforge:next-release choice=`"$nextChoice`" version=`"$nextVersion`" -->") }
}
if($mistakes)
{
    $report.Add('')
    $report.Add('#### ⚠️ Not in the release notes: check these')
    $report.Add('')
    $report.Add('| Commit | Subject |')
    $report.Add('|-|-|')
    $mistakes | Select-Object -First $Top | ForEach-Object { $report.Add("| $(& $escape $_.ShortHash -Cell) | $(& $escape $_.Subject -Cell) |") }
    if($mistakes.Count -gt $Top){ $report.Add(''); $report.Add("_And $($mistakes.Count - $Top) more._") }
    $report.Add('')
    $report.Add("_If one belongs in the release notes, reword it with a prefix this project knows, such as ``feat:`` or ``fix:``. ``Get-MFGitPrefixHelp`` lists them. If it's meant to be left out, ``chore:`` or a ``skip-changelog: true`` line says so._")
}
if($notes.Count)
{
    $report.Add('')
    $report.Add('<details><summary>📄 Release notes preview</summary>')
    foreach($line in $notes){ $report.Add($line) }
    $report.Add('')
    $report.Add('</details>')
}
$report.Add('')
$report.Add('_Advisory only. Merge with a merge commit, not a squash, so each commit reaches the release notes as it reads here._')
$reportText = ($report -join "`n") + "`n"

if($ReportPath)
{
    $reportText | Out-File -FilePath $ReportPath -Encoding utf8
}

[PSCustomObject]@{
    Commits = $commits.Count
    Counts  = [PSCustomObject]@{
        Breaking      = $breaking
        Listed        = @($commits.Where({ $_.Outcome -eq 'Listed' })).Count
        LeftOut       = @($commits.Where({ $_.Outcome -eq 'LeftOut' })).Count
        Skipped       = $skipped
        NoPrefix      = $noPrefix
        UnknownPrefix = $unknown
    }
    LeftOut = @($mistakes | ForEach-Object { "$($_.ShortHash) $($_.Subject)" })
    Release = $release
    #The Release choice and version a release made now would get, counting everything since the last stable
    NextRelease = [PSCustomObject]@{
        Choice         = $nextChoice
        Version        = $nextVersion
        PromoteVersion = $promoteVersion
        Latest         = $latestTag.Tag
        LastStable     = $stableTag.Tag
    }
    Report  = $reportText
}
