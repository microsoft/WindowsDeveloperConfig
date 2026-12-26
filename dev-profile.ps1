<#
.SYNOPSIS
  dev-profile.ps1 - one-command full terminal-only dev profile for this PC.

.DESCRIPTION
  Consolidated installer built on microsoft/WindowsDeveloperConfig. No IDEs:
  no VS Code, no Visual Studio, no Oh My Posh. Starship prompt instead.

  Stages (each idempotent, state-tracked in profile-state.json):
    0. bootstrap     - pre-elementary chain installed for real: App Installer
                       (pinned winget 1.29.380), PowerShell 7, Git, GitHub CLI,
                       GitHub Copilot CLI. Everything else depends on these.
    1. workstation   - custom 'terminal-dev' workload via dev-config.ps1
                       -AllowUnsigned: Terminal, pwsh7, git/gh/AzureCLI/
                       Copilot CLI, .NET 10, Python+uv, Node+nvm, Coreutils,
                       PowerToys, fonts, Terminal settings, WSL+Ubuntu.
                       (One reboot possible during WSL phase - re-run after.)
    2. wsl-comfort   - signed one-liner: zsh/bash, Starship, modern CLI tools.
    3. languages     - signed one-liners: typescript, python, dotnet, go,
                       java, php, winappcli; custom local workloads:
                       rust-cli (GNU toolchain, no VS), powershell-cli.
    4. sql           - custom 'sql-terminal': SQL Server Dev + sqlcmd + SSMS.
    5. ai            - pytorch (CUDA+Triton), llama.cpp (CUDA 13.5), foundry.
                       Ollama excluded per user preference.
    6. mcp           - OpenCode CLI (Anomaly.OpenCode) + all MCP servers
                       (see src/opencode/opencode.template.json): remote
                       firecrawl/context7/deepwiki/figma/notion/composio/
                       github/exa/sentry/microsoft-learn/huggingface,
                       local npx-based playwright/sequential-thinking/
                       desktop-commander/memory + uvx time. No API keys
                       embedded - env-var references only.
  7. terminal-tools - terminal-coding essentials missing from the stock
                       workstation: Neovim, jq, yq, 7-Zip, Make, CMake,
                       MSYS2 (gcc toolchain).
  8. dotfiles      - managed configs for this PC: pwsh 7 + PS 5.1 profiles
                       (merged, never clobbering the intelligent-terminal
                       block), ~/.gitconfig (aliases, nvim editor), starship
                       config, .wslconfig. Idempotent markers.

  Resume: completed steps are recorded in profile-state.json and skipped on
  re-run. After a reboot or interruption just run the script again.

  Modes:
    (none)        Full install. Re-run safely; done steps are skipped.
    -Status       Read-only: show state-file progress + tool presence. No installs.
    -ListOnly     Print the step plan and exit. No installs, no elevation.
    -DryRun       Orchestration only; every installer stubbed (no downloads).
    -PlanOnly     Install ONLY the pre-elementary bootstrap (App Installer +
                  pwsh + git + gh + copilot), then validate every other step
                  cheaply (definition load, shim fetch, scenario -PlanOnly).
                  No language/AI downloads. Fast from-zero verification.
    -BootstrapOnly  Run only the bootstrap stage, then exit.
    -SeedCacheOnly  Download hash-verified installers into
                  %LOCALAPPDATA%\DevConfig\cache\winget\ and exit. Sandboxes
                  then install from cache instead of re-downloading.
    -Reset        Clear the state file (marks nothing done) and exit.
    -UseHostTools  Windows Sandbox: host tool dirs are mapped read-only
                  (C:\host-tools, C:\host-git, ...); reuse them via PATH.

  Skip flags: -SkipBootstrap -SkipWorkstation -SkipWslComfort -SkipLanguages
  -SkipSql -SkipAi -SkipMcp -SkipTerminalTools -SkipDotfiles.
  Subset: -OnlyLanguages java,rust,php.
  -AiBackend CUDA|CPU|Auto|ROCm|XPU (default CUDA). -ForceMcp overwrites an
  existing opencode.json with the template.

  Custom engine pieces live in this clone (unsigned dev path):
    src/windows-dev-config/workloads/{terminal-dev,powershell-cli,rust-cli,sql-terminal}.ps1
    src/windows-dev-config/steps/{starship,rust-gnu}.ps1
#>
[CmdletBinding()]
param(
    # --- Stage selection -----------------------------------------------------
    [switch] $SkipBootstrap,
    [switch] $SkipWorkstation,
    [switch] $SkipWslComfort,
    [switch] $SkipWslNode,
    [switch] $SkipWslEditor,
    [switch] $SkipLanguages,
    [switch] $SkipSql,
    [switch] $SkipAi,
    [switch] $SkipMcp,
    [switch] $SkipTerminalTools,
    [switch] $SkipDotfiles,
    # Comma-separated subset of language workloads
    # (typescript,python,dotnet,go,java,php,winappcli,rust,powershell).
    [string[]] $OnlyLanguages = @(),
    # --- Modes ---------------------------------------------------------------
    [switch] $Status,          # read-only progress + tool presence
    [switch] $ListOnly,        # print plan, exit
    [switch] $DryRun,          # stub every installer, exit
    [switch] $PlanOnly,        # bootstrap for real + validate rest cheaply
    [switch] $BootstrapOnly,   # bootstrap stage only, exit
    [switch] $SeedCacheOnly,   # seed host cache, exit
    [switch] $Reset,           # clear state file, exit
    # --- Options -------------------------------------------------------------
    [switch] $UseHostTools,    # reuse mapped host tool dirs (Windows Sandbox)
    [string[]] $HostToolPaths = @(
        'C:\host-tools\Anomaly.OpenCode_Microsoft.Winget.Source_8wekyb3d8bbwe',
        'C:\host-tools\astral-sh.uv_Microsoft.Winget.Source_8wekyb3d8bbwe',
        'C:\host-tools\Anthropic.ClaudeCode_Microsoft.Winget.Source_8wekyb3d8bbwe',
        'C:\host-tools\OpenAI.Codex_Microsoft.Winget.Source_8wekyb3d8bbwe',
        'C:\host-tools\BurntSushi.ripgrep.MSVC_Microsoft.Winget.Source_8wekyb3d8bbwe\ripgrep-16.0.0-x86_64-pc-windows-msvc',
        'C:\host-tools\Oven-sh.Bun_Microsoft.Winget.Source_8wekyb3d8bbwe\bun-windows-x64',
        'C:\host-git\cmd',
        'C:\host-python',
        'C:\host-node',
        'C:\host-pwsh'
    ),
    [ValidateSet('Auto', 'CPU', 'CUDA', 'ROCm', 'XPU')] [string] $AiBackend = 'CUDA',
    # Overwrite an existing opencode.json with the template (default: keep).
    [switch] $ForceMcp,
    [string] $LogDir = (Join-Path $env:LOCALAPPDATA 'DevConfig\profile-logs')
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$RepoRoot  = Split-Path -Parent $MyInvocation.MyCommand.Path
$DevConfig = Join-Path $RepoRoot 'src\windows-dev-config\dev-config.ps1'
$Bootstrap = Join-Path $RepoRoot 'src\windows-dev-config\bootstrap.ps1'
# DryRun uses a throwaway state file so it never marks real steps done.
$StatePath = if ($DryRun) {
    Join-Path $env:TEMP 'devconfig-profile-dryrun-state.json'
} else {
    Join-Path $env:LOCALAPPDATA 'DevConfig\profile-state.json'
}
if ($DryRun -and (Test-Path -LiteralPath $StatePath)) { Remove-Item -LiteralPath $StatePath -Force }

New-Item -ItemType Directory -Path $LogDir -Force | Out-Null
New-Item -ItemType Directory -Path (Split-Path $StatePath) -Force | Out-Null

# --- State ---------------------------------------------------------------------

$script:state = @{}
if (Test-Path -LiteralPath $StatePath) {
    try {
        # -AsHashtable is pwsh7-only; convert PSCustomObject manually for 5.1.
        $raw = Get-Content -LiteralPath $StatePath -Raw | ConvertFrom-Json
        foreach ($p in $raw.PSObject.Properties) { $script:state[$p.Name] = $p.Value }
    } catch { $script:state = @{} }
}
function Save-ProfileState {
    $script:state | ConvertTo-Json | Set-Content -LiteralPath $StatePath -Encoding UTF8
}
function Test-StepDone([string]$Name) { return $script:state.ContainsKey($Name) -and $script:state[$Name] -eq 'done' }
function Set-StepDone([string]$Name) { $script:state[$Name] = 'done'; Save-ProfileState }
function Set-StepFailed([string]$Name) { $script:state[$Name] = 'failed'; Save-ProfileState }

# -OnlyLanguages 'a,b' arrives as one string; normalize to a list.
if ($OnlyLanguages.Count -gt 0) {
    $OnlyLanguages = @($OnlyLanguages | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ })
}

# --- Helpers -------------------------------------------------------------------

