<#
.SYNOPSIS
  Prints the bootstrap.ps1 -PayloadSha256 value for a commit.

.DESCRIPTION
  Downloads what bootstrap.ps1 downloads for -Ref <Commit> (bootstrap.ps1 and steps/_security.ps1 from
  raw.githubusercontent.com, and the commit's archive from github.com) and hashes it the way bootstrap does, using
  bootstrap's own functions from this checkout. Pass -AllowUnsigned for the src/ copy that -AllowUnsigned runs.
  Pass -Scenario for the value a -Scenario run needs, which adds the Workloads folder's digest (workloads=). Leave it out for other runs:
  bootstraps before -Scenario support refuse that entry.
  Pass -ForPayloadPath for a bootstrap.ps1 -PayloadPath run: it hashes bootstrap.ps1 and steps/_security.ps1 as they are in the
  archive, which a -PayloadPath folder holds. Those copies have CRLF line endings, while raw.githubusercontent.com serves
  them with LF, so the two values differ. tree and workloads are the same either way.

.EXAMPLE
  .\src\tools\get-payload-digests.ps1 -Ref 0123456789abcdef0123456789abcdef01234567 -AllowUnsigned

.EXAMPLE
  .\src\tools\get-payload-digests.ps1 -Ref 0123456789abcdef0123456789abcdef01234567 -AllowUnsigned -ForPayloadPath
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [ValidatePattern('^[a-fA-F0-9]{40}$')] [string] $Ref,
    [switch] $AllowUnsigned,
    [switch] $Scenario,
    [switch] $ForPayloadPath
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$ProgressPreference = 'SilentlyContinue'

$bootstrapPath = Join-Path $PSScriptRoot '..\windows-dev-config\bootstrap.ps1'
$ast = [Management.Automation.Language.Parser]::ParseFile((Resolve-Path $bootstrapPath).Path, [ref]$null, [ref]$null)
foreach ($name in @('Get-CalmOsSha256', 'Get-CalmOsTreeSha256')) {
    $definition = $ast.Find({ param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $name }, $true)
    . ([scriptblock]::Create($definition.Extent.Text))
}

$repo = 'microsoft/WindowsDeveloperConfig'
$flow = if ($AllowUnsigned) { 'src/windows-dev-config' } else { 'windows-dev-config' }
$baseUri = "https://raw.githubusercontent.com/$repo/$Ref/$flow"
$work = Join-Path ([IO.Path]::GetTempPath()) ("payload-digests-" + [guid]::NewGuid().ToString('N'))
$null = New-Item -ItemType Directory -Path $work
try {
    $bootstrap = Join-Path $work 'bootstrap.ps1'
    Invoke-WebRequest -Uri "$baseUri/bootstrap.ps1" -OutFile $bootstrap -UseBasicParsing -TimeoutSec 60
    $security = Invoke-WebRequest -Uri "$baseUri/steps/_security.ps1" -UseBasicParsing -TimeoutSec 60

    $zip = Join-Path $work 'source.zip'
    Invoke-WebRequest -Uri "https://github.com/$repo/archive/$Ref.zip" -OutFile $zip -UseBasicParsing -TimeoutSec 300
    $expanded = Join-Path $work 'expanded'
    Expand-Archive -LiteralPath $zip -DestinationPath $expanded -Force
    $top = Get-ChildItem -LiteralPath $expanded -Directory | Select-Object -First 1
    $tree = Join-Path $top.FullName ($flow.Replace('/', '\'))
    if (-not (Test-Path -LiteralPath (Join-Path $tree 'steps\_security.ps1') -PathType Leaf)) {
        throw "'$Ref' has no setup under $flow."
    }
    $workloads = Join-Path $top.FullName $(if ($AllowUnsigned) { 'src\Workloads' } else { 'Workloads' })
    if ($Scenario -and -not (Test-Path -LiteralPath (Join-Path $workloads '_common\content-hashes.ps1') -PathType Leaf)) {
        throw "'$Ref' has no Workloads folder next to $flow."
    }

    @(
        if ($ForPayloadPath) {
            # -PayloadPath hashes the files it holds, which are the archive's copies.
            "bootstrap.ps1=$((Get-FileHash -LiteralPath (Join-Path $tree 'bootstrap.ps1') -Algorithm SHA256).Hash.ToLowerInvariant())"
            "steps/_security.ps1=$((Get-FileHash -LiteralPath (Join-Path $tree 'steps\_security.ps1') -Algorithm SHA256).Hash.ToLowerInvariant())"
        } else {
            "bootstrap.ps1=$((Get-FileHash -LiteralPath $bootstrap -Algorithm SHA256).Hash.ToLowerInvariant())"
            "steps/_security.ps1=$(Get-CalmOsSha256 -Bytes $security.RawContentStream.ToArray())"
        }
        "tree=$(Get-CalmOsTreeSha256 -Directory $tree)"
        if ($Scenario) { "workloads=$(Get-CalmOsTreeSha256 -Directory $workloads)" }
    ) -join ','
} finally {
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}
