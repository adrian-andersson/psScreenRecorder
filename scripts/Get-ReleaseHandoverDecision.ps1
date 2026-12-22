<#
    .SYNOPSIS
        Decides who asked for a release on a merged pull request, and whether each of them counts.

    .DESCRIPTION
        The decision part of the Release Handover workflow, kept apart from the GitHub API so it can be tested
        with any mix of people and signals. The workflow reads the pull request, its timeline, its comments and
        their reactions, and passes them in. This calls nothing itself, apart from -Permission.

        Two signals ask for a release, and both must come after the release comment for the pull request's last
        commit, so neither can be a decision about earlier code:
          - the release label on the pull request, from whoever added it last, as the timeline records, if they
            added it after that comment
          - a rocket reaction on that comment, if it came before the merge

        Every signal is checked, so one that doesn't count can't hide one that does. A signal counts when its
        person has write access or above. Any number of signals still means one release.

        On Azure DevOps, a rocket is a reply under the release comment, passed in as a rocket-reply reaction with its
        Text. It counts as a rocket when it holds nothing else but more rockets, other emoji, spaces, and ! . or ,
        Anything else, or an emoji that asks or says no, such as a question mark or a thumbs down, makes it unclear:
        it never counts, but is noted, as it may not be asking. A tag doesn't
        record who added it or when. So -LabelSource Completer puts the tag down to whoever completed the pull
        request, given in -CompletedBy, and -LabelSource Off doesn't count it at all, saying so. Either way, the tag
        needs a release comment for the last commit, which shows the tag was cleared when that commit arrived.

        Logins are what -Permission looks up. A signal can also carry a Name, such as an Azure DevOps display name
        for an identity id, which messages use instead, and Service, true for a service identity such as a build
        service, which never counts: a pull request can change the pipeline that runs as it.

    .EXAMPLE
        ./scripts/Get-ReleaseHandoverDecision.ps1 -PullRequest $pr -LabelEvents $events -Comments $comments -Permission { param($Login) 'write' }

        Decides for one pull request, treating everyone as having write access.

        #### OUTPUT
        An object with Release, Requested, Signals and Notes.

    .OUTPUTS
        [PSCustomObject] - Release (true when at least one signal counts), Asked (true when anyone asked, even too
        early or too late),
        Requested (who asked, grouped by person, for messages), Signals (each with Via, Login, Permission and
        Counted) and Notes (why anything was left out)
#>
[CmdletBinding()]
PARAM(
    #The merged pull request: Number, HeadSha, MergedAt and Labels, the label names it has now
    [Parameter(Mandatory)]
    [PSCustomObject]$PullRequest,
    #The pull request's labeled events, oldest first: Label, Login and CreatedAt, and optionally Name
    [Parameter()]
    [AllowEmptyCollection()]
    [PSCustomObject[]]$LabelEvents = @(),
    #The pull request's comments: Id, Author, Body, CreatedAt, and Reactions, each with Content, Login and CreatedAt, and
    #optionally Name. Content rocket-reply, an Azure DevOps reply, also has Text, which decides whether it's a rocket
    [Parameter()]
    [AllowEmptyCollection()]
    [PSCustomObject[]]$Comments = @(),
    #Given a login, returns its access to the repository: admin, write, read or none
    [Parameter(Mandatory)]
    [scriptblock]$Permission,
    #The label that asks for a release. Matched without regard to case, as GitHub matches label names
    [Parameter()]
    [string]$LabelName = 'release',
    #The account that posts the release comment. A comment from anyone else isn't the release comment, whatever it says
    [Parameter()]
    [string]$CommentAuthor = 'github-actions[bot]',
    #Who added the label: Timeline, from -LabelEvents, as GitHub records; Completer, put down to -CompletedBy, for an
    #Azure DevOps tag with allowAZDTagRelease set; or Off, where a label doesn't count, for one without it
    [Parameter()]
    [ValidateSet('Timeline','Completer','Off')]
    [string]$LabelSource = 'Timeline',
    #Whoever completed the pull request, for -LabelSource Completer: Login, and optionally Name
    [Parameter()]
    [PSCustomObject]$CompletedBy,
    #What the platform calls it, for messages: label on GitHub, tag on Azure DevOps
    [Parameter()]
    [ValidateSet('label','tag')]
    [string]$LabelKind = 'label'
)

