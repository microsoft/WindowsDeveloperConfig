#Requires -Version 7.4
<#
.SYNOPSIS
    Generates catalog/windows-dev-config.catalog.json: the presets, settings, packages, and workloads that the signed
    Windows Dev Config scripts at this commit apply.

.DESCRIPTION
    Reads the signed release tree (windows-dev-config/ and Workloads/), which is what
    `bootstrap.ps1 -Ref <commit>` runs. The output never names its own commit: URLs carry a {commit}
    placeholder, so the catalog committed at any SHA describes the scripts at that SHA.

    NOTHING IS EXECUTED. A small interpreter walks the PowerShell AST and understands only data:
      - literals: strings, numbers, $true/$false/$null, arrays, hashtables, [byte[]] casts;
      - variables assigned from literals (resolved lazily, so unrelated assignments are never read);
      - `switch` and `if` used as values (for example a workload's MinimumOSVersion or the per-architecture
        VC++ package id). They become alternatives whose `when` maps the condition through a fixed table of
        machine facts (architecture, edition) or is the default; the condition never runs, and one with no
        mapping fails generation;
      - the -Action logic the scripts use: `if ($Action -eq 'Partial') { ... }`, `$x = @($x | Where-Object { ... })`,
        `+`/`+=` on lists, `($phases | Where-Object { ... }).Title = '...'`, `foreach` over known lists, and the
        New-DevConfigStep / New-DevConfigRegistryStep calls that build step lists (read as records, not called).
    Anything else fails generation (fail closed) instead of being guessed. Workloads/_common/ai-catalog.psd1 is a
    data file, read with Import-PowerShellDataFile.

    The result is validated against catalog/catalog.schema.json before it is written, along with a
    <catalog>.sha256 file (sha256sum format) for integrity checks. With -Check, nothing is written: the command
    fails if the committed catalog or its .sha256 differs from a fresh generation.

.PARAMETER RepoRoot
    Repository root to read. Defaults to the root of this checkout.

.PARAMETER OutFile
    Catalog to write (or compare with -Check). Defaults to catalog/windows-dev-config.catalog.json under RepoRoot.
    The checksum goes to OutFile + '.sha256'.

.PARAMETER SchemaPath
    JSON schema to validate against. Defaults to catalog/catalog.schema.json next to this script's repository.

.PARAMETER Check
    Regenerate in memory and fail if OutFile is missing, invalid, or out of date.

.EXAMPLE
    pwsh -NoProfile -File .\src\tools\generate-catalog.ps1

.EXAMPLE
    pwsh -NoProfile -File .\src\tools\generate-catalog.ps1 -Check