function Get-SHA256 {
    param([Parameter(Mandatory)] [string] $Path)
    try { return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash }
    catch { # Get-FileHash unavailable in restricted shells; use .NET.
        return ([Security.Cryptography.SHA256]::Create().ComputeHash([IO.File]::ReadAllBytes($Path)) |
            ForEach-Object { $_.ToString('x2') }) -join ''
    }
}

function Refresh-Path {
    $env:PATH = [Environment]::GetEnvironmentVariable('PATH', 'Machine') + ';' +
                [Environment]::GetEnvironmentVariable('PATH', 'User')
}

# Poll until $Command appears on PATH (winget's machine-PATH update can lag
# the install return). Returns $true when found.
function Wait-ForCommand {
    param([Parameter(Mandatory)] [string] $Command, [int] $Seconds = 10)
    for ($i = 0; $i -lt $Seconds; $i++) {
        Refresh-Path
        if (Get-Command $Command -ErrorAction SilentlyContinue) { return $true }
        Start-Sleep -Seconds 1
    }
    return $false
}

function Test-HostTool {
    # Reuse a tool already present on the host instead of downloading from 0.
    param([Parameter(Mandatory)] [string] $Command)
    $found = Get-Command $Command -ErrorAction SilentlyContinue
    if ($found) { Write-Host "  host tool reused: $Command ($($found.Source))"; return $true }
    return $false
}

# --- UI ------------------------------------------------------------------------

# Stage progress: counts done/skipped/failed as steps run.
$script:failed = [System.Collections.Generic.List[string]]::new()
$script:stepTotal = 0
$script:stepDone = 0

function Show-Header {
    param([string] $Title = 'dev-profile')
    Write-Host ""
    Write-Host "════════════════════════════════════════════════════════════" -ForegroundColor Cyan
    Write-Host "  $Title" -ForegroundColor Cyan
    Write-Host "════════════════════════════════════════════════════════════" -ForegroundColor Cyan
}

function Show-Progress {
    param(
        [Parameter(Mandatory)] [string] $Label,
        [Parameter(Mandatory)] [int] $Current,
        [Parameter(Mandatory)] [int] $Total,
        [string] $Status = ''
    )
    $pct = if ($Total -gt 0) { [int](100 * $Current / $Total) } else { 0 }
    $filled = [int]($pct / 4)
    $bar = ('█' * $filled).PadRight(25)
    $state = switch ($Status) {
        'done' { '[✓]' } 'skip' { '[=]' } 'fail' { '[✗]' } 'run' { '[▶]' } default { '[ ]' }
    }
    Write-Host ("  {0} {1,-28} [{2}] {3,3}%  {4}" -f $state, $Label, $bar, $pct, $Status) -ForegroundColor $(
        switch ($Status) { 'fail' { 'Red' } 'done' { 'Green' } 'run' { 'Yellow' } default { 'DarkGray' } })
    if ($Status -eq 'run') {
        Write-Progress -Activity "dev-profile" -Status $Label -PercentComplete $pct -Id 1
    } else {
        Write-Progress -Activity "dev-profile" -Completed -Id 1
    }
}

function Show-HealthReport {
    # Read-only diagnostics + improvement recommendations. Safe to run anytime.
    Refresh-Path
    $os = Get-CimInstance Win32_OperatingSystem
    Write-Host ""
    Write-Host "── Health report ──────────────────────────────────────────────" -ForegroundColor Cyan
    Write-Host ("  Host: {0} build {1} | RAM {2} GB | C: free {3} GB" -f $os.Caption, $os.BuildNumber, [math]::Round($os.TotalVisibleMemorySize/1MB), [math]::Round((Get-PSDrive C).Free/1GB, 1))
    $recs = @()
    $tools = @(
        @{ Name = 'pwsh'; Cmd = 'pwsh.exe' }, @{ Name = 'git'; Cmd = 'git.exe' },
        @{ Name = 'gh'; Cmd = 'gh.exe' }, @{ Name = 'node'; Cmd = 'node.exe' },
        @{ Name = 'python'; Cmd = 'python.exe' }, @{ Name = 'uv'; Cmd = 'uv.exe' },
        @{ Name = 'nvm'; Cmd = 'nvm.exe' }, @{ Name = 'dotnet'; Cmd = 'dotnet.exe' },
        @{ Name = 'go'; Cmd = 'go.exe' }, @{ Name = 'cargo'; Cmd = 'cargo.exe' },
        @{ Name = 'java'; Cmd = 'java.exe' }, @{ Name = 'php'; Cmd = 'php.exe' },
        @{ Name = 'nvim'; Cmd = 'nvim.exe' }, @{ Name = 'jq'; Cmd = 'jq.exe' },
        @{ Name = 'yq'; Cmd = 'yq.exe' }, @{ Name = '7z'; Cmd = '7z.exe' },
        @{ Name = 'make'; Cmd = 'make.exe' }, @{ Name = 'cmake'; Cmd = 'cmake.exe' },
        @{ Name = 'gcc'; Cmd = 'gcc.exe' }, @{ Name = 'g++'; Cmd = 'g++.exe' },
        @{ Name = 'rg'; Cmd = 'rg.exe' }, @{ Name = 'fd'; Cmd = 'fd.exe' },
        @{ Name = 'fzf'; Cmd = 'fzf.exe' }, @{ Name = 'bat'; Cmd = 'bat.exe' },
        @{ Name = 'eza'; Cmd = 'eza.exe' }, @{ Name = 'nc'; Cmd = 'nc.exe' },
        @{ Name = 'starship'; Cmd = 'starship.exe' }, @{ Name = 'opencode'; Cmd = 'opencode.exe' },
        @{ Name = 'claude'; Cmd = 'claude.exe' }, @{ Name = 'codex'; Cmd = 'codex.exe' },
        @{ Name = 'agy'; Cmd = 'agy.exe' }, @{ Name = 'copilot'; Cmd = 'copilot.exe' },
        @{ Name = 'az'; Cmd = 'az.cmd' }, @{ Name = 'docker'; Cmd = 'docker.exe' },
        @{ Name = 'sqlcmd'; Cmd = 'sqlcmd.exe' }, @{ Name = 'winget'; Cmd = 'winget.exe' },
        @{ Name = 'bun'; Cmd = 'bun.exe' }, @{ Name = 'uvx'; Cmd = 'uvx.exe' },
        @{ Name = 'llama-cli'; Cmd = 'llama-cli.exe' }, @{ Name = 'foundry'; Cmd = 'foundry.exe' }
    )
    $missing = @()
    foreach ($t in $tools) {
        if (-not (Get-Command $t.Cmd -ErrorAction SilentlyContinue)) { $missing += $t.Name }
    }
    if ($missing.Count) {
        Write-Host ("  ✗ Missing tools: {0}" -f ($missing -join ', ')) -ForegroundColor Red
        $recs += "Run `pwsh -File .\dev-profile.ps1` to install missing tools."
    } else {
        Write-Host "  ✓ All core tools present" -ForegroundColor Green
    }
    # IDE / unwanted leftovers
    if (Test-Path "$env:LOCALAPPDATA\Programs\Microsoft VS Code\Code.exe") {
        $recs += "VS Code detected - this profile is terminal-only; uninstall if unwanted."
    }
    if (Get-Command ollama -ErrorAction SilentlyContinue) {
        $recs += "Ollama detected - this profile uses llama.cpp instead; consider removing Ollama."
    }
    if (Test-Path "$env:USERPROFILE\Documents\PowerShell\Microsoft.PowerShell_profile.ps1") {
        if (-not (Select-String -Path "$env:USERPROFILE\Documents\PowerShell\Microsoft.PowerShell_profile.ps1" -Pattern 'starship init' -Quiet)) {
            $recs += "Starship init missing from pwsh profile - run dotfiles stage."
        }
    }
    $wslState = (wsl --list --verbose 2>$null | Select-Object -Skip 2 | Select-Object -First 1)
    if ($wslState -match 'Stopped') { $recs += "WSL Ubuntu is stopped - run 'wsl -d Ubuntu' when needed." }
    $stateCount = $script:state.Count
    Write-Host ("  State: {0} recorded step(s) in {1}" -f $stateCount, $StatePath)
    if ($stateCount -eq 0) { $recs += "No steps recorded yet - run the full profile." }
    if ($recs.Count) {
        Write-Host ""
        Write-Host "  Recommendations:" -ForegroundColor Yellow
        foreach ($r in $recs) { Write-Host "    ▸ $r" -ForegroundColor Yellow }
    } else {
        Write-Host "  ✓ No recommendations - system is healthy." -ForegroundColor Green
    }
    Write-Host "────────────────────────────────────────────────────────────────" -ForegroundColor Cyan
}

# --- Step runner ---------------------------------------------------------------