$signals = [Collections.Generic.List[object]]::new()
$notes = [Collections.Generic.List[string]]::new()
#Someone asked, but too early or too late to count. Still worth saying so on the pull request
$askedOutOfTime = $false
$labelVia = "the $LabelName $LabelKind"
$rocketVia = "a $([char]::ConvertFromUtf32(0x1F680))"
#Who someone is, in messages: their Name when there is one, such as an Azure DevOps display name, otherwise their login
function Get-Who($Person){ if($Person.Name){ $Person.Name }elseif($Person.Login){ $Person.Login }else{ 'an unknown account' } }
#What a reaction is. An Azure DevOps reply is a rocket when, once its rockets, other emoji, spaces and ! . , are taken
#out, nothing is left. Emoji that ask or say no, such as a question mark, a cross, a thumbs down or a stop sign, make
#it unclear, as does any other text, as it may not be asking
function Get-ReactionKind($Reaction)
{
    if($Reaction.Content -ne 'rocket-reply'){ return $Reaction.Content }
    $text = "$($Reaction.Text)"
    if(!$text.Contains([char]::ConvertFromUtf32(0x1F680)) -and !$text.Contains(':rocket:')){ return 'none' }
    if($text -match '[\u2753\u2754\u2049\u274C]|\uD83D\uDC4E|\uD83D\uDED1|:(question|grey_question|x|thumbsdown|-1|stop_sign):'){ return 'rocket-unclear' }
    #Emoji outside the first plane are surrogate pairs here; variation selectors, joiners and keycaps hold emoji together
    $rest = $text -replace ':[a-z0-9_+-]+:', '' -replace '[\s!.,]', '' -replace '[\p{Cs}\p{So}\uFE0E\uFE0F\u200D\u20E3]', ''
    if($rest){ 'rocket-unclear' }else{ 'rocket' }
}

#The release comment for the pull request's last commit. The workflow replaces it on each new commit, so any other
#is for an earlier commit, and only this one shows a signal came after the last commit
$marker = '<!-- moduleforge:release-handover sha=([0-9a-f]{40}) -->'
$releaseComments = @($Comments | Where-Object { $_.Author -eq $CommentAuthor -and $_.Body -match $marker })
$comment = $releaseComments | Select-Object -Last 1
$current = $null
if($comment)
{
    $commentSha = [regex]::Match($comment.Body, $marker).Groups[1].Value
    if($commentSha -ne $PullRequest.HeadSha)
    {
        $notes.Add("The release comment is for $commentSha, not the pull request's last commit, $($PullRequest.HeadSha), so neither its reactions nor the $LabelKind count")
    }else{
        $current = $comment
    }
}

#A rocket on a release comment for an earlier commit, such as one Azure DevOps keeps, as it can't delete a thread.
#It doesn't count, but whoever gave it asked, so the pull request hears why nothing happened
foreach($earlier in @($releaseComments | Where-Object { $_ -ne $current }))
{
    $earlierSha = [regex]::Match($earlier.Body, $marker).Groups[1].Value
    foreach($reaction in @($earlier.Reactions | Where-Object { (Get-ReactionKind $_) -eq 'rocket' }))
    {
        $askedOutOfTime = $true
        $notes.Add("Not counted: $rocketVia from $(Get-Who $reaction), on the release comment for an earlier commit, $($earlierSha.Substring(0,7))")
    }
}

if(@($PullRequest.Labels) -contains $LabelName)
{
    if($LabelSource -eq 'Off')
    {
        $askedOutOfTime = $true
        $notes.Add("Not counted: $labelVia, as allowAZDTagRelease is off, and a $LabelKind doesn't say who added it. Reply with $rocketVia under the release comment instead, or turn it on with ``Update-MFProject -AllowAZDTagRelease `$true``, which puts the tag down to whoever completes the pull request")
    }else{
        #Whoever added it last, as the timeline records: a label removed and added again counts as the later. Or, for a
        #tag that records nobody, whoever completed the pull request, who vouches for it
        $added = if($LabelSource -eq 'Completer'){ $CompletedBy }else{ @($LabelEvents | Where-Object { $_.Label -ieq $LabelName }) | Select-Object -Last 1 }
        $who = Get-Who $added
        if(!$current)
        {
            $askedOutOfTime = $true
            $notes.Add("Not counted: $labelVia from $who, as there's no release comment for the last commit to show it came after it")
        }elseif($LabelSource -eq 'Timeline' -and $added -and [datetime]$added.CreatedAt -le [datetime]$current.CreatedAt){
            #The workflow removes the label when it posts the comment, so this only happens if removing it failed
            $askedOutOfTime = $true
            $notes.Add("Not counted: $labelVia from $who, added before the release comment for the last commit")
        }else{
            $signals.Add([PSCustomObject]@{ Via = $labelVia; Login = $added.Login; Name = $added.Name; Service = [bool]$added.Service })
        }
    }
}

