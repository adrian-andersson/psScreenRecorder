<#
    .SYNOPSIS
        Checks a ModuleForge project across its files: what the build leaves out, what has no test, private functions
        nothing calls, commands it calls that nothing provides, and tests many times longer than their code.

    .DESCRIPTION
        Checks a PSScriptAnalyzer rule can't make, as a rule sees one script block at a time. Each check reports what it
        finds, for a person to decide on. Nothing here fails a build.

          LeftOut     files in the folders the build reads (functions, public, private, classes, enums and
                      validationClasses) that the build leaves out without a warning, and why: not a .ps1 file, a
                      .skip.ps1 or .test.ps1 name, or listed in that folder's .mfignore. *.Tests.ps1 files are tests, as
                      expected, so they're not listed
          Untested    built files with no <Name>.Tests.ps1 anywhere in source or tests. Coverage then shows how well the
                      ones with tests are covered
          Uncalled    private functions that no other built file calls as a command. One whose name appears elsewhere,
                      but not as a command, such as in a string, may be called by a name built at runtime, so it says so
          Undefined   commands the built files call that nothing provides: not a function or alias the project defines,
                      not part of PowerShell or a module the system ships, not a program on the PATH, and not exported
                      by a module in RequiredModules or BuildDependencies.psd1. Code brought in from elsewhere often calls
                      a helper that stayed behind, which otherwise only shows when it runs. A dependency whose exports
                      can't be read, as it isn't installed here or exports everything, is named as where it may come
                      from. A command whose name is built at runtime, such as & "Get-$Kind", can't be checked, so it's
                      listed as unknown. What PowerShell and the system provide is read on the machine running this, so
                      a Windows-only command is found on Windows and not elsewhere
          TestSize    tests many times longer than the code they test: 5 times its code lines or more, and at least 50.
                      Only a hint, as a long test can be right, such as one with many cases, so it reports Hints, never
                      Findings. A test far longer than its function often re-states the code, or tests mocks or
                      PowerShell itself. Code lines leave out blank lines and comments, help included

        Reads only, and needs nothing but PowerShell, so CI can run it without ModuleForge.

    .EXAMPLE
        .\scripts\Invoke-MFModuleAudit.ps1

        Runs every check, and returns each with its findings.

    .EXAMPLE
        (.\scripts\Invoke-MFModuleAudit.ps1 -Check Uncalled).Checks.Findings

        Lists the private functions nothing calls, with why each is listed.

    .OUTPUTS
        [PSCustomObject] - ProjectPath, and Checks: each check's Name, Status (Clean or Findings, or Hints for TestSize)
        and Findings, each with its Path from the project root, Name and Reason

    .NOTES
        Author: Adrian Andersson
#>
[CmdletBinding()]
[OutputType([PSCustomObject])]
PARAM(
    #Root path of the project. Walks up from this script's directory to moduleForgeConfig.xml by default
    [Parameter()]
    [string]$ProjectPath,
    #The checks to run. Every one by default
    [Parameter()]
    [ValidateSet('LeftOut', 'Untested', 'Uncalled', 'Undefined', 'TestSize')]
    [string[]]$Check = @('LeftOut', 'Untested', 'Uncalled', 'Undefined', 'TestSize')
)