#>
using namespace System.Management.Automation.Language
[CmdletBinding()]
param(
    [string] $RepoRoot = (Join-Path $PSScriptRoot '..\..'),
    [string] $OutFile,
    [string] $SchemaPath = (Join-Path $PSScriptRoot '..\..\catalog\catalog.schema.json'),
    [switch] $Check
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$RepoRoot = (Resolve-Path -LiteralPath $RepoRoot).Path
if (-not $OutFile) { $OutFile = Join-Path $RepoRoot 'catalog\windows-dev-config.catalog.json' }
$SchemaPath = (Resolve-Path -LiteralPath $SchemaPath).Path

$SchemaVersion = 1
$Repo = 'microsoft/WindowsDeveloperConfig'
$CommitPlaceholder = '{commit}'
$EngineDir = 'windows-dev-config'
$WorkloadsDir = 'Workloads'
$Generator = 'src/tools/generate-catalog.ps1'
$Unparsed = [System.Collections.Generic.List[string]]::new()
$MissingDisplayNames = [System.Collections.Generic.List[string]]::new()

# ---------------------------------------------------------------- source access (read-only)

function Get-SourceText([string] $Path) {
    $full = Join-Path $RepoRoot $Path
    if (-not (Test-Path -LiteralPath $full -PathType Leaf)) { throw "$Path doesn't exist under $RepoRoot." }
    return [IO.File]::ReadAllText($full).Replace("`r`n", "`n")
}
function Test-SourcePath([string] $Path) { Test-Path -LiteralPath (Join-Path $RepoRoot $Path) -PathType Leaf }
function Get-SourceUrl([string] $Path, [int] $From = 0, [int] $To = 0) {
    $url = "https://github.com/$Repo/blob/$CommitPlaceholder/$Path"
    if ($From -gt 0) { $url += if ($To -gt $From) { "#L$From-L$To" } else { "#L$From" } }
    return $url
}

$ParsedFiles = @{}
function Get-SourceAst([string] $Path) {
    if (-not $ParsedFiles.ContainsKey($Path)) {
        $tokens = $null; $errors = $null
        $ast = [Parser]::ParseInput((Get-SourceText $Path), [ref]$tokens, [ref]$errors)
        if ($errors) { throw "$Path doesn't parse: $($errors[0].Message)" }
        $ParsedFiles[$Path] = $ast
    }
    return $ParsedFiles[$Path]
}

# ---------------------------------------------------------------- the data interpreter

# A value that depends on something we refuse to evaluate (a registry read, the CPU architecture).
class Alternatives {
    [object[]] $Values
    [string[]] $When
    [object[]] $Condition
}

# A scope: lazily-resolved variable definitions (ASTs), concrete values, and a parent scope.
function New-Scope($Parent, [string] $File) {
    [pscustomobject]@{ Parent = $Parent; File = $File; Defs = @{}; Values = @{} }
}

function Get-VarName([VariableExpressionAst] $v) {
    $n = $v.VariablePath.UserPath
    if ($n -match '^(?i)script:') { $n = $n.Substring(7) }
    return $n.ToLowerInvariant()
}

# Records every top-level `$x = <expr>` in a statement list as a lazy definition.
function Add-Definitions($Scope, $Statements) {
    foreach ($s in $Statements) {
        if ($s -is [AssignmentStatementAst] -and $s.Left -is [VariableExpressionAst] -and $s.Operator -eq [TokenKind]::Equals) {
            $Scope.Defs[(Get-VarName $s.Left)] = $s.Right
        }
    }
}

function Find-Variable($Scope, [string] $Name) {
    for ($sc = $Scope; $sc; $sc = $sc.Parent) {
        if ($sc.Values.ContainsKey($Name)) { return [pscustomobject]@{ Found = $true; Value = $sc.Values[$Name] } }
        if ($sc.Defs.ContainsKey($Name)) {
            $value = Get-Value $sc.Defs[$Name] $sc
            $sc.Values[$Name] = $value
            return [pscustomobject]@{ Found = $true; Value = $value }
        }
    }
    return [pscustomobject]@{ Found = $false; Value = $null }
}

function Add-Unparsed($Ast, $Scope, [string] $Why) {
    $line = ($Ast.Extent.Text -split "`n")[0].Trim()
    if ($line.Length -gt 90) { $line = $line.Substring(0, 90) + '...' }
    $Unparsed.Add("$($Scope.File):$($Ast.Extent.StartLineNumber): $Why ($line)")
}

class Unknown { [string] $Text; [string] $At }
function New-Unknown($Ast, $Scope) { [Unknown]@{ Text = $Ast.Extent.Text; At = "$($Scope.File):$($Ast.Extent.StartLineNumber)" } }

function Get-Statements($Statements, $Scope) {
    $out = [System.Collections.Generic.List[object]]::new()
    foreach ($s in $Statements) {
        if ($s -is [ThrowStatementAst]) { continue }
        $v = Get-Value $s $Scope
        if ($v -is [array]) { foreach ($x in $v) { $out.Add($x) } }
        elseif ($null -ne $v) { $out.Add($v) }
    }
    return , $out.ToArray()
}

# Get-Value returns arrays with a leading comma; this always gives a flat array.
function Get-Items($Ast, $Scope) { $v = Get-Value $Ast $Scope; if ($null -eq $v) { return , @() }; return , @($v) }

function Test-Truthy($v) { if ($v -is [array]) { return $v.Count -gt 0 } return [bool]$v }

# Named parameters of a command call: name -> value AST (or $true for a bare switch).
function Get-CommandParameters([CommandAst] $Command) {
    $params = [ordered]@{}
    $elements = $Command.CommandElements
    for ($i = 1; $i -lt $elements.Count; $i++) {
        $e = $elements[$i]
        if ($e -isnot [CommandParameterAst]) { continue }
        if ($e.Argument) { $params[$e.ParameterName] = $e.Argument; continue }
        if ($i + 1 -lt $elements.Count -and $elements[$i + 1] -isnot [CommandParameterAst]) {
            $params[$e.ParameterName] = $elements[$i + 1]; $i++
        } else {
            $params[$e.ParameterName] = $true
        }
    }
    return $params
}

# The machine facts a condition may test, keyed by the registry value the scripts read them from. Conditions
# are published as these names, so renaming a script variable doesn't change the catalog, and a condition on
# anything else fails generation.
$ConditionFacts = @{
    'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Environment|PROCESSOR_ARCHITECTURE' = @{
        Name = 'architecture'; Values = @{ AMD64 = 'AMD64'; ARM64 = 'ARM64' }
    }
    'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion|InstallationType' = @{
        Name = 'edition'; Values = @{ Client = 'client'; Server = 'server' }
    }
}

# Unwraps parentheses, one-element pipelines, and variables (to their definitions) down to the expression.
function Resolve-ConditionAst($Ast, $Scope) {
    for ($depth = 0; $depth -lt 16; $depth++) {
        if ($Ast -is [ParenExpressionAst]) { $Ast = $Ast.Pipeline; continue }
        if ($Ast -is [PipelineAst] -and $Ast.PipelineElements.Count -eq 1) { $Ast = $Ast.PipelineElements[0]; continue }
        if ($Ast -is [CommandExpressionAst]) { $Ast = $Ast.Expression; continue }
        if ($Ast -is [VariableExpressionAst]) {
            $name = Get-VarName $Ast
            $def = $null
            for ($sc = $Scope; $sc -and -not $def; $sc = $sc.Parent) { if ($sc.Defs.ContainsKey($name)) { $def = $sc.Defs[$name] } }
            if ($def) { $Ast = $def; continue }
        }
        break
    }
    return $Ast
}

# The machine fact an expression reads (an entry of $ConditionFacts), or $null.
function Get-ConditionFact($Ast, $Scope) {
    $Ast = Resolve-ConditionAst $Ast $Scope
    if ($Ast -isnot [CommandAst] -or $Ast.GetCommandName() -ne 'Get-ItemPropertyValue') { return $null }
    $p = Get-CommandParameters $Ast
    $path = if ($p.Contains('LiteralPath')) { $p['LiteralPath'] } else { $p['Path'] }
    if ($path -isnot [StringConstantExpressionAst] -or $p['Name'] -isnot [StringConstantExpressionAst]) { return $null }
    return $ConditionFacts["$($path.Value)|$($p['Name'].Value)"]
}

# A structured condition, { <fact> = <value> }, when $Fact maps $Value; otherwise unreadable.
function New-Condition($Fact, [string] $Value, $Ast, $Scope) {
    if ($Fact -and $Fact.Values.ContainsKey($Value)) { return [ordered]@{ $Fact.Name = $Fact.Values[$Value] } }
    return (New-Unknown $Ast $Scope)
}

# The condition of an `if` clause that compares a machine fact with a string.
function Get-IfCondition($Ast, $Scope) {
    $test = Resolve-ConditionAst $Ast $Scope
    if ($test -is [BinaryExpressionAst] -and $test.Operator -in [TokenKind]::Ieq, [TokenKind]::Equals, [TokenKind]::Ceq) {
        $value = Resolve-ConditionAst $test.Right $Scope
        if ($value -is [StringConstantExpressionAst]) { return (New-Condition (Get-ConditionFact $test.Left $Scope) $value.Value $Ast $Scope) }
    }
    return (New-Unknown $Ast $Scope)
}

function Get-Value($Ast, $Scope) {
    if ($null -eq $Ast) { return $null }
    switch ($Ast.GetType().Name) {
        'StringConstantExpressionAst' { return $Ast.Value }
        'ConstantExpressionAst' { return $Ast.Value }
        'ExpandableStringExpressionAst' {
            $text = $Ast.Value
            foreach ($n in $Ast.NestedExpressions) {
                if ($n -isnot [VariableExpressionAst]) { Add-Unparsed $Ast $Scope 'string with an expression inside'; return (New-Unknown $Ast $Scope) }
                $r = Find-Variable $Scope (Get-VarName $n); $value = $r.Value
                if (-not $r.Found) { Add-Unparsed $Ast $Scope "string uses unknown variable $($n.Extent.Text)"; return (New-Unknown $Ast $Scope) }
                $text = $text.Replace($n.Extent.Text, [string]$value)
            }
            return $text
        }
        'VariableExpressionAst' {
            $name = Get-VarName $Ast
            if ($name -eq 'true') { return $true }
            if ($name -eq 'false') { return $false }
            if ($name -eq 'null') { return $null }
            $r = Find-Variable $Scope $name
            if ($r.Found) { if ($r.Value -is [array]) { return , $r.Value } return $r.Value }
            return (New-Unknown $Ast $Scope)
        }
        'ArrayLiteralAst' { return , @($Ast.Elements | ForEach-Object { Get-Value $_ $Scope }) }
        'ArrayExpressionAst' { return , (Get-Statements $Ast.SubExpression.Statements $Scope) }
        'SubExpressionAst' { return Get-Statements $Ast.SubExpression.Statements $Scope }
        'ParenExpressionAst' { return Get-Value $Ast.Pipeline $Scope }
        'StatementBlockAst' { return Get-Statements $Ast.Statements $Scope }
        'CommandExpressionAst' { return Get-Value $Ast.Expression $Scope }
        'HashtableAst' {
            $h = [ordered]@{ }
            foreach ($pair in $Ast.KeyValuePairs) {
                $h[[string](Get-Value $pair.Item1 $Scope)] = Get-Value $pair.Item2 $Scope
            }
            $h['__line'] = $Ast.Extent.StartLineNumber
            $h['__endLine'] = $Ast.Extent.EndLineNumber
            $h['__file'] = $Scope.File
            return $h
        }
        'ConvertExpressionAst' {
            $v = Get-Value $Ast.Child $Scope
            if ($Ast.Type.TypeName.FullName -eq 'byte[]') { return (@($v) | ForEach-Object { '{0:X2}' -f [int]$_ }) -join ' ' }
            return $v
        }
        'UnaryExpressionAst' {
            $v = Get-Value $Ast.Child $Scope
            switch ($Ast.TokenKind) {
                { $_ -in 'Not', 'Exclaim' } { return -not (Test-Truthy $v) }
                'Minus' { return - $v }
            }
            Add-Unparsed $Ast $Scope "unary $($Ast.TokenKind)"; return (New-Unknown $Ast $Scope)
        }
        'BinaryExpressionAst' {
            $l = Get-Value $Ast.Left $Scope
            $r = Get-Value $Ast.Right $Scope
            if ($l -is [Unknown] -or $r -is [Unknown]) { return (New-Unknown $Ast $Scope) }
            switch ($Ast.Operator) {
                'Ieq' { return $l -eq $r }
                'Ine' { return $l -ne $r }
                'Iin' { return $l -in $r }
                'Inotin' { return $l -notin $r }
                'Icontains' { return $r -in $l }
                'Inotcontains' { return $r -notin $l }
                'And' { return (Test-Truthy $l) -and (Test-Truthy $r) }
                'Or' { return (Test-Truthy $l) -or (Test-Truthy $r) }
                'Plus' { if ($l -is [array] -or $r -is [array]) { return , (@($l) + @($r)) } return $l + $r }
            }
            Add-Unparsed $Ast $Scope "operator $($Ast.Operator)"; return (New-Unknown $Ast $Scope)
        }
        'MemberExpressionAst' {
            $target = Get-Value $Ast.Expression $Scope
            $member = [string](Get-Value $Ast.Member $Scope)
            if ($target -is [System.Collections.IDictionary]) { return $target[$member] }
            return (New-Unknown $Ast $Scope)
        }
        'IndexExpressionAst' {
            $target = Get-Value $Ast.Target $Scope
            $index = Get-Value $Ast.Index $Scope
            if ($target -is [System.Collections.IDictionary]) { return $target[[string]$index] }
            return (New-Unknown $Ast $Scope)
        }
        'PipelineAst' {
            $elements = $Ast.PipelineElements
            $value = Get-Value $elements[0] $Scope
            for ($i = 1; $i -lt $elements.Count; $i++) {
                $cmd = $elements[$i]
                if ($cmd -is [CommandAst] -and $cmd.GetCommandName() -in 'Where-Object', 'where', '?' -and
                    $cmd.CommandElements.Count -eq 2 -and $cmd.CommandElements[1] -is [ScriptBlockExpressionAst]) {
                    $predicate = $cmd.CommandElements[1].ScriptBlock.EndBlock.Statements
                    $value = @(@($value) | Where-Object {
                            $inner = New-Scope $Scope $Scope.File
                            $inner.Values['_'] = $_
                            $result = Get-Statements $predicate $inner
                            $result.Count -gt 0 -and (Test-Truthy $result[0])
                        })
                    continue
                }
                Add-Unparsed $cmd $Scope 'pipeline command'
                return (New-Unknown $Ast $Scope)
            }
            if ($value -is [array]) { return , $value }
            return $value
        }
        'IfStatementAst' {
            # A value chosen at run time; keep every branch and its condition, never evaluate the condition.
            $alt = [Alternatives]@{ Values = @(); When = @(); Condition = @() }
            foreach ($clause in $Ast.Clauses) {
                $alt.Values += , (Get-Items $clause.Item2 $Scope)[0]
                $alt.When += $clause.Item1.Extent.Text
                $alt.Condition += , (Get-IfCondition $clause.Item1 $Scope)
            }
            if ($Ast.ElseClause) { $alt.Values += , (Get-Items $Ast.ElseClause $Scope)[0]; $alt.When += 'else'; $alt.Condition += , [ordered]@{ default = $true } }
            return $alt
        }
        'SwitchStatementAst' {
            $alt = [Alternatives]@{ Values = @(); When = @(); Condition = @() }
            $fact = Get-ConditionFact $Ast.Condition $Scope
            foreach ($clause in $Ast.Clauses) {
                $v = Get-Value $clause.Item2 $Scope
                if ($null -eq $v -or ($v -is [array] -and $v.Count -eq 0)) { continue } # a throw
                $label = [string](Get-Value $clause.Item1 $Scope)
                $alt.Values += , (@($v)[0]); $alt.When += $label
                $alt.Condition += , (New-Condition $fact $label $clause.Item1 $Scope)
            }
            return $alt
        }
        'ForEachStatementAst' {
            $items = Get-Items $Ast.Condition $Scope
            $out = [System.Collections.Generic.List[object]]::new()
            foreach ($item in $items) {
                $inner = New-Scope $Scope $Scope.File
                $inner.Values[(Get-VarName $Ast.Variable)] = $item
                foreach ($x in (Get-Statements $Ast.Body.Statements $inner)) { $out.Add($x) }
            }
            return , $out.ToArray()
        }
        'CommandAst' {
            # Step builders are read as records. Nothing is called.
            $name = $Ast.GetCommandName()
            $p = Get-CommandParameters $Ast
            if ($name -eq 'New-DevConfigStep') {
                return [ordered]@{
                    Kind        = 'step'
                    Name        = Get-Value $p['Name'] $Scope
                    Description = Get-Value $p['Description'] $Scope
                    BestEffort  = $p.Contains('BestEffort')
                    __line      = $Ast.Extent.StartLineNumber
                    __endLine   = $Ast.Extent.EndLineNumber
                }
            }
            if ($name -eq 'New-DevConfigRegistryStep') {
                $reset = if (-not $p.Contains('Reset')) { $false } elseif ($p['Reset'] -is [bool]) { $true } else { Test-Truthy (Get-Value $p['Reset'] $Scope) }
                return [ordered]@{ Kind = 'registry'; Setting = Get-Value $p['Setting'] $Scope; Reset = $reset; __line = $Ast.Extent.StartLineNumber }
            }
            return (New-Unknown $Ast $Scope)
        }
    }
    Add-Unparsed $Ast $Scope "unsupported $($Ast.GetType().Name)"
    return (New-Unknown $Ast $Scope)
}

# True if any branch of an `if` assigns a tracked list, sets a member through `(...).X =`, or returns.
function Test-ChangesActionData([IfStatementAst] $If, [string[]] $Tracked) {
    $bodies = @($If.Clauses | ForEach-Object { $_.Item2 }) + @($If.ElseClause | Where-Object { $_ })
    foreach ($body in $bodies) {
        $hit = $body.Find({
                param($a)
                $a -is [ReturnStatementAst] -or
                ($a -is [AssignmentStatementAst] -and (
                    ($a.Left -is [VariableExpressionAst] -and (Get-VarName $a.Left) -in $Tracked) -or
                    ($a.Left -is [MemberExpressionAst] -and $a.Left.Expression -is [ParenExpressionAst])))
            }, $true)
        if ($hit) { return $true }
    }
    return $false
}

# Runs the -Action logic of a statement list for one action: assignments to the tracked list variables and
# `if` clauses that test the action variable. Every other statement is skipped (it does work; we only read data).
function Invoke-ActionLogic($Statements, $Scope, [string[]] $Tracked) {
    foreach ($s in $Statements) {
        if ($s -is [ReturnStatementAst]) { return $true }
        if ($s -is [AssignmentStatementAst]) {
            if ($s.Left -is [VariableExpressionAst] -and (Get-VarName $s.Left) -in $Tracked) {
                $name = Get-VarName $s.Left
                $value = Get-Value $s.Right $Scope
                if ($s.Operator -eq [TokenKind]::PlusEquals) { $value = @($Scope.Values[$name]) + @($value) }
                $Scope.Values[$name] = @($value)
            } elseif ($s.Left -is [MemberExpressionAst] -and $s.Left.Expression -is [ParenExpressionAst]) {
                # ($phases | Where-Object { ... }).Title = '...'
                $member = [string](Get-Value $s.Left.Member $Scope)
                $value = Get-Value $s.Right $Scope
                foreach ($item in (Get-Items $s.Left.Expression $Scope)) { $item[$member] = $value }
            }
            continue
        }
        if ($s -is [IfStatementAst]) {
            $taken = $null
            foreach ($clause in $s.Clauses) {
                $cond = Get-Value $clause.Item1 $Scope
                if ($cond -is [Unknown]) {
                    # Not about the action. Safe to skip only if no branch could change the tracked lists.
                    if (Test-ChangesActionData $s $Tracked) { Add-Unparsed $clause.Item1 $Scope "condition guards a change to $($Tracked -join '/')" }
                    $taken = 'skip'; break
                }
                if (Test-Truthy $cond) { $taken = $clause.Item2; break }
            }
            if ($taken -eq 'skip') { continue }
            if (-not $taken -and $s.ElseClause) { $taken = $s.ElseClause }
            if ($taken -and (Invoke-ActionLogic $taken.Statements $Scope $Tracked)) { return $true }
        }
    }
    return $false
}

function Test-HashtableOutput($s) { $s -is [PipelineAst] -and $s.PipelineElements[0] -is [CommandExpressionAst] -and $s.PipelineElements[0].Expression -is [HashtableAst] }

function Get-Function($FileAst, [string] $Name) {
    $FileAst.Find({ param($a) $a -is [FunctionDefinitionAst] -and $a.Name -eq $Name }, $true)
}

function Get-ScriptScope([string] $Path) {
    $ast = Get-SourceAst $Path
    $scope = New-Scope $null $Path
    Add-Definitions $scope $ast.EndBlock.Statements
    return $scope
}

# Clean a parsed value for JSON: drop private keys and turn alternatives into plain objects. A value the
# interpreter couldn't read fails generation rather than reaching the catalog.
function ConvertTo-Plain($v) {
    if ($v -is [Alternatives]) {
        $alts = for ($i = 0; $i -lt $v.Values.Count; $i++) {
            [ordered]@{ when = ConvertTo-Condition $v.Condition[$i]; value = ConvertTo-Plain $v.Values[$i] }
        }
        return [ordered]@{ oneOf = @($alts) }
    }
    if ($v -is [Unknown]) { $Unparsed.Add("$($v.At): value not readable as data ($($v.Text))"); return $null }
    if ($v -is [System.Collections.IDictionary]) {
        $h = [ordered]@{}
        foreach ($k in $v.Keys) { if (-not $k.StartsWith('__')) { $h[$k] = ConvertTo-Plain $v[$k] } }
        return $h
    }
    if ($v -is [array]) { return , @($v | ForEach-Object { ConvertTo-Plain $_ }) }
    return $v
}

function ConvertTo-Condition($c) {
    if ($c -is [Unknown]) { $Unparsed.Add("$($c.At): condition has no mapping to a machine fact ($($c.Text))"); return [ordered]@{ default = $true } }
    return $c
}

function Get-FirstValue($v) { if ($v -is [Alternatives]) { return $v.Values[0] } return $v }

# The synopsis of a script, on one line.
function Get-Synopsis([string] $Path) {
    $help = (Get-SourceAst $Path).GetHelpContent()
    if (-not $help -or -not $help.Synopsis) { return $null }
    return ($help.Synopsis -replace '\s+', ' ').Trim()
}

# Markdown tables: every row of every table, as arrays of cells (escaped pipes kept).
function Get-MarkdownRows([string] $Path) {
    $rows = @()
    foreach ($line in (Get-SourceText $Path) -split "`n") {
        $t = $line.Trim()
        if (-not $t.StartsWith('|') -or $t -match '^\|\s*-') { continue }
        $cells = ($t.Trim('|') -replace '\\\|', [char]1) -split '\|' | ForEach-Object { $_.Trim().Replace([string][char]1, '|') }
        $rows += , @($cells)
    }
    return $rows
}
function Remove-Markdown([string] $s) { ($s -replace '`', '' -replace '\*\*', '').Trim() }

# ---------------------------------------------------------------- devconfig workload: phases per action

$actions = 'Partial', 'Full', 'Uninstall'
$devconfigPath = "$EngineDir/workloads/devconfig.ps1"
$devconfigAst = Get-SourceAst $devconfigPath
$definitionStatement = @($devconfigAst.EndBlock.Statements | Where-Object { Test-HashtableOutput $_ })[-1]

$phasesByAction = [ordered]@{}
$definition = $null
foreach ($action in $actions) {
    $scope = Get-ScriptScope $devconfigPath
    $scope.Values['action'] = $action
    $null = Invoke-ActionLogic $devconfigAst.EndBlock.Statements $scope @('phases')
    $definition = Get-Value $definitionStatement $scope
    $phasesByAction[$action] = @($definition['Phases'])
}
$fullPhases = $phasesByAction['Full']

# ---------------------------------------------------------------- package catalog

$packagesPath = "$EngineDir/steps/packages.ps1"
$packagesAst = Get-SourceAst $packagesPath
$catalogFn = Get-Function $packagesAst 'Get-DevConfigPackageCatalog'
if (-not $catalogFn) { throw "$packagesPath doesn't define Get-DevConfigPackageCatalog." }
$catalogScope = New-Scope (Get-ScriptScope $packagesPath) $packagesPath
Add-Definitions $catalogScope $catalogFn.Body.EndBlock.Statements
$catalog = Get-Items $catalogFn.Body.EndBlock.Statements[-1] $catalogScope

# Display names come from the docs' two-column "Package | winget id" tables (README.md for Windows Dev Config's
# packages, workloads.md for the ones only workloads add). A missing row leaves displayName null; nothing is invented.
$readmePath = "$EngineDir/README.md"
$workloadsMd = "$EngineDir/workloads.md"
$aiMd = "$EngineDir/ai-workloads.md"
$displayNames = @{}
foreach ($doc in $readmePath, $workloadsMd) {
    foreach ($row in Get-MarkdownRows $doc) {
        if ($row.Count -ne 2 -or $row[1] -notmatch '^`[^`\s]+`(\s+or\s+`[^`\s]+`)*$') { continue }
        foreach ($m in [regex]::Matches($row[1], '`([^`]+)`')) {
            if (-not $displayNames.ContainsKey($m.Groups[1].Value)) { $displayNames[$m.Groups[1].Value] = Remove-Markdown $row[0] }
        }
    }
}
function Get-DisplayName([string] $Id) {
    if ($displayNames.ContainsKey($Id)) { return $displayNames[$Id] }
    if ($Id -notin $MissingDisplayNames) { $MissingDisplayNames.Add($Id) }
    return $null
}

function Get-PackageIds($p) {
    if ($p.Id -is [Alternatives]) {
        return , @(for ($i = 0; $i -lt $p.Id.Values.Count; $i++) {
                [ordered]@{ when = ConvertTo-Condition $p.Id.Condition[$i]; id = $p.Id.Values[$i] }
            })
    }
    return , @([ordered]@{ when = [ordered]@{ default = $true }; id = $p.Id })
}

function Get-CatalogPackage([string] $Name) {
    $p = $catalog | Where-Object { $_ -is [System.Collections.IDictionary] -and $_.Name -eq $Name }
    if (-not $p) { throw "Package '$Name' isn't in the catalog in $packagesPath." }
    return $p
}

function Get-PackageRecord($p) {
    $ids = Get-PackageIds $p
    $first = $ids[0].id
    [ordered]@{
        name                   = $p.Name
        id                     = $first
        ids                    = $ids
        displayName            = Get-DisplayName $first
        keepOnUninstall        = [bool]$p['KeepOnUninstall']
        uninstallOrder         = $p['UninstallOrder']
        large                  = [bool]$p['Large']
        additionalUninstallIds = @($p['AdditionalUninstallIds'] | Where-Object { $_ })
        url                    = Get-SourceUrl $packagesPath $p.__line $p.__endLine
    }
}

$packagesPhase = @{}
foreach ($action in $actions) {
    $phase = $phasesByAction[$action] | Where-Object { $_.File -eq 'packages.ps1' }
    $packagesPhase[$action] = if ($phase) { @($phase.Parameters.Packages) } else { @() }
}
$installOrder = $packagesPhase['Full']
$packages = foreach ($name in $installOrder) {
    $record = Get-PackageRecord (Get-CatalogPackage $name)
    $record['partial'] = $name -in $packagesPhase['Partial']
    $record['full'] = $name -in $packagesPhase['Full']
    $record['uninstall'] = ($name -in $packagesPhase['Uninstall']) -and -not $record.keepOnUninstall
    $record
}

# ---------------------------------------------------------------- phases: tweaks, steps, uninstall steps

$tweaks = [System.Collections.Generic.List[object]]::new()
$steps = [System.Collections.Generic.List[object]]::new()
$uninstallSteps = [System.Collections.Generic.List[object]]::new()

function Test-RegistrySetting($v) { $v -is [System.Collections.IDictionary] -and $v.Contains('KeyPath') -and $v.Contains('ValueName') }

function New-TweakRecord($t, [string] $PhaseFile, [string] $Path, [bool] $Partial, [bool] $Full, [bool] $Uninstall, [string] $Kind) {
    $phaseName = [IO.Path]::GetFileNameWithoutExtension($PhaseFile)
    [ordered]@{
        id          = "$phaseName/$($t.Name)"
        name        = $t.Name
        phase       = $PhaseFile
        kind        = $Kind
        description = $t['Description']
        keyPath     = $t.KeyPath
        valueName   = $t.ValueName
        type        = if ($t.Contains('Type')) { $t.Type } else { 'DWord' }
        value       = ConvertTo-Plain $t['Value']
        hasReset    = $t.Contains('ResetValue')
        resetValue  = ConvertTo-Plain $t['ResetValue']
        bestEffort  = [bool]$t['BestEffort']
        partial     = $Partial
        full        = $Full
        uninstall   = $Uninstall
        url         = Get-SourceUrl $Path $t.__line $t.__endLine
    }
}

$allPhases = @($fullPhases) + @($phasesByAction['Uninstall'] | Where-Object { $_.File -notin $fullPhases.File })
foreach ($phase in $allPhases) {
    $file = $phase.File
    $path = "$EngineDir/steps/$file"
    if ($file -eq 'packages.ps1') { continue } # the catalog above; its Settings are handled below
    $ast = Get-SourceAst $path
    $fn = Get-Function $ast $phase.Function
    if (-not $fn) { throw "$file doesn't define $($phase.Function)." }
    $in = @{}
    foreach ($action in $actions) { $in[$action] = [bool]($phasesByAction[$action] | Where-Object { $_.File -eq $file }) }

    $result = @{}
    foreach ($action in $actions) {
        $scriptScope = Get-ScriptScope $path
        $scriptScope.Values['devconfigaction'] = $action
        $fnScope = New-Scope $scriptScope $path
        Add-Definitions $fnScope $fn.Body.EndBlock.Statements
        $fnScope.Values['tweaks'] = @(); $fnScope.Values['steps'] = @()
        $null = Invoke-ActionLogic $fn.Body.EndBlock.Statements $fnScope @('tweaks', 'steps')
        $result[$action] = @{ Tweaks = @($fnScope.Values['tweaks']); Steps = @($fnScope.Values['steps']) }
        # Every entry of a tracked list must be a record we understand; anything else would silently drop an item.
        foreach ($t in $result[$action].Tweaks) {
            if (-not (Test-RegistrySetting $t)) { $Unparsed.Add("${path}: $action tweak isn't a registry setting table ($(if ($t -is [Unknown]) { $t.Text } else { $t }))") }
        }
        foreach ($s in $result[$action].Steps) {
            if ($s -isnot [System.Collections.IDictionary] -or $s['Kind'] -notin 'step', 'registry') { $Unparsed.Add("${path}: $action step isn't a New-DevConfigStep or New-DevConfigRegistryStep call ($(if ($s -is [Unknown]) { $s.Text } else { $s }))") }
        }
    }

    # Phase tables: $tweaks inside the phase function (registry-*.ps1, edge.ps1).
    $allTweaks = @($result['Full'].Tweaks + $result['Uninstall'].Tweaks | Where-Object { Test-RegistrySetting $_ } | Sort-Object { $_.__line } -Unique)
    $tableNames = @{}
    foreach ($t in $allTweaks) {
        if ($tableNames.ContainsKey($t.Name)) { continue }
        $tableNames[$t.Name] = $true
        $tweaks.Add((New-TweakRecord $t $file $path `
                    ($in.Partial -and ($result['Partial'].Tweaks | Where-Object { $_.Name -eq $t.Name })) `
                    ($in.Full -and ($result['Full'].Tweaks | Where-Object { $_.Name -eq $t.Name })) `
                    ($in.Uninstall -and ($result['Uninstall'].Tweaks | Where-Object { $_.Name -eq $t.Name })) 'table'))
    }

    # Script-level setting tables ($Script:DevConfigThemeSettings, $Script:DevConfigWslFirstRunSetting): applied by
    # the phase's own steps whenever the phase runs, and reset on Uninstall when the uninstall steps reset them.
    # Only definitions that contain a hashtable can hold one; they're read in source order.
    $scriptScope = Get-ScriptScope $path
    $settingDefs = @($scriptScope.Defs.Keys | Where-Object { $scriptScope.Defs[$_].Find({ param($a) $a -is [HashtableAst] }, $true) } |
            Sort-Object { $scriptScope.Defs[$_].Extent.StartOffset })
    foreach ($name in $settingDefs) {
        $value = (Find-Variable $scriptScope $name).Value
        foreach ($t in @($value | Where-Object { Test-RegistrySetting $_ })) {
            if ($tableNames.ContainsKey($t.Name)) { continue }
            $tableNames[$t.Name] = $true
            $resetsIt = [bool]($result['Uninstall'].Steps | Where-Object { $_ -is [System.Collections.IDictionary] -and $_['Kind'] -eq 'registry' -and $_.Setting.Name -eq $t.Name })
            $tweaks.Add((New-TweakRecord $t $file $path $in.Partial $in.Full ($in.Uninstall -and $resetsIt) 'script'))
        }
    }

    # Setup steps (not registry steps, which are the tweaks above).
    $seen = @{}
    foreach ($s in @($result['Full'].Steps + $result['Partial'].Steps | Where-Object { $_ -is [System.Collections.IDictionary] -and $_['Kind'] -eq 'step' })) {
        if ($seen.ContainsKey($s.Name)) { continue }
        $seen[$s.Name] = $true
        $steps.Add([ordered]@{
                id          = "$([IO.Path]::GetFileNameWithoutExtension($file))/$($s.Name)"
                name        = $s.Name
                phase       = $file
                description = $s.Description
                bestEffort  = $s.BestEffort
                partial     = $in.Partial -and [bool]($result['Partial'].Steps | Where-Object { $_ -is [System.Collections.IDictionary] -and $_['Kind'] -eq 'step' -and $_.Name -eq $s.Name })
                full        = $in.Full -and [bool]($result['Full'].Steps | Where-Object { $_ -is [System.Collections.IDictionary] -and $_['Kind'] -eq 'step' -and $_.Name -eq $s.Name })
                url         = Get-SourceUrl $path $s.__line $s.__endLine
            })
    }

    # Uninstall-only steps: cleanup steps, and registry resets of settings that setup never lists as tweaks.
    if ($in.Uninstall) {
        foreach ($s in $result['Uninstall'].Steps) {
            if ($s -isnot [System.Collections.IDictionary]) { continue }
            if ($s['Kind'] -eq 'step') {
                $uninstallSteps.Add([ordered]@{ id = "$([IO.Path]::GetFileNameWithoutExtension($file))/$($s.Name)"; name = $s.Name; phase = $file; description = $s.Description; url = Get-SourceUrl $path $s.__line $s.__endLine })
            } elseif ($s['Kind'] -eq 'registry' -and -not $tableNames.ContainsKey($s.Setting.Name)) {
                $t = $s.Setting
                $what = if ($t.Contains('ResetValue')) { "Set $($t.ValueName) to $($t.ResetValue)" } else { "Remove $($t.ValueName)" }
                $uninstallSteps.Add([ordered]@{ id = "$([IO.Path]::GetFileNameWithoutExtension($file))/$($t.Name)"; name = $t.Name; phase = $file; description = $what; keyPath = $t.KeyPath; valueName = $t.ValueName; resetValue = ConvertTo-Plain $t['ResetValue']; url = Get-SourceUrl $path $t.__line $t.__endLine })
            }
        }
    }
}

# Registry settings that ship with a package (PowerToys' always-on-top notifications).
foreach ($p in $catalog | Where-Object { $_ -is [System.Collections.IDictionary] -and $_['Settings'] }) {
    foreach ($t in @($p.Settings)) {
        if (-not (Test-RegistrySetting $t)) { $Unparsed.Add("${packagesPath}: $($p.Name) Settings entry isn't a registry setting table"); continue }
        $tweaks.Add((New-TweakRecord $t 'packages.ps1' $packagesPath ($p.Name -in $packagesPhase['Partial']) ($p.Name -in $packagesPhase['Full']) ($p.Name -in $packagesPhase['Uninstall']) 'package'))
        $tweaks[-1]['package'] = $p.Name
    }
}

# ---------------------------------------------------------------- bootstrap and commands

$signedBootstrap = "$EngineDir/bootstrap.ps1"
$bootstrapUrl = "https://raw.githubusercontent.com/$Repo/$CommitPlaceholder/$signedBootstrap"

# The signed bootstrap's parameters, with their ValidateSet values and patterns, so a consumer only builds
# commands this bootstrap accepts.
$bootstrapAst = Get-SourceAst $signedBootstrap
$bootstrapParameters = [ordered]@{}
foreach ($p in $bootstrapAst.ParamBlock.Parameters) {
    $set = $p.Attributes | Where-Object { $_ -is [AttributeAst] -and $_.TypeName.Name -eq 'ValidateSet' } | Select-Object -First 1
    $pattern = $p.Attributes | Where-Object { $_ -is [AttributeAst] -and $_.TypeName.Name -eq 'ValidatePattern' } | Select-Object -First 1
    $bootstrapParameters[$p.Name.VariablePath.UserPath] = [ordered]@{
        type    = $p.StaticType.Name
        default = if ($p.DefaultValue) { [string](Get-Value $p.DefaultValue (New-Scope $null $signedBootstrap)) } else { $null }
        values  = if ($set) { @($set.PositionalArguments | ForEach-Object { $_.Value }) } else { $null }
        pattern = if ($pattern) { [string]$pattern.PositionalArguments[0].Value } else { $null }
    }
}

# The signed web wrappers: which bootstrap arguments they pass (-Action, -Workload, -Scenario, -AiRuntime).
# -Ref is left out: it pins the release payload, and a consumer passes its own commit instead.
function Get-WrapperInfo([string] $Path) {
    $ast = Get-SourceAst $Path
    $call = $ast.Find({ param($a) $a -is [CommandAst] -and $a.CommandElements[0].Extent.Text -like '(*Create($bootstrap))' }, $true)
    if (-not $call) { throw "$Path doesn't call the downloaded bootstrap." }
    $arguments = [ordered]@{}
    $p = Get-CommandParameters $call
    foreach ($k in $p.Keys) {
        if ($k -eq 'Ref') { continue }
        $arguments[$k] = if ($p[$k] -is [bool]) { $true } else {
            $v = Get-Value $p[$k] (New-Scope $null $Path)
            if ($v -is [Unknown]) { $Unparsed.Add("${Path}: -$k argument isn't a literal ($($v.Text))") }
            [string]$v
        }
    }
    [ordered]@{ path = $Path; arguments = $arguments; url = Get-SourceUrl $Path }
}

$readme = Get-SourceText $readmePath
$oneLiners = [ordered]@{}
foreach ($m in [regex]::Matches($readme, '(?ms)^###\s+(?<head>[^\n]+)\s*```powershell\s*(?<cmd>irm https://aka\.ms/devconfig/[^\n]+)')) {
    $head = $m.Groups['head'].Value.Trim()
    if (-not $oneLiners.Contains($head)) { $oneLiners[$head] = $m.Groups['cmd'].Value.Trim() }
}
$wrapperFiles = @{ Partial = "$EngineDir/setup-standard.ps1"; Full = "$EngineDir/setup-full.ps1"; Uninstall = "$EngineDir/uninstall.ps1" }
$commands = [ordered]@{}
foreach ($action in $actions) {
    $wrapper = Get-WrapperInfo $wrapperFiles[$action]
    if ($wrapper.arguments['Action'] -ne $action) { throw "$($wrapperFiles[$action]) passes -Action $($wrapper.arguments['Action']), not $action." }
    $heading = switch ($action) { 'Partial' { 'Standard experience' } 'Full' { 'Full experience' } 'Uninstall' { @($oneLiners.Keys | Where-Object { $_ -like 'Uninstall*' })[0] } }
    if (-not $heading -or -not $oneLiners.Contains($heading)) { throw "$readmePath has no one-liner under a '$heading' heading for $action." }
    $commands[$action] = [ordered]@{
        arguments  = $wrapper.arguments
        oneLiner   = $oneLiners[$heading]
        wrapperUrl = $wrapper.url
    }
}

# ---------------------------------------------------------------- workloads

$workloadIds = @(Get-ChildItem -LiteralPath (Join-Path $RepoRoot $WorkloadsDir) -Directory |
        ForEach-Object { $_.Name } | Where-Object { $_ -notlike '_*' } | Sort-Object -Culture ([cultureinfo]::InvariantCulture))
$aiCatalog = Import-PowerShellDataFile -LiteralPath (Join-Path $RepoRoot "$WorkloadsDir/_common/ai-catalog.psd1")

$rows = @{}
foreach ($row in @(Get-MarkdownRows $workloadsMd) + @(Get-MarkdownRows $aiMd)) {
    if ($row.Count -lt 3) { continue }
    $run = $row[-1]
    $id = if ($run -match 'aka\.ms/devconfig/([a-z0-9.\-]+)/setup\.ps1') { $Matches[1] } elseif ($run -match 'Workloads\\([a-z0-9.\-]+)\\configuration\.winget') { $Matches[1] } else { $null }
    if ($id -and -not $rows.ContainsKey($id)) { $rows[$id] = @{ Title = Remove-Markdown $row[0]; Installs = Remove-Markdown $row[1]; Run = Remove-Markdown $run; Order = $rows.Count } }
}
# "Local AI + Ollama" and friends are runtime choices of local-ai.
$localAiRuntimes = @(foreach ($row in Get-MarkdownRows $aiMd) {
        if ($row.Count -ge 3 -and $row[-1] -match 'aka\.ms/devconfig/local-ai/([a-z0-9.\-]+)/setup\.ps1') {
            $info = Get-WrapperInfo "$WorkloadsDir/local-ai/$($Matches[1])/setup.ps1"
            [ordered]@{ id = $Matches[1]; title = Remove-Markdown $row[0]; installs = Remove-Markdown $row[1]; oneLiner = Remove-Markdown $row[-1]; arguments = $info.arguments }
        }
    })

# The AI support matrix (ai-catalog.psd1 CapabilityMatrix): which workload runs on which architecture and silicon, with
# the explicit "upstream-unavailable" rows.
$aiMatrix = @($aiCatalog.CapabilityMatrix | ForEach-Object {
        [ordered]@{
            id            = $_.Id
            workload      = $_.Workload
            architecture  = $_.Architecture
            vendor        = $_.Vendor
            deviceFamily  = $_.DeviceFamily
            backend       = $_.Backend
            status        = $_.Status
            unavailable   = $_.Status -eq 'upstream-unavailable'
            blocker       = $_['Blocker']
            prerequisites = $_['Prerequisites']
            maturity      = $_['Maturity']
        }
    })

# In the order the docs list them (workloads.md, then ai-workloads.md); folders the docs don't list go last.
$workloadIds = @($workloadIds | Sort-Object { if ($rows.ContainsKey($_)) { $rows[$_].Order } else { 1000 } }, { $_ })
$workloads = foreach ($id in $workloadIds) {
    $enginePath = "$EngineDir/workloads/$id.ps1"
    $wrapperPath = "$WorkloadsDir/$id/setup.ps1"
    $configPath = "$WorkloadsDir/$id/configuration.winget"
    $doc = if ($rows.ContainsKey($id)) { $rows[$id] } else { @{ Title = $null; Installs = $null; Run = $null } }
    $record = [ordered]@{ id = $id; name = $null; title = $doc.Title; group = 'developer'; kind = $null; description = $null; installs = $doc.Installs }

    if (Test-SourcePath $enginePath) {
        # Workload definitions are data plus, at most, a registry or architecture read used inside an `if` or
        # `switch`. Those become alternatives; the reads never run.
        $ast = Get-SourceAst $enginePath
        $scope = Get-ScriptScope $enginePath
        $scope.Values['action'] = 'Full'
        $null = Invoke-ActionLogic $ast.EndBlock.Statements $scope @('phases')
        $defStatement = @($ast.EndBlock.Statements | Where-Object { Test-HashtableOutput $_ })[-1]
        $def = Get-Value $defStatement $scope
        $record.kind = 'engine'
        $record.name = $def.Name
        $record.synopsis = (Get-Synopsis $enginePath) -replace '^[^:]+:\s*', ''
        $record.description = if ($doc.Installs) { $doc.Installs } else { $record.synopsis }
        $record.actions = @($def.Actions)
        $record.setupNote = $def['SetupNote']
        $record.notes = @($def['Notes'] | Where-Object { $_ })
        $record.uninstallWarning = $def['UninstallWarning']
        $os = $def['MinimumOSVersion']
        $record.minimumOSVersion = Get-FirstValue $os
        $record.minimumOSVersionRule = ConvertTo-Plain $os
        $record.phases = @($def.Phases | ForEach-Object { $_.Title })
        $record.packages = @($def.Phases | Where-Object { $_['Parameters'] -and $_.Parameters['Packages'] } | ForEach-Object { $_.Parameters.Packages } | ForEach-Object {
                $r = Get-PackageRecord (Get-CatalogPackage $_); [ordered]@{ name = $r.name; id = $r.id; ids = $r.ids; displayName = $r.displayName } })
        $record.components = @(foreach ($ph in $def.Phases | Where-Object { $_['Parameters'] -and $_.Parameters['Components'] }) { foreach ($component in $ph.Parameters.Components) { ConvertTo-Plain $component } })
        $record.url = Get-SourceUrl $enginePath
    } elseif (Test-SourcePath $configPath) {
        $record.kind = 'winget-configure'
        $record.name = $doc.Title
        $record.description = $doc.Installs
        $record.actions = @('Full')
        # The resources a winget configuration applies (WinGet packages carry an id).
        $resources = @(); $current = $null
        foreach ($line in (Get-SourceText $configPath) -split "`n") {
            if ($line -match '^\s*-\s+name:\s*(\S+)') { $current = [ordered]@{ name = $Matches[1]; type = $null; id = $null; description = $null }; $resources += $current; continue }
            if ($current -and $line -match '^\s+type:\s*(\S+)') { $current.type = $Matches[1] }
            elseif ($current -and $line -match '^\s+id:\s*(\S+)') { $current.id = $Matches[1] }
            elseif ($current -and $line -match '^\s+description:\s*(.+)$') { $current.description = $Matches[1].Trim() }
        }
        $record.resources = $resources
        $record.packages = @($resources | Where-Object { $_.type -eq 'Microsoft.WinGet/Package' } | ForEach-Object {
                [ordered]@{ name = $_.name; id = $_.id; ids = @([ordered]@{ when = ''; id = $_.id }); displayName = Get-DisplayName $_.id } })
        $record.url = Get-SourceUrl $configPath
    } elseif (Test-SourcePath $wrapperPath) {
        $record.kind = 'ai-scenario'
        $record.group = 'ai'
        $record.name = $doc.Title
        $record.description = $doc.Installs
        $record.synopsis = Get-Synopsis "$WorkloadsDir/$id/install.ps1"
        $record.actions = @('Full')
        if ($id -eq 'local-ai') { $record.runtimes = $localAiRuntimes }
        $record.url = Get-SourceUrl "$WorkloadsDir/$id/install.ps1"
    } else {
        throw "$WorkloadsDir/$id has no workload definition ($enginePath), configuration.winget, or setup.ps1."
    }

    if (-not $record.name) { $record.name = $id }
    if (-not $record.title) { $record.title = $record.name }
    if ($record.kind -eq 'winget-configure') {
        $record.oneLiner = $null
        $record.command = "winget configure -f .\$WorkloadsDir\$id\configuration.winget --accept-configuration-agreements --disable-interactivity"
        $record.commandNote = "Run from the root of a clone of $Repo. This workload has no one-liner yet."
    } else {
        $wrapper = Get-WrapperInfo $wrapperPath
        $record.oneLiner = if ($doc.Run -like 'irm *') { $doc.Run } else { $null }
        $record.arguments = $wrapper.arguments
        $record.wrapperUrl = $wrapper.url
    }
    $record
}

# Every argument a wrapper passes must be one the signed bootstrap accepts, so a consumer can trust them.
function Assert-BootstrapArguments($Arguments, [string] $Label) {
    foreach ($name in $Arguments.Keys) {
        $param = $bootstrapParameters[$name]
        $value = $Arguments[$name]
        if (-not $param) { $Unparsed.Add("${Label}: -$name isn't a bootstrap.ps1 parameter"); continue }
        if ($param.type -eq 'SwitchParameter') {
            if ($value -isnot [bool]) { $Unparsed.Add("${Label}: -$name is a switch but is passed '$value'") }
            continue
        }
        if ($param.values -and $value -notin $param.values) { $Unparsed.Add("${Label}: -$name '$value' isn't in bootstrap.ps1's ValidateSet") }
        if ($param.pattern -and $value -notmatch $param.pattern) { $Unparsed.Add("${Label}: -$name '$value' doesn't match bootstrap.ps1's ValidatePattern") }
    }
    # The combinations bootstrap.ps1 rejects before it does anything, with its defaults for omitted arguments.
    # Keep in step with the -Scenario checks near the top of bootstrap.ps1's body.
    $get = { param($n) if ($Arguments.Contains($n)) { $Arguments[$n] } else { $bootstrapParameters[$n].default } }
    $scenario = & $get 'Scenario'
    $scenarioOptions = @('AiBackend', 'AiRuntime', 'RequireTriton', 'PlanOnly', 'ReportRoot') | Where-Object { $Arguments.Contains($_) }
    $rejected = @(
        if (-not $scenario -and $scenarioOptions) { "-$($scenarioOptions -join '/-') require -Scenario" }
        if ($scenario -and $Arguments.Contains('Action')) { '-Action cannot be combined with -Scenario' }
        if ($scenario -and ([string](& $get 'Workload')).ToLowerInvariant() -ne 'devconfig') { '-Workload cannot be combined with -Scenario' }
        if ($scenario -and $scenario -ne 'local-ai' -and (& $get 'AiRuntime') -ne 'None') { '-AiRuntime requires -Scenario local-ai' }
        if ($scenario -and $scenario -notin 'local-ai', 'pytorch' -and ((& $get 'AiBackend') -ne 'Auto' -or $Arguments['RequireTriton'])) { '-AiBackend and -RequireTriton require -Scenario local-ai or pytorch' }
    )
    foreach ($r in $rejected) { $Unparsed.Add("${Label}: bootstrap.ps1 rejects this combination: $r") }
}
foreach ($action in $actions) { Assert-BootstrapArguments $commands[$action].arguments "commands.$action" }
foreach ($w in $workloads) {
    if ($w.Contains('arguments')) { Assert-BootstrapArguments $w.arguments "workloads.$($w.id)" }
    if ($w.Contains('runtimes')) { foreach ($r in $w.runtimes) { Assert-BootstrapArguments $r.arguments "workloads.$($w.id).runtimes.$($r.id)" } }
}

# ---------------------------------------------------------------- assemble, validate, write

$phaseRecords = foreach ($p in $allPhases) {
    $partial = $phasesByAction['Partial'] | Where-Object { $_.File -eq $p.File }
    [ordered]@{
        file             = $p.File
        title            = $p.Title
        titleWhenPartial = if ($partial -and $partial.Title -ne $p.Title) { $partial.Title } else { $null }
        partial          = [bool]$partial
        full             = [bool]($phasesByAction['Full'] | Where-Object { $_.File -eq $p.File })
        uninstall        = [bool]($phasesByAction['Uninstall'] | Where-Object { $_.File -eq $p.File })
        url              = Get-SourceUrl "$EngineDir/steps/$($p.File)"
    }
}

$output = [ordered]@{
    '$comment'     = "Generated by $Generator from the signed scripts at this commit. Do not edit by hand. Replace $CommitPlaceholder in URLs with the commit this file was read from."
    schemaVersion  = $SchemaVersion
    bootstrap      = [ordered]@{ url = $bootstrapUrl; parameters = $bootstrapParameters }
    source         = [ordered]@{
        repo              = $Repo
        tree              = 'signed'
        root              = $EngineDir
        generator         = $Generator
        commitPlaceholder = $CommitPlaceholder
    }
    devconfig      = [ordered]@{
        name             = $definition.Name
        setupNote        = $definition['SetupNote']
        uninstallWarning = $definition['UninstallWarning']
        notes            = @($definition['Notes'])
        url              = Get-SourceUrl $devconfigPath
    }
    actions        = [ordered]@{
        Partial   = @($phasesByAction['Partial'].File)
        Full      = @($phasesByAction['Full'].File)
        Uninstall = @($phasesByAction['Uninstall'].File)
    }
    phases         = @($phaseRecords)
    tweaks         = @($tweaks)
    steps          = @($steps)
    uninstallSteps = @($uninstallSteps)
    packages       = @($packages)
    uninstallRule  = 'Packages are removed in UninstallOrder unless KeepOnUninstall; their registry settings are reset first (README: Customizing it).'
    commands       = $commands
    workloads      = @($workloads)
    aiMatrix       = $aiMatrix
    aiMatrixUrl    = Get-SourceUrl "$WorkloadsDir/_common/ai-catalog.psd1"
    links          = [ordered]@{
        readme      = Get-SourceUrl $readmePath
        workloads   = Get-SourceUrl $workloadsMd
        aiWorkloads = Get-SourceUrl $aiMd
    }
}

$plain = ConvertTo-Plain $output
if ($Unparsed.Count -gt 0) {
    throw "Catalog generation failed; these can't be read as data:`n  $(($Unparsed | Select-Object -Unique) -join "`n  ")"
}
$json = ($plain | ConvertTo-Json -Depth 32).Replace("`r`n", "`n") + "`n"

function Assert-CatalogSchema([string] $Json, [string] $Label) {
    $schemaErrors = $null
    $valid = Test-Json -Json $Json -SchemaFile $SchemaPath -ErrorAction SilentlyContinue -ErrorVariable schemaErrors
    if (-not $valid) {
        throw "$Label doesn't match $SchemaPath`:`n  $((@($schemaErrors) | ForEach-Object { $_.Exception.Message } | Select-Object -First 10) -join "`n  ")"
    }
}
Assert-CatalogSchema $json 'The generated catalog'

if ($MissingDisplayNames.Count -gt 0) {
    Write-Warning "displayName is null for winget ids no docs table lists: $($MissingDisplayNames -join ', '). Add them to the 'Package | winget id' table in src/$readmePath or src/$workloadsMd; the catalog picks them up once the signed copy ships."
}
# sha256sum format, so `sha256sum -c` works on a download of both files. Hashes the LF bytes raw.githubusercontent.com serves.
$ShaFile = "$OutFile.sha256"
$jsonBytes = [Text.UTF8Encoding]::new($false).GetBytes($json)
$shaText = "$([Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($jsonBytes)).ToLowerInvariant())  $(Split-Path -Leaf $OutFile)`n"
$summary = "$(@($packages).Count) packages, $($tweaks.Count) tweaks, $($steps.Count) steps, $($uninstallSteps.Count) uninstall steps, $(@($workloads).Count) workloads, $($aiMatrix.Count) AI matrix rows"

if ($Check) {
    if (-not (Test-Path -LiteralPath $OutFile -PathType Leaf)) { throw "$OutFile doesn't exist. Run: pwsh -NoProfile -File $Generator" }
    $committed = [IO.File]::ReadAllText($OutFile).Replace("`r`n", "`n")
    Assert-CatalogSchema $committed $OutFile
    if ($committed -cne $json) {
        $expected = $json -split "`n"; $actual = $committed -split "`n"
        $line = 0
        while ($line -lt [Math]::Min($expected.Count, $actual.Count) -and $expected[$line] -ceq $actual[$line]) { $line++ }
        $from = [Math]::Max(0, $line - 2)
        $show = { param($lines) ($lines[$from..([Math]::Min($lines.Count - 1, $line + 2))] | ForEach-Object { "    $_" }) -join "`n" }
        throw "$OutFile is out of date with the signed scripts (first difference at line $($line + 1)). Run: pwsh -NoProfile -File $Generator`n  committed:`n$(& $show $actual)`n  generated:`n$(& $show $expected)"
    }
    $committedSha = if (Test-Path -LiteralPath $ShaFile -PathType Leaf) { [IO.File]::ReadAllText($ShaFile).Replace("`r`n", "`n") }
    if ($committedSha -cne $shaText) { throw "$ShaFile is missing or doesn't match the catalog. Run: pwsh -NoProfile -File $Generator" }
    Write-Host "CATALOG_OK: $OutFile matches the signed scripts ($summary)"
} else {
    $dir = Split-Path -Parent $OutFile
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { $null = New-Item -ItemType Directory -Path $dir }
    [IO.File]::WriteAllBytes($OutFile, $jsonBytes)
    [IO.File]::WriteAllText($ShaFile, $shaText, [Text.UTF8Encoding]::new($false))
    Write-Host "Wrote $OutFile and $(Split-Path -Leaf $ShaFile) ($summary)"
}