# Single execution path for every install step. Handles ListOnly/DryRun,
# state skipping, timing, logging, and failure recording.
function Invoke-ProfileStep {
    param(
        [Parameter(Mandatory)] [string] $Name,
        [Parameter(Mandatory)] [string] $Display,
        [Parameter(Mandatory)] [scriptblock] $Command,
        [object[]] $CommandArgs = @()
    )
    if ($ListOnly) {
        Write-Host ("  [plan] {0}  --  {1}" -f $Name, $Display)
        return
    }
    if (Test-StepDone $Name) {
        $script:stepDone++
        Show-Progress -Label $Name -Current $script:stepDone -Total $script:stepTotal -Status 'skip'
        return
    }
    Write-Host ""
    Write-Host "=== [$Name] ===" -ForegroundColor Cyan
    Write-Host "  $Display" -ForegroundColor DarkGray
    Show-Progress -Label $Name -Current $script:stepDone -Total $script:stepTotal -Status 'run'
    if ($DryRun) {
        Write-Host "  [dry-run] stubbed" -ForegroundColor Yellow
        Set-StepDone $Name
        $script:stepDone++
        Show-Progress -Label $Name -Current $script:stepDone -Total $script:stepTotal -Status 'done'
        return
    }
    $logFile = Join-Path $LogDir ("{0}-{1:yyyyMMdd-HHmmss}.log" -f ($Name -replace '[^a-zA-Z0-9]+', '-'), (Get-Date))
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    try {
        if ($CommandArgs.Count -gt 0) { & $Command @CommandArgs *>&1 | Tee-Object -FilePath $logFile }
        else { & $Command *>&1 | Tee-Object -FilePath $logFile }
        Set-StepDone $Name
        $script:stepDone++
        Show-Progress -Label $Name -Current $script:stepDone -Total $script:stepTotal -Status 'done'
        Write-Host ("[{0}] done in {1:N0}s  (log: {2})" -f $Name, $sw.Elapsed.TotalSeconds, $logFile) -ForegroundColor Green
    }
    catch {
        Set-StepFailed $Name
        $script:stepDone++
        Show-Progress -Label $Name -Current $script:stepDone -Total $script:stepTotal -Status 'fail'
        Write-Host ("[{0}] FAILED after {1:N0}s: {2}" -f $Name, $sw.Elapsed.TotalSeconds, $_.Exception.Message) -ForegroundColor Red
        Write-Host "  Full output: $logFile" -ForegroundColor Yellow
        $script:failed.Add($Name)
    }
    finally { $sw.Stop() }
}

# Plan-only validation: cheap, download-free check that a step *would* work.
# $Validator runs only in -PlanOnly mode; failures are recorded, not fatal.
function Invoke-PlanStep {
    param(
        [Parameter(Mandatory)] [string] $Name,
        [Parameter(Mandatory)] [string] $Display,
        [Parameter(Mandatory)] [scriptblock] $Validator,
        [object[]] $ValidatorArgs = @()
    )
    if ($ListOnly) {
        Write-Host ("  [plan] {0}  --  {1}" -f $Name, $Display)
        return
    }
    try {
        & $Validator @ValidatorArgs
        Write-Host "  [plan-ok] $Name" -ForegroundColor Green
    }
    catch {
        Write-Host "  [plan-FAILED] $Name : $($_.Exception.Message)" -ForegroundColor Red
        $script:failed.Add($Name)
    }
}

# --- Step wrappers (thin adapters over Invoke-ProfileStep / Invoke-PlanStep) --

function Invoke-IrmStep {
    param(
        [Parameter(Mandatory)] [string] $Name,
        [Parameter(Mandatory)] [string] $Url,
        [string[]] $Arguments = @()
    )
    Invoke-ProfileStep -Name $Name -Display "$Url $($Arguments -join ' ')" -Command {
        param($u, $a)
        $launcher = [scriptblock]::Create((irm $u -UseBasicParsing))
        & $launcher @a
    } -CommandArgs @($Url, $Arguments)
}

function Invoke-LocalWorkload {
    param(
        [Parameter(Mandatory)] [string] $Name,
        [Parameter(Mandatory)] [string] $Workload
    )
    Invoke-ProfileStep -Name $Name -Display "dev-config.ps1 -AllowUnsigned -Workload $Workload (unsigned, from clone)" -Command {
        param($dc, $wl)
        & $dc -AllowUnsigned -Workload $wl
    } -CommandArgs @($DevConfig, $Workload)
}

function Invoke-ScenarioStep {
    param(
        [Parameter(Mandatory)] [string] $Name,
        [Parameter(Mandatory)] [string] $Scenario,
        [string] $Backend = '',
        [switch] $RequireTriton
    )
    $displayArgs = @("src\Workloads\$Scenario\install.ps1")
    if ($Backend) { $displayArgs += "-Backend $Backend" }
    if ($RequireTriton) { $displayArgs += '-RequireTriton' }
    if ($PlanOnly) { $displayArgs += '-PlanOnly' }
    Invoke-ProfileStep -Name $Name -Display ($displayArgs -join ' ') -Command {
        param($install, $be, $rt, $pl)
        # GITHUB_TOKEN raises GitHub API limits for llama.cpp asset discovery.
        if (-not $env:GITHUB_TOKEN) {
            try { $env:GITHUB_TOKEN = (gh auth token 2>$null) } catch {}
        }
        $call = @{ PlanOnly = [bool]$pl }
        if ($be) { $call.Backend = $be }
        if ($rt) { $call.RequireTriton = $true }
        & $install @call
    } -CommandArgs @((Join-Path $RepoRoot "src\Workloads\$Scenario\install.ps1"), $Backend, [bool]$RequireTriton, [bool]$PlanOnly)
}

# Validate an engine workload definition without installing: loads the
# hashtable and confirms every phase file exists.
function Invoke-EngineWorkloadPlan {
    param(
        [Parameter(Mandatory)] [string] $Name,
        [Parameter(Mandatory)] [string] $Workload
    )
    Invoke-PlanStep -Name $Name -Display "validate workload definition '$Workload'" -Validator {
        param($wl)
        $path = Join-Path $RepoRoot "src\windows-dev-config\workloads\$wl.ps1"
        if (-not (Test-Path -LiteralPath $path)) { throw "Workload definition not found: $path" }
        $def = & $path -Action Full
        if (-not $def['Name'] -or -not $def['Phases']) { throw "Workload '$wl' did not return a valid definition." }
        foreach ($phase in $def['Phases']) {
            $phasePath = Join-Path $RepoRoot "src\windows-dev-config\steps\$($phase['File'])"
            if (-not (Test-Path -LiteralPath $phasePath)) { throw "Phase file missing for '$wl': $phasePath" }
        }
    } -ValidatorArgs @($Workload)
}

# Fetch-only check of a signed irm shim: download it, do not invoke.
function Invoke-IrmPlan {
    param(
        [Parameter(Mandatory)] [string] $Name,
        [Parameter(Mandatory)] [string] $Url
    )
    Invoke-PlanStep -Name $Name -Display "fetch $Url" -Validator {
        param($u)
        $launcher = irm $u -UseBasicParsing
        if (-not $launcher) { throw "Empty response from $u" }
    } -ValidatorArgs @($Url)
}

# --- PyTorch venv pip self-repair ----------------------------------------------
# The pytorch scenario creates a contained venv; a truncated pip install once
# left pip._internal.build_env missing. Repair before the scenario runs.
function Repair-PytorchVenvPip {
    $venvPy = Join-Path $env:LOCALAPPDATA 'DevConfig\pytorch\.venv\Scripts\python.exe'
    if (-not (Test-Path -LiteralPath $venvPy)) { return }
    $probe = & $venvPy -m pip --version 2>&1
    if ($LASTEXITCODE -eq 0) { return }
    Write-Host "  pytorch venv pip is broken; repairing via get-pip.py..." -ForegroundColor Yellow
    $getPip = Join-Path $env:TEMP 'get-pip.py'
    Invoke-WebRequest -Uri 'https://bootstrap.pypa.io/get-pip.py' -OutFile $getPip -UseBasicParsing
    & $venvPy $getPip --force-reinstall | Out-Null
    Remove-Item -LiteralPath $getPip -Force -ErrorAction SilentlyContinue
}

# --- 0. Bootstrap: pre-elementary tools only -----------------------------------
# The chain everything depends on. These are the ONLY real installs in
# -PlanOnly mode; every later stage is validated cheaply (definition load,
# shim fetch, or scenario -PlanOnly) so a fresh box verifies in minutes.