if($current)
{
    foreach($reaction in @($current.Reactions | Where-Object { (Get-ReactionKind $_) -eq 'rocket' }))
    {
        if([datetime]$reaction.CreatedAt -gt [datetime]$PullRequest.MergedAt)
        {
            $askedOutOfTime = $true
            $notes.Add("Not counted: $rocketVia from $(Get-Who $reaction), added after the merge")
            continue
        }
        $signals.Add([PSCustomObject]@{ Via = $rocketVia; Login = $reaction.Login; Name = $reaction.Name; Service = [bool]$reaction.Service })
    }
    #An Azure DevOps reply with a rocket and other text, such as a question. It might not be asking, so it never counts,
    #but the pull request hears why, rather than that nobody replied
    foreach($reaction in @($current.Reactions | Where-Object { (Get-ReactionKind $_) -eq 'rocket-unclear' }))
    {
        $askedOutOfTime = $true
        $notes.Add("Not counted: a reply from $(Get-Who $reaction) with $rocketVia and other text, so it may not be asking for a release. Reply with $rocketVia alone")
    }
}

#Each person's access is looked up once, however many signals they gave
$access = @{}
foreach($signal in $signals)
{
    #A service identity, such as a build service, never counts, whatever its access: a pull request can change the pipeline
    #that runs as it, so counting it would let a pull request ask for its own release
    if($signal.Service){ $signal | Add-Member -NotePropertyName Permission -NotePropertyValue 'service'; $signal | Add-Member -NotePropertyName Counted -NotePropertyValue $false; continue }
    if(!$signal.Login){ $signal | Add-Member -NotePropertyName Permission -NotePropertyValue 'none'; $signal | Add-Member -NotePropertyName Counted -NotePropertyValue $false; continue }
    if(!$access.ContainsKey($signal.Login)){ $access[$signal.Login] = "$(& $Permission $signal.Login)".Trim() }
    #Anything but a known level, such as nothing or an error, is none, so a failed lookup never counts
    $level = if($access[$signal.Login] -in 'admin','maintain','write','triage','read'){ $access[$signal.Login].ToLower() }else{ 'none' }
    $signal | Add-Member -NotePropertyName Permission -NotePropertyValue $level
    #The permission API reports maintain as write, and triage as read, but a level above write counts either way
    $signal | Add-Member -NotePropertyName Counted -NotePropertyValue ($level -in 'admin','maintain','write')
}
foreach($signal in @($signals | Where-Object { !$_.Counted }))
{
    if($signal.Permission -eq 'service'){ $notes.Add("Not counted: $($signal.Via) from $(Get-Who $signal), a service identity, such as a build service, which never counts"); continue }
    $notes.Add("Not counted: $($signal.Via) from $(Get-Who $signal), who $(if($signal.Permission -eq 'none'){ 'doesn''t have write access' }else{ "has $($signal.Permission) access, not write" })")
}

#Grouped by person, in the order they first appear, such as: alice (the release label and a rocket emoji) and bob (a rocket emoji)
$counted = @($signals | Where-Object { $_.Counted })
$people = foreach($group in ($counted | Group-Object -Property Login | Sort-Object -Property { $counted.Login.IndexOf($_.Name) }))
{
    $ways = @($group.Group.Via | Select-Object -Unique)
    $joined = if($ways.Count -gt 1){ "$(($ways | Select-Object -SkipLast 1) -join ', ') and $($ways[-1])" }else{ $ways[0] }
    "$(Get-Who $group.Group[0]) ($joined)"
}
$people = @($people)
$requested = if($people.Count -gt 1){ "$(($people | Select-Object -SkipLast 1) -join ', ') and $($people[-1])" }elseif($people.Count){ $people[0] }else{ '' }

[PSCustomObject]@{
    Release   = [bool]$counted.Count
    Asked     = [bool]$signals.Count -or $askedOutOfTime
    Requested = $requested
    Signals   = @($signals)
    Notes     = @($notes)
}