if(!$ProjectPath)
{
    $ProjectPath = $PSScriptRoot
    while($ProjectPath -and !(Test-Path -LiteralPath (Join-Path -Path $ProjectPath -ChildPath 'moduleForgeConfig.xml')))
    {
        $ProjectPath = Split-Path -Path $ProjectPath -Parent
    }
    if(!$ProjectPath){ throw "Unable to find moduleForgeConfig.xml above $PSScriptRoot. Give the project with -ProjectPath" }
}
$ProjectPath = (Resolve-Path -LiteralPath $ProjectPath -ErrorAction Stop).ProviderPath
Write-Verbose "Auditing $ProjectPath"
$source = Join-Path -Path $ProjectPath -ChildPath 'source'
$relative = { param([string]$Path) [IO.Path]::GetRelativePath($ProjectPath, $Path).Replace('\', '/') }
$newFinding = { param([string]$Path, [string]$Name, [string]$Reason) [PSCustomObject][ordered]@{ Path = $Path; Name = $Name; Reason = $Reason } }

#The folders the build reads code from, and the files it reads, as its Get-MFFolderItems does: each folder's own
#.mfignore, matched against file names in lower case, and the build's own files, which aren't code
$codeFolders = 'enums', 'validationClasses', 'classes', 'functions', 'public', 'private'
$buildFiles = '.gitignore', '.mfignore', '.btorderend', '.btorderstart', '.btignore'
$built = [Collections.Generic.List[psobject]]::new()
$leftOut = [Collections.Generic.List[psobject]]::new()
$sourceFolders = if(Test-Path -LiteralPath $source){ @(Get-ChildItem -LiteralPath $source -Directory) }else{ @() }
foreach($folderName in $codeFolders)
{
    #Case-insensitive, so it finds the folder the build finds on every platform
    $folder = $sourceFolders.Where({ $_.Name -ieq $folderName }, 'First')[0]
    if(!$folder){ continue }
    $ignoreFile = Join-Path -Path $folder.FullName -ChildPath '.mfignore'
    $ignored = if(Test-Path -LiteralPath $ignoreFile){ @((Get-Content -LiteralPath $ignoreFile).Where({ $_.Length -gt 1 }).ForEach({ $_.ToLower() })) }else{ @() }
    foreach($file in Get-ChildItem -LiteralPath $folder.FullName -Recurse -File)
    {
        $name = $file.Name.ToLower()
        if($name -in $buildFiles -or $name -like '*.tests.ps1'){ continue }
        $reason = if($file.Extension -ine '.ps1'){ 'Not a .ps1 file, so the build leaves it out' }
                  elseif($name -like '*.test.ps1'){ 'A .test.ps1 name, which the build leaves out as a test. Pester runs only .Tests.ps1 files, so it doesn''t run it either' }
                  elseif($name -like '*.skip.ps1'){ 'A .skip.ps1 name, which the build leaves out' }
                  elseif($name -in $ignored){ "Listed in $(& $relative $ignoreFile)" }
        if($reason){ $leftOut.Add((& $newFinding (& $relative $file.FullName) $file.Name $reason)) }
        else{ $built.Add([PSCustomObject]@{ File = $file; Folder = $folderName }) }
    }
}
Write-Verbose "$($built.Count) files built, $($leftOut.Count) left out"

#Every built file's syntax, the commands it calls and its text, read once for the checks that need them
$cache = @{}
$readBuilt = {
    if(!$cache.ContainsKey('Read'))
    {
        $cache.Read = @(foreach($item in $built)
        {
            $tokens = $errors = $null
            $ast = [Management.Automation.Language.Parser]::ParseFile($item.File.FullName, [ref]$tokens, [ref]$errors)
            $calls = @($ast.FindAll({ $args[0] -is [Management.Automation.Language.CommandAst] }, $true))
            $commands = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
            foreach($command in $calls)
            {
                $commandName = $command.GetCommandName()
                if($commandName){ $null = $commands.Add($commandName) }
            }
            [PSCustomObject]@{ Item = $item; Ast = $ast; Calls = $calls; Commands = $commands; Text = $ast.Extent.Text }
        })
    }
    $cache.Read
}

#Each test file by the name it tests. A test anywhere in source or tests counts, as projects keep them beside the code or
#in tests. The first found wins when two share a name
$findTests = {
    if(!$cache.ContainsKey('Tests'))
    {
        $tests = [Collections.Generic.Dictionary[string,string]]::new([StringComparer]::OrdinalIgnoreCase)
        foreach($folder in $source, (Join-Path -Path $ProjectPath -ChildPath 'tests'))
        {
            if(!(Test-Path -LiteralPath $folder)){ continue }
            foreach($test in Get-ChildItem -LiteralPath $folder -Recurse -File -Filter '*.Tests.ps1')
            {
                $testedName = $test.Name -ireplace '\.tests\.ps1$'
                if(!$tests.ContainsKey($testedName)){ $tests[$testedName] = $test.FullName }
            }
        }
        $cache.Tests = $tests
    }
    $cache.Tests
}
#Lines holding code: any token but a comment, so blank lines, comments and help don't count
$codeLines = {
    param([string]$Path)
    $tokens = $errors = $null
    $null = [Management.Automation.Language.Parser]::ParseFile($Path, [ref]$tokens, [ref]$errors)
    $lines = [Collections.Generic.HashSet[int]]::new()
    foreach($token in $tokens)
    {
        if($token.Kind -in 'Comment', 'NewLine', 'LineContinuation', 'EndOfInput'){ continue }
        for($line = $token.Extent.StartLineNumber; $line -le $token.Extent.EndLineNumber; $line++){ $null = $lines.Add($line) }
    }
    $lines.Count
}
#A test this many times its code's lines, and at least this long, is listed as a hint. Measured on 2026-12-21 over
#ModuleForge, Test.Private, DemoTime23 and PSDnsClient: most tests are 1 to 3 times their code, and three are over 5
$testSizeRatio = 5
$testSizeLines = 50

$checks = foreach($name in $Check)
{
    $findings = switch($name)
    {
        'LeftOut' { $leftOut.ToArray() }
        'Untested' {
            $tests = & $findTests
            foreach($item in $built)
            {
                if(!$tests.ContainsKey($item.File.BaseName))
                {
                    & $newFinding (& $relative $item.File.FullName) $item.File.BaseName "No $($item.File.BaseName).Tests.ps1 in source or tests"
                }
            }
        }
        'TestSize' {
            $tests = & $findTests
            foreach($item in $built)
            {
                $testPath = $null
                if(!$tests.TryGetValue($item.File.BaseName, [ref]$testPath)){ continue }
                $testLines = & $codeLines $testPath
                if($testLines -lt $testSizeLines){ continue }
                $sourceLines = [Math]::Max((& $codeLines $item.File.FullName), 1)
                $ratio = [Math]::Round($testLines / $sourceLines, 1)
                if($ratio -lt $testSizeRatio){ continue }
                & $newFinding (& $relative $testPath) $item.File.BaseName "$testLines code lines, $ratio times the $sourceLines in $(& $relative $item.File.FullName). Only a hint, as a long test can be right, such as one with many cases. Check it tests what a caller relies on, rather than re-stating the code, or testing mocks or PowerShell itself"
            }
        }
        'Uncalled' {
            #A private function counts as called when another file calls it as a command, including from a class method
            #or an argument completer
            $read = & $readBuilt
            foreach($file in $read.Where({ $_.Item.Folder -eq 'private' }))
            {
                #Only the file's own functions, not those nested inside them
                foreach($function in $file.Ast.FindAll({ $args[0] -is [Management.Automation.Language.FunctionDefinitionAst] }, $false))
                {
                    $others = $read.Where({ $_ -ne $file })
                    if($others.Where({ $_.Commands.Contains($function.Name) }, 'First')){ continue }
                    $named = @($others.Where({ $_.Text.IndexOf($function.Name, [StringComparison]::OrdinalIgnoreCase) -ge 0 }))
                    $reason = if($named)
                    {
                        $where = ($named | Select-Object -First 3 | ForEach-Object { & $relative $_.Item.File.FullName }) -join ', '
                        "Not called as a command, but named in $where, so it may be called by a name built at runtime"
                    }else{
                        'Nothing in the module calls it'
                    }
                    & $newFinding (& $relative $file.Item.File.FullName) $function.Name $reason
                }
            }
        }
        'Undefined' {
            $read = & $readBuilt
            #What the project defines: every function, nested ones included, and every alias, from [Alias()] on a
            #function or Set-Alias and New-Alias with a literal name
            $defined = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
            foreach($file in $read)
            {
                foreach($function in $file.Ast.FindAll({ $args[0] -is [Management.Automation.Language.FunctionDefinitionAst] }, $true))
                {
                    $null = $defined.Add(($function.Name -replace '^(global|script|local|private):', ''))
                }
                foreach($attribute in $file.Ast.FindAll({ $args[0] -is [Management.Automation.Language.AttributeAst] -and $args[0].TypeName.Name -match '^(System\.Management\.Automation\.)?Alias(Attribute)?$' -and $args[0].Parent -is [Management.Automation.Language.ParamBlockAst] }, $true))
                {
                    foreach($value in $attribute.PositionalArguments.FindAll({ $args[0] -is [Management.Automation.Language.StringConstantExpressionAst] }, $true)){ $null = $defined.Add($value.Value) }
                }
                foreach($call in $file.Calls.Where({ $_.GetCommandName() -in 'Set-Alias', 'New-Alias' }))
                {
                    $elements = @($call.CommandElements)
                    $named = for($i = 1; $i -lt $elements.Count - 1; $i++){ if($elements[$i] -is [Management.Automation.Language.CommandParameterAst] -and $elements[$i].ParameterName -eq 'Name'){ $elements[$i + 1] } }
                    $aliasName = if($named){ @($named)[0] }else{ $elements[1..($elements.Count - 1)].Where({ $_ -isnot [Management.Automation.Language.CommandParameterAst] }, 'First')[0] }
                    if($aliasName -is [Management.Automation.Language.StringConstantExpressionAst]){ $null = $defined.Add($aliasName.Value) }
                }
            }

            #The modules the project says it needs, and what each exports, from the newest copy installed here. One that
            #isn't installed, or whose exports can't be read, is named as where a command may come from
            $dependencyNames = [Collections.Generic.List[string]]::new()
            $configFile = Join-Path -Path $ProjectPath -ChildPath 'moduleForgeConfig.xml'
            try{
                $config = Import-Clixml -LiteralPath $configFile -ErrorAction Stop
                foreach($required in @($config.RequiredModules)){ if($required -is [string]){ $dependencyNames.Add($required) }elseif($required.ModuleName){ $dependencyNames.Add("$($required.ModuleName)") } }
            }catch{
                Write-Warning "Couldn't read RequiredModules from moduleForgeConfig.xml: $($_.Exception.Message)"
            }
            $dependencyFile = Join-Path -Path $ProjectPath -ChildPath 'BuildDependencies.psd1'
            if(Test-Path -LiteralPath $dependencyFile)
            {
                try{
                    foreach($key in (Import-PowerShellDataFile -LiteralPath $dependencyFile -ErrorAction Stop).Keys){ $dependencyNames.Add("$key") }
                }catch{
                    Write-Warning "Couldn't read BuildDependencies.psd1: $($_.Exception.Message)"
                }
            }
            $exported = [Collections.Generic.Dictionary[string,string]]::new([StringComparer]::OrdinalIgnoreCase)
            $unreadable = [Collections.Generic.List[string]]::new()
            foreach($dependency in @($dependencyNames | Where-Object { $_ } | Select-Object -Unique))
            {
                $module = Get-Module -ListAvailable -Name $dependency -ErrorAction SilentlyContinue | Sort-Object -Property Version -Descending | Select-Object -First 1
                if(!$module){ $unreadable.Add("$dependency, which isn't installed here"); continue }
                $commandNames = @($module.ExportedCommands.Keys)
                if(!$commandNames){ $unreadable.Add("$dependency, whose exports can't be read without importing it"); continue }
                foreach($commandName in $commandNames){ $exported[$commandName] = $module.Name }
            }

            #PowerShell's own modules, and those the system ships, such as Windows' own, count as provided
            $systemFolders = @($PSHOME) + @(if($env:windir){ Join-Path -Path $env:windir -ChildPath 'System32/WindowsPowerShell/v1.0/Modules' })
            $resolved = @{}
            $resolve = {
                param([string]$CommandName)
                if($resolved.ContainsKey($CommandName)){ return $resolved[$CommandName] }
                $found = Get-Command -Name $CommandName -ErrorAction SilentlyContinue | Select-Object -First 1
                if($found -is [Management.Automation.AliasInfo] -and $found.ResolvedCommand){ $found = $found.ResolvedCommand }
                $where = if(!$found){ $null }
                    elseif($found -is [Management.Automation.ApplicationInfo]){ 'System' }
                    elseif(!$found.Module -or $found.Source -like 'Microsoft.PowerShell.*'){ 'System' }
                    elseif($systemFolders.Where({ $found.Module.ModuleBase.StartsWith($_, [StringComparison]::OrdinalIgnoreCase) }, 'First')){ 'System' }
                    else{ $found.Module.Name }
                $resolved[$CommandName] = $where
                $where
            }

            $dependencyText = if($dependencyNames.Count){ "a module in RequiredModules or BuildDependencies.psd1 ($(@($dependencyNames | Select-Object -Unique) -join ', '))" }else{ 'a module in RequiredModules or BuildDependencies.psd1, which list none' }
            foreach($file in $read)
            {
                $path = & $relative $file.Item.File.FullName
                $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
                foreach($call in $file.Calls)
                {
                    $commandName = $call.GetCommandName()
                    $line = $call.Extent.StartLineNumber
                    if(!$commandName)
                    {
                        #& "Get-$Kind": a name built at runtime. A variable or a script block is left alone, as most are
                        #a script block the code holds rather than a command's name
                        $first = $call.CommandElements[0]
                        if($call.InvocationOperator -ne 'Unknown' -and $first -is [Management.Automation.Language.ExpandableStringExpressionAst] -and $seen.Add($first.Extent.Text))
                        {
                            & $newFinding $path $first.Extent.Text "Called at line $line by a name built at runtime, so it can't be checked. Make sure each name it can build is a command the module has"
                        }
                        continue
                    }
                    #A path to a script or program is the caller's to check, not a command's name
                    if($commandName -match '[/]|^\.|^[A-Za-z]:|^\\\\'){ continue }
                    #Module\Command names its module, which makes no difference to whether the command exists
                    $bare = $commandName -replace '^[^\\]+\\(?=[^\\]+$)', ''
                    if($defined.Contains($bare) -or $exported.ContainsKey($bare) -or !$seen.Add($bare)){ continue }
                    $where = & $resolve $bare
                    if($where -eq 'System'){ continue }
                    $reason = if($where)
                    {
                        "Called at line $line, and found in $where, which isn't in RequiredModules or BuildDependencies.psd1, so it may be missing where the module runs. Add $where to RequiredModules if the module needs it"
                    }elseif($bare -notmatch '-'){
                        #Not Verb-Noun, so most likely a program, such as one only some platforms have
                        "Called at line $line, but there's no program by that name on this machine's PATH, and the project doesn't define it. If it's a program the module needs, say so in its help, and check which platforms have it"
                    }else{
                        $text = "Called at line $line, but nothing provides it: the project doesn't define it, and it isn't part of PowerShell, a program on the PATH, or exported by $dependencyText"
                        if($unreadable.Count){ $text += ". It may come from $($unreadable -join '; ')" }
                        "$text. Code brought in from elsewhere often calls a helper that stayed behind"
                    }
                    & $newFinding $path $bare $reason
                }
            }
        }
    }
    $findings = @($findings)
    Write-Verbose "${name}: $($findings.Count) findings"
    [PSCustomObject][ordered]@{
        Name     = $name
        Status   = $(if(!$findings.Count){ 'Clean' }elseif($name -eq 'TestSize'){ 'Hints' }else{ 'Findings' })
        Findings = $findings
    }
}

[PSCustomObject][ordered]@{
    ProjectPath = $ProjectPath
    Checks      = @($checks)
}
