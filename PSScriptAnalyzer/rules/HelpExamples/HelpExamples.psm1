function Measure-MFHelpExample
{
    <#
        .SYNOPSIS
            Public functions should include at least one .EXAMPLE in their comment-based help.

        .DESCRIPTION
            The docs site is generated from comment-based help, and an example is the first thing most
            people look for. Only functions in source/functions or source/public are checked, as those are the ones exported.
    #>
    [CmdletBinding()]
    [OutputType([Microsoft.Windows.PowerShell.ScriptAnalyzer.Generic.DiagnosticRecord[]])]
    PARAM(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [System.Management.Automation.Language.ScriptBlockAst]$ScriptBlockAst
    )
    process{
        #Called for every script block in a file. Only the file's top level is checked, so nothing is reported twice
        if($null -ne $ScriptBlockAst.Parent){ return }
        #The exported functions, in source/functions or source/public. Matched from source, so a project stored under a folder named functions isn't read as all public
        if($ScriptBlockAst.Extent.File -notmatch '[\\/]source[\\/](functions|public)[\\/]'){ return }

        $functions = $ScriptBlockAst.FindAll({ $args[0] -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $false)
        foreach($function in $functions)
        {
            $help = $function.GetHelpContent()
            if(!$help -or !$help.Examples -or $help.Examples.Count -lt 1)
            {
                [Microsoft.Windows.PowerShell.ScriptAnalyzer.Generic.DiagnosticRecord]@{
                    Message  = "Function '$($function.Name)' has no .EXAMPLE in its comment-based help"
                    Extent   = $function.Extent
                    RuleName = 'Measure-MFHelpExample'
                    Severity = 'Warning'
                }
            }
        }
    }
}
function Measure-MFHelpExampleParameter
{
    <#
        .SYNOPSIS
            A help example should only use parameters its function has.

        .DESCRIPTION
            An example that names a parameter that was renamed or removed misleads people, and AI assistants, who copy it.
            Each .EXAMPLE is read as PowerShell, and each call to a function defined in the same file is checked against
            that function's parameters, their aliases, and the common parameters. A shortened name is fine if it's the start
            of a parameter's name. Functions with a dynamicparam block are left alone, as their parameters aren't known
            until they run. Every function under source is checked, as a wrong example misleads wherever it is.
    #>
    [CmdletBinding()]
    [OutputType([Microsoft.Windows.PowerShell.ScriptAnalyzer.Generic.DiagnosticRecord[]])]
    PARAM(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [System.Management.Automation.Language.ScriptBlockAst]$ScriptBlockAst
    )
    begin{
        $common = @('Verbose','Debug','ErrorAction','WarningAction','InformationAction','ProgressAction','ErrorVariable','WarningVariable','InformationVariable','OutVariable','OutBuffer','PipelineVariable','WhatIf','Confirm')
    }
    process{
        #Called for every script block in a file. Only the file's top level is checked, so nothing is reported twice
        if($null -ne $ScriptBlockAst.Parent){ return }
        if($ScriptBlockAst.Extent.File -notmatch '[\\/]source[\\/]'){ return }

        $functions = @($ScriptBlockAst.FindAll({ $args[0] -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true))
        #Each function's parameter names and aliases, by its name, for the examples to be checked against
        $known = @{}
        foreach($function in $functions)
        {
            if($function.Body.DynamicParamBlock){ continue }
            $parameters = if($function.Body.ParamBlock){ $function.Body.ParamBlock.Parameters }else{ $function.Parameters }
            $names = [System.Collections.Generic.List[string]]::new()
            foreach($parameter in @($parameters | Where-Object { $_ }))
            {
                $names.Add($parameter.Name.VariablePath.UserPath)
                foreach($attribute in @($parameter.Attributes | Where-Object { $_.TypeName.Name -eq 'Alias' }))
                {
                    foreach($alias in $attribute.PositionalArguments){ $names.Add("$($alias.SafeGetValue())") }
                }
            }
            $known[$function.Name] = $names
        }
        if($known.Count -lt 1){ return }

        foreach($function in $functions)
        {
            $help = $function.GetHelpContent()
            if(!$help -or !$help.Examples){ continue }
            $exampleNumber = 0
            foreach($example in $help.Examples)
            {
                $exampleNumber++
                #A prompt such as PS C:\> before the code isn't part of it
                $code = ($example -split '\r?\n' | ForEach-Object { $_ -replace '^\s*PS [^>]*>\s?', '' }) -join "`n"
                $exampleAst = [System.Management.Automation.Language.Parser]::ParseInput($code, [ref]$null, [ref]$null)
                $commands = $exampleAst.FindAll({ $args[0] -is [System.Management.Automation.Language.CommandAst] }, $true)
                foreach($command in $commands)
                {
                    $commandName = "$($command.GetCommandName())" -replace '^.*\\', ''
                    if(!$commandName -or !$known.ContainsKey($commandName)){ continue }
                    $names = @($known[$commandName]) + $common
                    foreach($used in @($command.CommandElements | Where-Object { $_ -is [System.Management.Automation.Language.CommandParameterAst] }))
                    {
                        $given = $used.ParameterName
                        if(@($names | Where-Object { $_.StartsWith($given, [StringComparison]::OrdinalIgnoreCase) }).Count -gt 0){ continue }
                        [Microsoft.Windows.PowerShell.ScriptAnalyzer.Generic.DiagnosticRecord]@{
                            Message  = "Example $exampleNumber of '$($function.Name)' uses -$given, which $commandName doesn't have"
                            Extent   = $function.Extent
                            RuleName = 'Measure-MFHelpExampleParameter'
                            Severity = 'Warning'
                        }
                    }
                }
            }
        }
    }
}
function Get-MFHelpParameterInfo
{
    #Each function's parameters, with their aliases, whether they're hidden, and whether a comment above gives their help
    [CmdletBinding()]
    PARAM([Parameter(Mandatory)][System.Management.Automation.Language.ScriptBlockAst]$ScriptBlockAst)
    $tokens = $null
    $parseErrors = $null
    if($ScriptBlockAst.Extent.File -and (Test-Path -LiteralPath $ScriptBlockAst.Extent.File))
    {
        $null = [System.Management.Automation.Language.Parser]::ParseFile($ScriptBlockAst.Extent.File, [ref]$tokens, [ref]$parseErrors)
    }else{
        $null = [System.Management.Automation.Language.Parser]::ParseInput($ScriptBlockAst.Extent.Text, [ref]$tokens, [ref]$parseErrors)
    }
    $comments = @($tokens.Where{ $_.Kind -eq [System.Management.Automation.Language.TokenKind]::Comment })

    foreach($function in $ScriptBlockAst.FindAll({ $args[0] -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true))
    {
        if($function.Body.DynamicParamBlock){ continue }
        $parameters = @(if($function.Body.ParamBlock){ $function.Body.ParamBlock.Parameters }else{ $function.Parameters })
        #PowerShell takes a comment as a parameter's help when it's after the previous parameter, or the param block's
        #start, and before the parameter or between its attributes. A comment after the last parameter is that one's
        $parameters = @($parameters | Where-Object { $_ })
        $after = if($function.Body.ParamBlock){ $function.Body.ParamBlock.Extent.StartOffset }else{ $function.Extent.StartOffset }
        $list = for($index = 0; $index -lt $parameters.Count; $index++)
        {
            $parameter = $parameters[$index]
            $last = $index -eq $parameters.Count - 1 -and $parameter.Parent -is [System.Management.Automation.Language.ParamBlockAst]
            $end = if($last){ $parameter.Parent.Extent.EndOffset }else{ $parameter.Extent.EndOffset }
            $commented = @($comments | Where-Object { $_.Extent.StartOffset -ge $after -and $_.Extent.EndOffset -le $end }).Count -gt 0
            $after = $parameter.Extent.EndOffset
            $aliases = foreach($attribute in @($parameter.Attributes | Where-Object { $_.TypeName.Name -eq 'Alias' }))
            {
                foreach($alias in $attribute.PositionalArguments){ "$($alias.SafeGetValue())" }
            }
            $hidden = @($parameter.Attributes | Where-Object {
                $_.TypeName.Name -eq 'Parameter' -and @($_.NamedArguments | Where-Object { $_.ArgumentName -eq 'DontShow' -and "$($_.Argument)" -ne '$false' }).Count -gt 0
            }).Count -gt 0
            [PSCustomObject]@{ Name = $parameter.Name.VariablePath.UserPath; Aliases = @($aliases); Hidden = $hidden; Commented = $commented }
        }
        [PSCustomObject]@{ Function = $function; Parameters = @($list); Help = $function.GetHelpContent() }
    }
}
function Measure-MFHelpParameterUnknown
{
    <#
        .SYNOPSIS
            A .PARAMETER entry should name a parameter its function has.

        .DESCRIPTION
            Help for a parameter that was renamed or removed is never shown by Get-Help, and tells anyone reading the
            source, people and AI assistants alike, about a parameter that isn't there. Every function under source is
            checked. Functions with a dynamicparam block are left alone, as their parameters aren't known until they run.
    #>
    [CmdletBinding()]
    [OutputType([Microsoft.Windows.PowerShell.ScriptAnalyzer.Generic.DiagnosticRecord[]])]
    PARAM(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [System.Management.Automation.Language.ScriptBlockAst]$ScriptBlockAst
    )
    process{
        if($null -ne $ScriptBlockAst.Parent){ return }
        if($ScriptBlockAst.Extent.File -notmatch '[\\/]source[\\/]'){ return }
        foreach($info in (Get-MFHelpParameterInfo -ScriptBlockAst $ScriptBlockAst))
        {
            if(!$info.Help -or !$info.Help.Parameters){ continue }
            foreach($documented in $info.Help.Parameters.Keys)
            {
                if(@($info.Parameters | Where-Object { $_.Name -eq $documented }).Count -gt 0){ continue }
                #PowerShell gives the entries' names in capitals, so the message uses the name as the help writes it
                $written = [regex]::Match($ScriptBlockAst.Extent.Text, "(?im)^\s*\.PARAMETER\s+($([regex]::Escape($documented)))\b")
                if($written.Success){ $documented = $written.Groups[1].Value }
                $aliasOf = @($info.Parameters | Where-Object { $_.Aliases -contains $documented })[0]
                $advice = if($aliasOf){ "-$documented is an alias of -$($aliasOf.Name), and Get-Help only shows an entry by the parameter's name, so rename the entry" }else{ 'Rename it to the parameter it describes, or remove it' }
                [Microsoft.Windows.PowerShell.ScriptAnalyzer.Generic.DiagnosticRecord]@{
                    Message  = "The help of '$($info.Function.Name)' has a .PARAMETER entry for $documented, which it doesn't have. $advice"
                    Extent   = $info.Function.Extent
                    RuleName = 'Measure-MFHelpParameterUnknown'
                    Severity = 'Warning'
                }
            }
        }
    }
}
function Measure-MFHelpParameterMissing
{
    <#
        .SYNOPSIS
            Each parameter of a public function should have help.

        .DESCRIPTION
            Get-Help and the docs site show each parameter's help, and a parameter with none is a guess for anyone
            calling it. Help can be a .PARAMETER entry, or a comment just above the parameter in the param block, which
            PowerShell reads the same way. Only functions in source/functions or source/public are checked, as those
            are the ones exported. Parameters marked DontShow, and functions with a dynamicparam block, are left alone.
    #>
    [CmdletBinding()]
    [OutputType([Microsoft.Windows.PowerShell.ScriptAnalyzer.Generic.DiagnosticRecord[]])]
    PARAM(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [System.Management.Automation.Language.ScriptBlockAst]$ScriptBlockAst
    )
    process{
        if($null -ne $ScriptBlockAst.Parent){ return }
        if($ScriptBlockAst.Extent.File -notmatch '[\\/]source[\\/](functions|public)[\\/]'){ return }
        foreach($info in (Get-MFHelpParameterInfo -ScriptBlockAst $ScriptBlockAst))
        {
            #Nested functions aren't exported, so only the file's own functions are checked
            if($info.Function.Parent.Parent -ne $ScriptBlockAst){ continue }
            $documented = if($info.Help -and $info.Help.Parameters){ @($info.Help.Parameters.Keys) }else{ @() }
            foreach($parameter in $info.Parameters)
            {
                if($parameter.Hidden -or $parameter.Commented -or $documented -contains $parameter.Name){ continue }
                [Microsoft.Windows.PowerShell.ScriptAnalyzer.Generic.DiagnosticRecord]@{
                    Message  = "Parameter -$($parameter.Name) of '$($info.Function.Name)' has no help. Add a comment just above it in the param block, or a .PARAMETER entry, saying what it's for"
                    Extent   = $info.Function.Extent
                    RuleName = 'Measure-MFHelpParameterMissing'
                    Severity = 'Warning'
                }
            }
        }
    }
}
Export-ModuleMember -Function Measure-*