function Install-AppInstallerPinned {
    # Mirrors steps/_winget.ps1: same pinned release + SHA-256 hashes.
    $version = '1.29.380'
    $assets = @{
        'Microsoft.DesktopAppInstaller_8wekyb3d8bbwe.msixbundle' = '65DEA9C01CE08EE7B763366B27C0E651F97DB857C11CA9B9C301826C10092F2E'
        'DesktopAppInstaller_Dependencies.zip'                     = 'BA875AFE9D190F61218985AC0292A99D1DB710BF93E13C68944CA9D89F0D82D1'
    }
    if (Test-HostTool 'winget.exe') {
        $raw = (winget --version 2>$null | Out-String).Trim().TrimStart('v')
        $parsed = $null
        if ([version]::TryParse($raw, [ref]$parsed) -and $parsed -ge [version]$version) { return }
        Write-Host "  winget $raw present but below pinned $version; reinstalling."
    }
    $ProgressPreference = 'SilentlyContinue'
    try { [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12 } catch {}
    $dir = Join-Path ([IO.Path]::GetTempPath()) "DevConfig-Bootstrap-$([guid]::NewGuid().ToString('N'))"
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    try {
        foreach ($name in $assets.Keys) {
            $path = Join-Path $dir $name
            # Offline cache first: pre-downloaded, hash-verified files at
            # %LOCALAPPDATA%\DevConfig\cache (seeded by -SeedCacheOnly).
            $cached = Join-Path $env:LOCALAPPDATA "DevConfig\cache\$name"
            if (Test-Path -LiteralPath $cached) {
                Copy-Item -LiteralPath $cached -Destination $path -Force
                Write-Host "  Using cached $name"
            } else {
                Invoke-WebRequest -Uri "https://github.com/microsoft/winget-cli/releases/download/v$version/$name" `
                    -OutFile $path -UseBasicParsing -ErrorAction Stop
            }
            if ((Get-SHA256 $path) -ne $assets[$name]) {
                throw "SHA-256 mismatch for $name"
            }
        }
        $depsRoot = Join-Path $dir 'Dependencies'
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        [IO.Compression.ZipFile]::ExtractToDirectory((Join-Path $dir 'DesktopAppInstaller_Dependencies.zip'), $depsRoot)
        $arch = switch ([Environment]::GetEnvironmentVariable('PROCESSOR_ARCHITECTURE', 'Machine')) {
            'AMD64' { @('x64', 'x86') } 'ARM64' { @('arm64', 'x64', 'x86') } 'x86' { @('x86') }
            default { throw "Unsupported architecture: $($env:PROCESSOR_ARCHITECTURE)" }
        }
        $deps = @()
        foreach ($a in $arch) {
            $deps += @(Get-ChildItem -LiteralPath (Join-Path $depsRoot $a) -Filter '*.appx' -File | Select-Object -ExpandProperty FullName)
        }
        Add-AppxPackage -Path (Join-Path $dir 'Microsoft.DesktopAppInstaller_8wekyb3d8bbwe.msixbundle') `
            -DependencyPath $deps -ForceTargetApplicationShutdown -ErrorAction Stop
        Refresh-Path
        if (-not (Get-Command winget.exe -ErrorAction SilentlyContinue)) {
            throw 'winget.exe still not on PATH after App Installer install.'
        }
        Write-Host "  App Installer $version installed."
    } finally {
        Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue
    }
}

# Install a winget package, preferring a hash-verified cached installer
# under %LOCALAPPDATA%\DevConfig\cache\winget\<Id>\ (see -SeedCacheOnly),
# then falling back to winget. Host tools on PATH are reused as-is.
function Install-WingetPackage {
    param(
        [Parameter(Mandatory)] [string] $Id,
        [Parameter(Mandatory)] [string] $Command
    )
    Refresh-Path
    if (Test-HostTool $Command) { return }
    $cacheDir = Join-Path $env:LOCALAPPDATA "DevConfig\cache\winget\$Id"
    if (Test-Path -LiteralPath $cacheDir) {
        $file = Get-ChildItem -LiteralPath $cacheDir -File -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -match '\.(msixbundle|msix|exe|msi|zip)$' } | Select-Object -First 1
        if ($file) {
            $sidecar = "$($file.FullName).sha256"
            if (Test-Path -LiteralPath $sidecar) {
                $expected = (Get-Content -LiteralPath $sidecar -Raw).Split()[0].Trim().ToLowerInvariant()
                if ((Get-SHA256 $file.FullName).ToLowerInvariant() -ne $expected) {
                    Write-Host "  Cached $($file.Name) is corrupt/truncated (hash mismatch); falling back to winget." -ForegroundColor Yellow
                    $file = $null
                }
            }
            if ($file) {
                Write-Host "  Installing $Id from host cache: $($file.Name)"
                try {
                switch ($file.Extension.ToLowerInvariant()) {
                    '.msixbundle' { Add-AppxPackage -Path $file.FullName -ForceTargetApplicationShutdown -ErrorAction Stop }
                    '.msi' {
                        # 1618 = another installation is already in progress
                        # (a zombie msiexec from a prior step). Retry with
                        # backoff instead of failing the whole step.
                        $attempt = 0
                        do {
                            $attempt++
                            $p = Start-Process -FilePath 'msiexec.exe' -ArgumentList @('/i', "`"$($file.FullName)`"", '/qn', '/norestart') -PassThru
                            if (-not $p.WaitForExit(300000)) {
                                $p.Kill(); throw "msiexec for $Id timed out after 5 min."
                            }
                            if ($p.ExitCode -eq 1618 -and $attempt -lt 3) {
                                Write-Host "  msiexec busy (1618); retrying $Id in 15s (attempt $attempt/3)..." -ForegroundColor Yellow
                                Start-Sleep -Seconds 15
                            }
                        } while ($p.ExitCode -eq 1618 -and $attempt -lt 3)
                        if ($p.ExitCode -ne 0) { throw "msiexec for $Id failed (exit $($p.ExitCode))." }
                    }
                    '.exe' {
                        # Distinguish a bare portable binary (e.g. jq-windows-amd64.exe,
                        # yq_windows_amd64.exe) from an Inno setup (make-3.81.exe,
                        # Git-2.56.1.2-64-bit.exe). Portable binaries are named
                        # <tool>-windows-... or <tool>_windows_...; setups are
                        # <tool>-<version>.exe. Copy portable ones into a
                        # WinGet-Links-style dir on PATH.
                        if ($file.Name -match '(?i)-windows-|_windows_') {
                            $destDir = Join-Path $env:LOCALAPPDATA "DevConfig\bin"
                            New-Item -ItemType Directory -Force -Path $destDir | Out-Null
                            Copy-Item -LiteralPath $file.FullName -Destination (Join-Path $destDir $Command) -Force
                            $userPath = [Environment]::GetEnvironmentVariable('PATH', 'User')
                            if ($userPath -notlike "*$destDir*") {
                                [Environment]::SetEnvironmentVariable('PATH', "$userPath;$destDir", 'User')
                            }
                        } else {
                            $p = Start-Process -FilePath $file.FullName -ArgumentList @('/VERYSILENT', '/NORESTART', '/SP-') -PassThru
                            if (-not $p.WaitForExit(300000)) {
                                $p.Kill(); throw "Installer for $Id timed out after 5 min."
                            }
                            if ($p.ExitCode -ne 0) { throw "Installer for $Id failed (exit $($p.ExitCode))." }
                        }
                    }
                    '.zip' {
                        # Portable zip (e.g. opencode-windows-x64.zip): extract to
                        # %LOCALAPPDATA%\Programs\<Id> and put it on the user PATH.
                        $dest = Join-Path $env:LOCALAPPDATA "Programs\$Id"
                        New-Item -ItemType Directory -Force -Path $dest | Out-Null
                        Add-Type -AssemblyName System.IO.Compression.FileSystem -ErrorAction SilentlyContinue
                        [IO.Compression.ZipFile]::ExtractToDirectory($file.FullName, $dest)
                        $userPath = [Environment]::GetEnvironmentVariable('PATH', 'User')
                        if ($userPath -notlike "*$dest*") {
                            [Environment]::SetEnvironmentVariable('PATH', "$userPath;$dest", 'User')
                        }
                    }
                    default { throw "Unsupported cached installer type: $($file.Extension)" }
                }
                if (-not (Wait-ForCommand $Command)) {
                    Write-Warning "$Id installed from cache but $Command is not yet on PATH; a new terminal will see it."
                }
                return
                } catch {
                    Write-Host "  Cache install for $Id failed ($($_.Exception.Message)); falling back to winget." -ForegroundColor Yellow
                }
            }
        }
    }
    # User-scope packages cannot be installed from an elevated context
    # ("not permitted from an administrator context on packages installed
    # within the user scope"). Drop to a non-elevated child for those.
    $isAdmin = @([Security.Principal.WindowsIdentity]::GetCurrent().Groups |
        Where-Object { $_.Value -eq 'S-1-5-32-544' }).Count -gt 0
    if ($isAdmin) {
        $child = Start-Process -FilePath 'powershell.exe' -Credential $null -Wait -PassThru `
            -ArgumentList '-NoProfile', '-Command', "winget install --id '$Id' --scope user --source winget --silent --accept-package-agreements --accept-source-agreements --disable-interactivity"
        if ($child.ExitCode -ne 0) { throw "winget install $Id failed (exit $($child.ExitCode))." }
    } else {
        winget install --id $Id --scope user --source winget --silent `
            --accept-package-agreements --accept-source-agreements --disable-interactivity
        if ($LASTEXITCODE -ne 0) { throw "winget install $Id failed (exit $LASTEXITCODE)." }
    }
    if (-not (Wait-ForCommand $Command)) {
        # Some packages install into a WinGet\Packages dir without a Links
        # shim (e.g. PHP). Add the install location to the user PATH.
        $loc = ((winget show --id $Id --accept-source-agreements 2>&1 | Out-String) -split "`n") |
            Where-Object { $_ -match '^\s*Install Location:' } | Select-Object -First 1
        if ($loc) {
            $dir = ($loc -replace '^\s*Install Location:\s*', '').Trim()
            if (Test-Path -LiteralPath (Join-Path $dir $Command)) {
                $userPath = [Environment]::GetEnvironmentVariable('PATH', 'User')
                if ($userPath -notmatch [regex]::Escape($dir)) {
                    [Environment]::SetEnvironmentVariable('PATH', "$userPath;$dir", 'User')
                    $env:PATH = "$dir;$env:PATH"
                }
            }
        }
        if (-not (Get-Command $Command -ErrorAction SilentlyContinue)) {
            Write-Warning "$Id installed but $Command is not yet on PATH; a new terminal will see it."
        }
    }
}

# Seed the host cache once (host-side only): fetch installer URLs + SHA256
# from `winget show`, download resumably with curl, verify, store under
# %LOCALAPPDATA%\DevConfig\cache\winget\<Id>\. Sandboxes then install from
# the mapped cache instead of re-downloading on throttled egress.
function Seed-HostCache {
    param([string[]] $Ids = @('Microsoft.VCRedist.2015+.x64', 'Microsoft.VCRedist.2015+.x86', 'Microsoft.PowerShell', 'Git.Git', 'GitHub.cli', 'GitHub.Copilot', 'Anomaly.OpenCode', 'Microsoft.DotNet.SDK.10', 'Neovim.Neovim', 'jqlang.jq', 'mikefarah.yq', '7zip.7zip', 'GnuWin32.Make', 'Kitware.CMake'))
    $base = Join-Path $env:LOCALAPPDATA 'DevConfig\cache\winget'
    foreach ($id in $Ids) {
        $dir = Join-Path $base $id
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
        $info = winget show --id $id --accept-source-agreements 2>&1 | Out-String
        $urlLine = ($info -split "`n") | Where-Object { $_ -match '^\s*Installer Url:' } | Select-Object -First 1
        $shaLine = ($info -split "`n") | Where-Object { $_ -match '^\s*Installer SHA256:' } | Select-Object -First 1
        if (-not $urlLine -or -not $shaLine) { Write-Warning "Could not resolve installer for $id; skipping."; continue }
        $url = ($urlLine -replace '^\s*Installer Url:\s*', '').Trim()
        $sha = ($shaLine -replace '^\s*Installer SHA256:\s*', '').Trim().ToLowerInvariant()
        $fileName = [IO.Path]::GetFileName($url)
        $dest = Join-Path $dir $fileName
        if (-not (Test-Path -LiteralPath $dest)) {
            Write-Host "  seeding $id -> $fileName"
            & curl.exe -fsSL -C - --retry 5 --retry-delay 5 -o $dest $url
            if ($LASTEXITCODE -ne 0) { Write-Warning "curl failed for $id; will retry."; continue }
        }
        if ((Get-SHA256 $dest).ToLowerInvariant() -ne $sha) {
            Write-Warning "SHA256 mismatch for $id; removing."
            Remove-Item $dest -Force; continue
        }
        "$sha  $fileName" | Set-Content -LiteralPath "$dest.sha256" -Encoding ASCII
        Write-Host "  cached $id OK"
    }
}

# VC++ Redistributable (2015+ x64 + x86) is a prerequisite for native
# installers (CMake, MSYS2, pwsh on some images). No PATH binary exists,
# so check the uninstall registry first.
function Install-VCRedist {
    foreach ($arch in @('x64', 'x86')) {
        $key = "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\Microsoft Visual C++ 2022 Redistributable ($arch)"
        if (-not (Test-Path $key)) {
            $id = "Microsoft.VCRedist.2015+.$arch"
            $cacheDir = Join-Path $env:LOCALAPPDATA "DevConfig\cache\winget\$id"
            $file = $null
            if (Test-Path -LiteralPath $cacheDir) {
                $file = Get-ChildItem -LiteralPath $cacheDir -Filter 'VC_redist.*.exe' -File | Select-Object -First 1
            }
            if ($file) {
                Write-Host "  Installing $id from host cache: $($file.Name)"
                $ok = $false
                foreach ($attempt in 1..2) {
                    $p = Start-Process -FilePath $file.FullName -ArgumentList '/quiet', '/norestart' -PassThru
                    if (-not $p.WaitForExit(300000)) { $p.Kill(); Write-Warning "  VC Redist $arch attempt $attempt timed out; retrying."; continue }
                    if ($p.ExitCode -in 0, 3010, 1641) { $ok = $true; break }
                    if ($p.ExitCode -eq 1618) { Write-Warning "  VC Redist $arch busy (1618); retrying in 15s (attempt $attempt/2)..."; Start-Sleep -Seconds 15; continue }
                    throw "VC Redist $arch failed (exit $($p.ExitCode))."
                }
                if (-not $ok) { throw "VC Redist $arch failed after retries." }
            } else {
                winget install --id $id --scope machine --source winget --silent --accept-package-agreements --accept-source-agreements --disable-interactivity
                if ($LASTEXITCODE -ne 0) { throw "winget install $id failed (exit $LASTEXITCODE)." }
            }
        }
    }
}

function Invoke-Bootstrap {
    Install-AppInstallerPinned
    Install-VCRedist
    Install-WingetPackage -Id 'Microsoft.PowerShell' -Command 'pwsh.exe'
    Install-WingetPackage -Id 'Git.Git' -Command 'git.exe'
    Install-WingetPackage -Id 'GitHub.cli' -Command 'gh.exe'
    Install-WingetPackage -Id 'GitHub.Copilot' -Command 'copilot.exe'
}

# Add mapped host tool dirs to PATH (Windows Sandbox -UseHostTools).
# codex ships as codex-x86_64-pc-windows-msvc.exe; expose it as codex.exe.
function Enable-HostTools {
    foreach ($p in $HostToolPaths) {
        if (Test-Path -LiteralPath $p) { $env:PATH = "$p;$env:PATH" }
    }
    $codexExe = 'C:\host-tools\OpenAI.Codex_Microsoft.Winget.Source_8wekyb3d8bbwe\codex-x86_64-pc-windows-msvc.exe'
    if (Test-Path -LiteralPath $codexExe) {
        $shim = Join-Path $env:TEMP 'codex.exe'
        if (-not (Test-Path -LiteralPath $shim)) {
            Copy-Item -LiteralPath $codexExe -Destination $shim -Force
            $env:PATH = "$env:TEMP;$env:PATH"
        }
    }
    Write-Host "Host tools enabled: $($HostToolPaths.Count) directories on PATH" -ForegroundColor Cyan
}

# --- Meta modes (read-only / maintenance; exit before any install) -------------

# --- Step catalog ---------------------------------------------------------------
# Single source of truth for what runs, in order. Used for progress totals
# and by -ListOnly / -Status. $script:stepTotal is computed from this.
$script:catalog = @(
    'bootstrap', 'workstation-terminal-dev', 'azure-extensions', 'wsl-comfort', 'wsl-node', 'wsl-editor',
    'workload-typescript', 'workload-python', 'workload-dotnet',
    'workload-go', 'workload-java', 'workload-php', 'workload-winappcli',
    'workload-rust-cli', 'workload-powershell-cli', 'workload-sql-terminal',
    'ai-pytorch-cuda', 'ai-llama.cpp', 'ai-foundry', 'mcp',
    'terminal-tools', 'dotfiles'
)
$script:stepTotal = $script:catalog.Count

if ($Reset) {
    if (Test-Path -LiteralPath $StatePath) { Remove-Item -LiteralPath $StatePath -Force }
    Write-Host "State cleared: $StatePath" -ForegroundColor Green
    exit 0
}

if ($Status) {
    Refresh-Path
    Show-Header 'dev-profile status'
    Write-Host "  State file: $StatePath"
    $done = @($script:catalog | Where-Object { Test-StepDone $_ }).Count
    Write-Host ("  Progress: {0}/{1} steps done" -f $done, $script:catalog.Count) -ForegroundColor $(if ($done -eq $script:catalog.Count) { 'Green' } else { 'Yellow' })
    foreach ($name in $script:catalog) {
        $mark = if (Test-StepDone $name) { '[✓]' } elseif ($script:state.ContainsKey($name) -and $script:state[$name] -eq 'failed') { '[✗]' } else { '[ ]' }
        $val = if ($script:state.ContainsKey($name)) { $script:state[$name] } else { 'pending' }
        Write-Host ("  {0} {1,-28} {2}" -f $mark, $name, $val)
    }
    Show-HealthReport
    exit 0
}

# --- Preflight -----------------------------------------------------------------

if (-not $ListOnly -and -not $DryRun) {
    Write-Host "dev-profile preflight" -ForegroundColor Cyan
    $os = Get-CimInstance Win32_OperatingSystem
    if ([int]($os.BuildNumber) -lt 22000) { throw "Windows 11 (build >= 22000) required; found $($os.BuildNumber)." }
    $freeGB = [math]::Round((Get-PSDrive C).Free / 1GB, 1)
    Write-Host "  OS: $($os.Caption) build $($os.BuildNumber) | RAM: $([math]::Round($os.TotalVisibleMemorySize/1MB)) GB | C: free: ${freeGB} GB"
    if ($freeGB -lt 20) { Write-Warning "Less than 20 GB free on C:." }
    if (-not (Test-Path $DevConfig)) { throw "dev-config.ps1 not found at $DevConfig - run from the repo clone." }
    if (-not (Test-Path $Bootstrap)) { throw "bootstrap.ps1 not found at $Bootstrap." }
} else {
    Write-Host "dev-profile $(if ($ListOnly) { 'plan' } elseif ($DryRun) { 'dry-run' } else { 'plan-only' })" -ForegroundColor Cyan
}

if ($UseHostTools) { Enable-HostTools }

if ($SeedCacheOnly) {
    Write-Host "Seeding host cache under $env:LOCALAPPDATA\DevConfig\cache\winget\" -ForegroundColor Cyan
    Seed-HostCache
    Write-Host "Seed complete." -ForegroundColor Green
    exit 0
}

# --- 0. Bootstrap ----------------------------------------------------------------

if (-not $SkipBootstrap) {
    Invoke-ProfileStep -Name 'bootstrap' -Display 'App Installer (pinned) + pwsh 7 + git + gh + copilot' -Command { Invoke-Bootstrap }
} else { Write-Host "Skipping bootstrap per -SkipBootstrap" -ForegroundColor DarkGray }

if ($BootstrapOnly) {
    Write-Host "BootstrapOnly: bootstrap stage complete, exiting." -ForegroundColor Green
    exit 0
}

# --- 1. Workstation ------------------------------------------------------------

if (-not $SkipWorkstation) {
    if ($PlanOnly) { Invoke-EngineWorkloadPlan -Name 'workstation-terminal-dev' -Workload 'terminal-dev' }
    else { Invoke-LocalWorkload -Name 'workstation-terminal-dev' -Workload 'terminal-dev' }
}
else { Write-Host "Skipping workstation per -SkipWorkstation" -ForegroundColor DarkGray }

# --- 1b. Azure CLI extensions -----------------------------------------------------
# Azure CLI itself comes from the workstation stage (Microsoft.AzureCLI).
# Extensions are user-scoped and idempotent; installed after the CLI exists.
Invoke-ProfileStep -Name 'azure-extensions' -Display 'Azure CLI extensions (account, resource-graph, aks-preview)' -Command {
    if (-not (Get-Command az -ErrorAction SilentlyContinue)) {
        Write-Warning 'az not on PATH; skipping Azure CLI extensions.'
        return
    }
    foreach ($ext in @('account', 'resource-graph', 'aks-preview')) {
        $installed = az extension list --query "[?name=='$ext'].name" -o tsv 2>$null
        if ($installed -eq $ext) {
            Write-Host "  Azure extension $ext already installed"
            continue
        }
        Write-Host "  Installing Azure CLI extension: $ext"
        az extension add --name $ext --yes | Out-Null
        if ($LASTEXITCODE -ne 0) { throw "az extension add $ext failed (exit $LASTEXITCODE)." }
    }
}

# --- 2. WSL Comfort --------------------------------------------------------------

if (-not $SkipWslComfort) {
    if ($PlanOnly) { Invoke-IrmPlan -Name 'wsl-comfort' -Url 'https://aka.ms/devconfig/wsl-comfort/setup.ps1' }
    else { Invoke-IrmStep -Name 'wsl-comfort' -Url 'https://aka.ms/devconfig/wsl-comfort/setup.ps1' }
}
else { Write-Host "Skipping wsl-comfort per -SkipWslComfort" -ForegroundColor DarkGray }

# --- 2b. WSL Node.js ------------------------------------------------------------
# wsl-comfort doesn't install node; WSL tooling (nvm scripts, npm-based
# MCP servers) needs it. NodeSource LTS via apt.

if (-not $SkipWslNode) {
    Invoke-ProfileStep -Name 'wsl-node' -Display 'Node.js LTS in WSL (NodeSource)' -Command {
        if (-not (Get-Command wsl.exe -ErrorAction SilentlyContinue)) {
            Write-Warning 'wsl.exe not found; skipping WSL node install (install WSL first, then re-run).'
            return
        }
        $out = wsl -d Ubuntu -- bash -lc 'node --version 2>/dev/null || echo MISSING' 2>$null
        if ($out -match '^v\d') {
            Write-Host "  WSL node already present: $out"
            return
        }
        Write-Host '  Installing Node.js LTS in WSL via NodeSource...'
        wsl -d Ubuntu -- bash -c 'curl -fsSL https://deb.nodesource.com/setup_22.x | sudo -E bash - >/dev/null 2>&1 && sudo apt-get install -y nodejs >/dev/null 2>&1'
        $ver = wsl -d Ubuntu -- bash -lc 'node --version' 2>$null
        if ($ver -notmatch '^v\d') { throw 'WSL Node.js install failed.' }
        Write-Host "  WSL node installed: $ver"
    }
}
if (-not $SkipWslEditor) {
    Invoke-ProfileStep -Name 'wsl-editor' -Display 'Neovim + EDITOR in WSL' -Command {
        if (-not (Get-Command wsl.exe -ErrorAction SilentlyContinue)) {
            Write-Warning 'wsl.exe not found; skipping WSL editor install (install WSL first, then re-run).'
            return
        }
        $hasNvim = wsl -d Ubuntu -- bash -lc 'command -v nvim >/dev/null 2>&1 && echo YES || echo NO' 2>$null
        if ($hasNvim -notmatch 'YES') {
            Write-Host '  Installing Neovim in WSL via apt...'
            wsl -d Ubuntu -- bash -c 'sudo apt-get update -qq >/dev/null 2>&1 && sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq neovim >/dev/null 2>&1'
            $hasNvim = wsl -d Ubuntu -- bash -lc 'command -v nvim >/dev/null 2>&1 && echo YES || echo NO' 2>$null
            if ($hasNvim -notmatch 'YES') { throw 'WSL Neovim install failed.' }
        }
        $ver = wsl -d Ubuntu -- bash -lc 'nvim --version 2>/dev/null | head -1' 2>$null
        Write-Host "  WSL nvim present: $ver"
        # Set EDITOR/VISUAL in both shells (marker-gated, idempotent).
        # Set EDITOR/VISUAL in both shells (marker-gated, idempotent) and copy
        # the shared nvim config if absent (never clobber a user config).
        $init = Join-Path $PSScriptRoot 'src\dotfiles\init.lua'
        $wslInit = '/mnt/' + $init.Substring(0, 1).ToLower() + ($init.Substring(2) -replace '\\', '/')
        $setupScript = @"
if ! grep -q 'dev-profile editor' ~/.zshrc 2>/dev/null; then
  printf '%s\n' '# >>> dev-profile editor >>>' 'export EDITOR=nvim' 'export VISUAL=nvim' '# <<< dev-profile editor <<<' >> ~/.zshrc
fi
if ! grep -q 'dev-profile editor' ~/.bashrc 2>/dev/null; then
  printf '%s\n' '# >>> dev-profile editor >>>' 'export EDITOR=nvim' 'export VISUAL=nvim' '# <<< dev-profile editor <<<' >> ~/.bashrc
fi
if [ ! -f ~/.config/nvim/init.lua ] && [ -f '$wslInit' ]; then
  mkdir -p ~/.config/nvim && cp '$wslInit' ~/.config/nvim/init.lua
fi
"@
        wsl -d Ubuntu -- bash -c $setupScript 2>$null
        $editor = wsl -d Ubuntu -- bash -lc 'echo ${EDITOR:-unset}' 2>$null
        if ($editor -ne 'nvim') { Write-Warning "EDITOR is '$editor' in a new WSL shell (rc edit may need a new session)." }
    }
}

# --- 3. Languages ---------------------------------------------------------------

$allLanguages = @('typescript', 'python', 'dotnet', 'go', 'java', 'php', 'winappcli', 'rust', 'powershell')
$localAliases = @{ 'rust' = 'rust-cli'; 'powershell' = 'powershell-cli' }
$validNames = $allLanguages
$selected = if ($OnlyLanguages.Count -gt 0) { $OnlyLanguages } else { $validNames }

if (-not $SkipLanguages) {
    foreach ($wl in $selected) {
        if ($wl -notin $validNames) {
            Write-Warning "Unknown workload '$wl' - skipping. Valid: $($validNames -join ', ')"
            continue
        }
        $local = $localAliases[$wl]
        if ($PlanOnly) {
            if ($local) { Invoke-EngineWorkloadPlan -Name "workload-$local" -Workload $local }
            else { Invoke-IrmPlan -Name "workload-$wl" -Url "https://aka.ms/devconfig/$wl/setup.ps1" }
        } elseif ($local) {
            Invoke-LocalWorkload -Name "workload-$local" -Workload $local
        } else {
            Invoke-IrmStep -Name "workload-$wl" -Url "https://aka.ms/devconfig/$wl/setup.ps1"
        }
    }
}
else { Write-Host "Skipping language workloads per -SkipLanguages" -ForegroundColor DarkGray }

# --- 4. SQL (terminal-only) ------------------------------------------------------

if (-not $SkipSql) {
    if ($PlanOnly) { Invoke-EngineWorkloadPlan -Name 'workload-sql-terminal' -Workload 'sql-terminal' }
    else { Invoke-LocalWorkload -Name 'workload-sql-terminal' -Workload 'sql-terminal' }
}
else { Write-Host "Skipping sql per -SkipSql" -ForegroundColor DarkGray }

# --- 5. AI -----------------------------------------------------------------------
# Ollama excluded per user preference.

if (-not $SkipAi) {
    if (-not $PlanOnly) { Repair-PytorchVenvPip }
    Invoke-ScenarioStep -Name 'ai-pytorch-cuda' -Scenario 'pytorch' -Backend $AiBackend -RequireTriton
    Invoke-ScenarioStep -Name 'ai-llama.cpp' -Scenario 'llama.cpp'
    Invoke-ScenarioStep -Name 'ai-foundry' -Scenario 'foundry'
}
else { Write-Host "Skipping AI workloads per -SkipAi" -ForegroundColor DarkGray }

# --- 6. MCP / OpenCode -----------------------------------------------------------
# Host-reuse applies: if opencode.exe is already on PATH it is reused, and an
# existing ~/.config/opencode/opencode.json is never clobbered unless -ForceMcp.

if (-not $SkipMcp) {
    Invoke-ProfileStep -Name 'mcp' -Display 'OpenCode CLI (Anomaly.OpenCode) + MCP template' -Command {
        Install-WingetPackage -Id 'Anomaly.OpenCode' -Command 'opencode.exe'
        $template = Join-Path $RepoRoot 'src\opencode\opencode.template.json'
        if (-not (Test-Path -LiteralPath $template)) { throw "MCP template not found: $template" }
        $cfgDir = Join-Path $env:USERPROFILE '.config\opencode'
        $cfgPath = Join-Path $cfgDir 'opencode.json'
        New-Item -ItemType Directory -Path $cfgDir -Force | Out-Null
        if ((Test-Path -LiteralPath $cfgPath) -and -not $ForceMcp) {
            Write-Host "  opencode.json exists; keeping user config (use -ForceMcp to overwrite)." -ForegroundColor Yellow
        } else {
            if (Test-Path -LiteralPath $cfgPath) {
                Copy-Item -LiteralPath $cfgPath -Destination "$cfgPath.bak" -Force
            }
            $tpl = Get-Content -LiteralPath $template -Raw | ConvertFrom-Json
            # Substitute %USERPROFILE% placeholders. Escape backslashes first:
            # inserting a raw C:\Users\... path into JSON text would produce
            # invalid escapes (e.g. \U) and break the config.
            $escapedProfile = $env:USERPROFILE -replace '\\', '\\\\'
            $json = ($tpl | ConvertTo-Json -Depth 20).Replace('%USERPROFILE%', $escapedProfile)
            $json | Set-Content -LiteralPath $cfgPath -Encoding UTF8
            Write-Host "  wrote $cfgPath (template)"
        }
        $binDir = Join-Path $env:USERPROFILE '.local\bin'
        New-Item -ItemType Directory -Path $binDir -Force | Out-Null
        Write-Host "  local bin dir ready: $binDir"
        # browse MCP server: standalone binary in ~/.local/bin. The opencode
        # installer is a signed irm shim (opencode.ai/browse/install.ps1).
        $browseExe = Join-Path $binDir 'browse.exe'
        if (-not (Test-Path -LiteralPath $browseExe)) {
            Write-Host '  Installing browse (opencode.ai/browse/install.ps1, 60s timeout)...'
            try {
                $browseScript = Join-Path ([IO.Path]::GetTempPath()) 'browse-install.ps1'
                Invoke-WebRequest -Uri 'https://opencode.ai/browse/install.ps1' -OutFile $browseScript -UseBasicParsing -TimeoutSec 60 -ErrorAction Stop
                # The installer blocks up to 90s waiting for a browser
                # connection. browse.exe is installed before that wait, so
                # run the installer in a child process and stop it after 30s
                # (the connection step is optional and user-driven).
                $browseProc = Start-Process -FilePath 'powershell.exe' -ArgumentList @(
                    '-NoProfile', '-ExecutionPolicy', 'Bypass', '-Command', ". '$browseScript'"
                ) -PassThru -NoNewWindow
                if (-not $browseProc.WaitForExit(30000)) {
                    $browseProc.Kill()
                    Write-Host '  browse installed; skipping optional browser-connection wait.'
                }
                if (-not (Test-Path -LiteralPath $browseExe)) {
                    Write-Warning 'browse.exe not found after install; the browse MCP server will not start.'
                }
            } catch {
                Write-Warning "browse install failed (non-fatal): $($_.Exception.Message)"
            }
        } else { Write-Host '  browse.exe already installed.' }
        # Other servers are npx/uvx (auto-download) or remote URLs - no
        # global npm installs are required by the template.
    }
}
else { Write-Host "Skipping mcp per -SkipMcp" -ForegroundColor DarkGray }

# --- 7. Terminal tools -----------------------------------------------------------
# Essentials for terminal-only coding that the stock workstation doesn't
# install. Each goes through Install-WingetPackage (host reuse / cache first).

if (-not $SkipTerminalTools) {
    Invoke-ProfileStep -Name 'terminal-tools' -Display 'Neovim, jq, yq, 7-Zip, Make, CMake, MSYS2 + gcc' -Command {
        Install-WingetPackage -Id 'Neovim.Neovim'    -Command 'nvim.exe'
        Install-WingetPackage -Id 'jqlang.jq'        -Command 'jq.exe'
        Install-WingetPackage -Id 'mikefarah.yq'     -Command 'yq.exe'
        Install-WingetPackage -Id '7zip.7zip'        -Command '7z.exe'
        Install-WingetPackage -Id 'GnuWin32.Make'     -Command 'make.exe'
        Install-WingetPackage -Id 'Kitware.CMake'     -Command 'cmake.exe'
        Install-WingetPackage -Id 'Winix.NetCat'      -Command 'nc.exe'
        # MSYS2: bash.exe on PATH is the WSL alias, so check the MSYS2
        # install path directly, not Get-Command.
        if (-not (Test-Path 'C:\msys64\usr\bin\bash.exe')) {
            Install-WingetPackage -Id 'MSYS2.MSYS2' -Command 'pacman.exe'
        }
        # MSYS2 shell alone has no gcc - install the mingw64 toolchain.
        $gcc = 'C:\msys64\mingw64\bin\gcc.exe'
        if ((Test-Path 'C:\msys64\usr\bin\bash.exe') -and -not (Test-Path $gcc)) {
            Write-Host '  Installing MSYS2 mingw64 gcc toolchain via pacman...'
            & 'C:\msys64\usr\bin\bash.exe' -lc 'pacman -S --noconfirm --needed mingw-w64-x86_64-gcc mingw-w64-x86_64-make' | Out-Null
            if (-not (Test-Path $gcc)) { throw 'MSYS2 gcc install failed.' }
        }
        if (Test-Path $gcc) {
            $up = [Environment]::GetEnvironmentVariable('PATH', 'User')
            if ($up -notmatch [regex]::Escape('C:\msys64\mingw64\bin')) {
                [Environment]::SetEnvironmentVariable('PATH', "$up;C:\msys64\mingw64\bin", 'User')
                $env:PATH = "C:\msys64\mingw64\bin;$env:PATH"
            }
            Write-Host '  MSYS2 gcc toolchain ready.'
        }
    }
}
else { Write-Host "Skipping terminal-tools per -SkipTerminalTools" -ForegroundColor DarkGray }

# --- 8. Dotfiles -----------------------------------------------------------------
# Managed configs for this PC, merged (never clobbered): profile markers are
# replaced in place, everything else in the user's files is preserved.

function Invoke-Dotfiles {
    $src = Join-Path $RepoRoot 'src\dotfiles'
    $docs = [Environment]::GetFolderPath('MyDocuments')
    # pwsh 7 profile (merge managed block, keep intelligent-terminal block)
    $pwshProfile = Join-Path $docs 'PowerShell\Microsoft.PowerShell_profile.ps1'
    New-Item -ItemType Directory -Path (Split-Path $pwshProfile) -Force | Out-Null
    Merge-ManagedProfile -Target $pwshProfile -Template (Join-Path $src 'Microsoft.PowerShell_profile.ps1')
    # PS 5.1 profile
    $ps51Profile = Join-Path $docs 'WindowsPowerShell\Microsoft.PowerShell_profile.ps1'
    New-Item -ItemType Directory -Path (Split-Path $ps51Profile) -Force | Out-Null
    Merge-ManagedProfile -Target $ps51Profile -Template (Join-Path $src 'WindowsPowerShell_profile.ps1')
    # gitconfig (append missing keys only)
    Sync-GitConfig -Template (Join-Path $src 'gitconfig') -Target (Join-Path $env:USERPROFILE '.gitconfig')
    # Copy-if-absent configs: starship, .wslconfig, nvim init.lua
    Copy-IfAbsent -Source (Join-Path $src 'starship.toml') -Target (Join-Path $env:USERPROFILE '.config\starship.toml') -Label 'starship.toml'
    Copy-IfAbsent -Source (Join-Path $src 'wslconfig') -Target (Join-Path $env:USERPROFILE '.wslconfig') -Label '.wslconfig'
    Copy-IfAbsent -Source (Join-Path $src 'init.lua') -Target (Join-Path $env:USERPROFILE '.config\nvim\init.lua') -Label 'nvim init.lua'
    # Global gitignore (referenced by gitconfig excludesfile)
    $gitIgnore = Join-Path $env:USERPROFILE '.config\git\ignore.global'
    if (-not (Test-Path -LiteralPath $gitIgnore)) {
        New-Item -ItemType Directory -Path (Split-Path $gitIgnore) -Force | Out-Null
        @('# Global git ignores - managed by dev-profile dotfiles', '.DS_Store', 'Thumbs.db', '*.tmp', '*.log', 'devconfig-tally.json', '*.bak') |
            Set-Content -LiteralPath $gitIgnore -Encoding UTF8
        Write-Host "  global gitignore written"
    } else { Write-Host "  global gitignore exists; keeping user config" }
}

function Copy-IfAbsent {
    param([Parameter(Mandatory)] [string] $Source, [Parameter(Mandatory)] [string] $Target, [string] $Label = '')
    if (-not (Test-Path -LiteralPath $Target)) {
        New-Item -ItemType Directory -Path (Split-Path $Target) -Force | Out-Null
        Copy-Item -LiteralPath $Source -Destination $Target -Force
        Write-Host "  $Label written"
    } else { Write-Host "  $Label exists; keeping user config" }
}

# Merge a managed profile template into an existing profile: the template
# replaces the file, but any intelligent-terminal managed block found in the
# existing file is preserved verbatim (IT auto-generates it; the template
# already contains an equivalent block, so this is a safety net).
function Merge-ManagedProfile {
    param([Parameter(Mandatory)] [string] $Target, [Parameter(Mandatory)] [string] $Template)
    $tpl = Get-Content -LiteralPath $Template -Raw
    if (-not (Test-Path -LiteralPath $Target)) {
        Set-Content -LiteralPath $Target -Value $tpl -Encoding UTF8
        Write-Host "  profile written: $Target"
        return
    }
    $existing = Get-Content -LiteralPath $Target -Raw
    if ($existing -eq $tpl) { Write-Host "  profile up to date: $Target"; return }
    # Preserve the intelligent-terminal block from the existing file if the
    # template's copy differs (IT may have bumped the shell-integration version).
    $itLines = @()
    $inBlock = $false
    foreach ($line in ($existing -split "`r?`n")) {
        if ($line -match '^# >>> intelligent-terminal') { $inBlock = $true }
        if ($inBlock) { $itLines += $line }
        if ($line -match '^# <<< intelligent-terminal') { $inBlock = $false }
    }
    $newContent = $tpl
    if ($itLines.Count -gt 0) {
        $tplItLines = @()
        $inBlock = $false
        foreach ($line in ($tpl -split "`r?`n")) {
            if ($line -match '^# >>> intelligent-terminal') { $inBlock = $true }
            if ($inBlock) { $tplItLines += $line }
            if ($line -match '^# <<< intelligent-terminal') { $inBlock = $false }
        }
        if (($tplItLines -join "`n") -ne ($itLines -join "`n")) {
            # Replace the template's IT block with the live one.
            $lines = [System.Collections.Generic.List[string]]::new()
            $inBlock = $false
            foreach ($line in ($tpl -split "`r?`n")) {
                if ($line -match '^# >>> intelligent-terminal') {
                    $lines.AddRange([string[]]$itLines)
                    $inBlock = $true
                    continue
                }
                if ($inBlock) {
                    if ($line -match '^# <<< intelligent-terminal') { $inBlock = $false }
                    continue
                }
                $lines.Add($line)
            }
            $newContent = $lines -join "`r`n"
        }
    }
    if ($newContent -ne $existing) {
        Set-Content -LiteralPath $Target -Value $newContent -Encoding UTF8
        Write-Host "  profile updated: $Target"
    } else { Write-Host "  profile up to date: $Target" }
}

# Apply missing gitconfig keys from the template without clobbering user
# values. A key already set (e.g. [user] name/email, [core] editor) is left
# alone; a missing key inside an existing section is appended under that
# section; a missing section is appended wholesale.
function Sync-GitConfig {
    param([Parameter(Mandatory)] [string] $Template, [Parameter(Mandatory)] [string] $Target)
    $tpl = Get-Content -LiteralPath $Template -Raw
    if (-not (Test-Path -LiteralPath $Target)) {
        Set-Content -LiteralPath $Target -Value $tpl -Encoding UTF8
        Write-Host "  .gitconfig written"
        return
    }
    $existing = Get-Content -LiteralPath $Target -Raw
    $lines = [System.Collections.Generic.List[string]]::new()
    foreach ($l in ($existing -split "`r?`n")) { $lines.Add($l) }
    # Parse template into ordered key/value entries with their section.
    $tplEntries = @()
    $section = $null
    foreach ($line in ($tpl -split "`r?`n")) {
        if ($line -match '^\[(.+)\]') { $section = $Matches[1] }
        elseif ($line -match '^\s*(\w+)\s*=\s*(.+?)\s*$' -and $section) {
            $tplEntries += @{ Section = $section; Key = $Matches[1]; Value = $Matches[2] }
        }
    }
    # Index existing keys by section+key (case-insensitive).
    $present = @{}
    $cur = $null
    foreach ($line in ($existing -split "`r?`n")) {
        if ($line -match '^\[(.+)\]') { $cur = $Matches[1] }
        elseif ($cur -and $line -match '^\s*(\w+)\s*=') { $present["$cur.$($Matches[1])".ToLowerInvariant()] = $true }
    }
    $added = 0
    foreach ($e in $tplEntries) {
        if ($present["$($e.Section).$($e.Key)".ToLowerInvariant()]) { continue }
        $header = "[$($e.Section)]"
        $idx = $lines.IndexOf($header)
        if ($idx -lt 0) {
            # Whole section missing: append it at the end.
            $lines.Add('')
            $lines.Add($header)
            $lines.Add("`t$($e.Key) = $($e.Value)")
            $added++
        } else {
            # Insert under the existing section header.
            $lines.Insert($idx + 1, "`t$($e.Key) = $($e.Value)")
            $added++
        }
        $present["$($e.Section).$($e.Key)".ToLowerInvariant()] = $true
    }
    if ($added -gt 0) {
        Set-Content -LiteralPath $Target -Value ($lines -join "`r`n") -Encoding UTF8
        Write-Host "  .gitconfig: added $added managed key(s)"
    } else { Write-Host "  .gitconfig up to date" }
}

if (-not $SkipDotfiles) {
    Invoke-ProfileStep -Name 'dotfiles' -Display 'pwsh 7 + PS 5.1 profiles, gitconfig, starship, .wslconfig, nvim' -Command { Invoke-Dotfiles }
}
else { Write-Host "Skipping dotfiles per -SkipDotfiles" -ForegroundColor DarkGray }

# --- Summary ---------------------------------------------------------------------

Write-Host ""
if ($ListOnly) {
    Write-Host "ListOnly: no steps executed. State file: $StatePath" -ForegroundColor Green
    exit 0
}
if ($DryRun) {
    Write-Host "DryRun complete - all steps stubbed as done in $StatePath" -ForegroundColor Green
    exit 0
}
if ($PlanOnly) {
    if ($script:failed.Count -gt 0) {
        Write-Host "PLAN-ONLY FAILED:" -ForegroundColor Red
        $script:failed | ForEach-Object { Write-Host "  - $_" -ForegroundColor Red }
        exit 1
    }
    Write-Host "PLAN-ONLY OK - bootstrap installed; all other stages validated without downloads." -ForegroundColor Green
    Write-Host "Re-run without -PlanOnly for the full install." -ForegroundColor Yellow
    exit 0
}
if ($script:failed.Count -gt 0) {
    Write-Host "PROFILE FINISHED WITH FAILURES:" -ForegroundColor Red
    $script:failed | ForEach-Object { Write-Host "  - $_" -ForegroundColor Red }
    Write-Host "Re-run this script to retry; completed steps are skipped via $StatePath" -ForegroundColor Yellow
    exit 1
}
else {
    Show-Header 'dev-profile complete'
    Write-Host "All steps succeeded." -ForegroundColor Green
    Write-Host "Open a NEW terminal afterwards so PATH/profile changes apply."
    Show-HealthReport
}
