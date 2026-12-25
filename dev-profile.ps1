<#
.SYNOPSIS
  dev-profile.ps1 - one-command full terminal-only dev profile for this PC.

.DESCRIPTION
  Consolidated installer built on microsoft/WindowsDeveloperConfig. No IDEs:
  no VS Code, no Visual Studio, no Oh My Posh. Starship prompt instead.

  Stages (each idempotent, state-tracked in profile-state.json):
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

  Resume: completed steps are recorded in profile-state.json and skipped on
  re-run. After a reboot or interruption just run the script again.

  Dry run: -ListOnly prints the step plan without executing anything.
  -DryRun executes orchestration but stubs every installer (no downloads).

  Custom engine pieces live in this clone (unsigned dev path):
    src/windows-dev-config/workloads/{terminal-dev,powershell-cli,rust-cli,sql-terminal}.ps1
    src/windows-dev-config/steps/{starship,rust-gnu}.ps1
#>
[CmdletBinding()]
param(
    [switch] $SkipWorkstation,
    [switch] $SkipWslComfort,
    [switch] $SkipLanguages,
    [switch] $SkipAi,
    [switch] $SkipSql,
    # Comma-separated subset of language workload names
    # (typescript,python,dotnet,go,java,php,winappcli,rust,powershell).
    [string[]] $OnlyLanguages = @(),
    # Print the step plan and exit. No installs, no elevation.
    [switch] $ListOnly,
    # Run orchestration with every installer stubbed (no downloads/elevation).
    [switch] $DryRun,
    # PyTorch CUDA backend for the pytorch scenario.
    [ValidateSet('Auto', 'CPU', 'CUDA', 'ROCm', 'XPU')] [string] $AiBackend = 'CUDA',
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
    try { $script:state = Get-Content -LiteralPath $StatePath -Raw | ConvertFrom-Json -AsHashtable } catch { $script:state = @{} }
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

# --- Step runner ---------------------------------------------------------------

$script:failed = [System.Collections.Generic.List[string]]::new()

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
        Write-Host ("  = {0}  already done (state file), skipping" -f $Name) -ForegroundColor DarkGray
        return
    }
    Write-Host ""
    Write-Host "=== [$Name] ===" -ForegroundColor Cyan
    Write-Host "  $Display" -ForegroundColor DarkGray
    if ($DryRun) {
        Write-Host "  [dry-run] stubbed" -ForegroundColor Yellow
        Set-StepDone $Name
        return
    }
    $logFile = Join-Path $LogDir ("{0}-{1:yyyyMMdd-HHmmss}.log" -f ($Name -replace '[^a-zA-Z0-9]+', '-'), (Get-Date))
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    try {
        if ($CommandArgs.Count -gt 0) { & $Command @CommandArgs *>&1 | Tee-Object -FilePath $logFile }
        else { & $Command *>&1 | Tee-Object -FilePath $logFile }
        Set-StepDone $Name
        Write-Host ("[{0}] done in {1:N0}s  (log: {2})" -f $Name, $sw.Elapsed.TotalSeconds, $logFile) -ForegroundColor Green
    }
    catch {
        Set-StepFailed $Name
        Write-Host ("[{0}] FAILED after {1:N0}s: {2}" -f $Name, $sw.Elapsed.TotalSeconds, $_.Exception.Message) -ForegroundColor Red
        Write-Host "  Full output: $logFile" -ForegroundColor Yellow
        $script:failed.Add($Name)
    }
    finally { $sw.Stop() }
}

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
    $displayArgs = @("-Scenario $Scenario")
    if ($Backend) { $displayArgs += "-AiBackend $Backend" }
    if ($RequireTriton) { $displayArgs += '-RequireTriton' }
    Invoke-ProfileStep -Name $Name -Display "bootstrap.ps1 $($displayArgs -join ' ')" -Command {
        param($bs, $sc, $be, $rt)
        $argList = @('-Scenario', $sc)
        if ($be) { $argList += @('-AiBackend', $be) }
        if ($rt) { $argList += '-RequireTriton' }
        # GITHUB_TOKEN raises GitHub API limits for llama.cpp asset discovery.
        if (-not $env:GITHUB_TOKEN) {
            try { $env:GITHUB_TOKEN = (gh auth token 2>$null) } catch {}
        }
        & $bs @argList
    } -CommandArgs @($Bootstrap, $Scenario, $Backend, [bool]$RequireTriton)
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
    Repair-PytorchVenvPip
} else {
    Write-Host "dev-profile $(if($ListOnly){'plan'}else{'dry-run'})" -ForegroundColor Cyan
}

# --- 1. Workstation ------------------------------------------------------------

if (-not $SkipWorkstation) {
    Invoke-LocalWorkload -Name 'workstation-terminal-dev' -Workload 'terminal-dev'
}
else { Write-Host "Skipping workstation per -SkipWorkstation" -ForegroundColor DarkGray }

# --- 2. WSL Comfort --------------------------------------------------------------

if (-not $SkipWslComfort) {
    Invoke-IrmStep -Name 'wsl-comfort' -Url 'https://aka.ms/devconfig/wsl-comfort/setup.ps1'
}
else { Write-Host "Skipping wsl-comfort per -SkipWslComfort" -ForegroundColor DarkGray }

# --- 3. Languages ---------------------------------------------------------------

$allLanguages = @('typescript', 'python', 'dotnet', 'go', 'java', 'php', 'winappcli')
$localAliases = @{ 'rust' = 'rust-cli'; 'powershell' = 'powershell-cli' }
$validNames = @($allLanguages + $localAliases.Keys)
$selected = if ($OnlyLanguages.Count -gt 0) { $OnlyLanguages } else { $validNames }

if (-not $SkipLanguages) {
    foreach ($wl in $selected) {
        if ($wl -notin $validNames) {
            Write-Warning "Unknown workload '$wl' - skipping. Valid: $($validNames -join ', ')"
            continue
        }
        $local = $localAliases[$wl]
        if ($local) {
            Invoke-LocalWorkload -Name "workload-$local" -Workload $local
        } else {
            Invoke-IrmStep -Name "workload-$wl" -Url "https://aka.ms/devconfig/$wl/setup.ps1"
        }
    }
}
else { Write-Host "Skipping language workloads per -SkipLanguages" -ForegroundColor DarkGray }

# --- 4. SQL (terminal-only) ------------------------------------------------------

if (-not $SkipSql) {
    Invoke-LocalWorkload -Name 'workload-sql-terminal' -Workload 'sql-terminal'
}
else { Write-Host "Skipping sql per -SkipSql" -ForegroundColor DarkGray }

# --- 5. AI -----------------------------------------------------------------------

if (-not $SkipAi) {
    Invoke-ScenarioStep -Name 'ai-pytorch-cuda' -Scenario 'pytorch' -Backend $AiBackend -RequireTriton
    Invoke-ScenarioStep -Name 'ai-llama.cpp' -Scenario 'llama.cpp'
    Invoke-ScenarioStep -Name 'ai-foundry' -Scenario 'foundry'
}
else { Write-Host "Skipping AI workloads per -SkipAi" -ForegroundColor DarkGray }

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
if ($script:failed.Count -gt 0) {
    Write-Host "PROFILE FINISHED WITH FAILURES:" -ForegroundColor Red
    $script:failed | ForEach-Object { Write-Host "  - $_" -ForegroundColor Red }
    Write-Host "Re-run this script to retry; completed steps are skipped via $StatePath" -ForegroundColor Yellow
    exit 1
}
else {
    Write-Host "PROFILE COMPLETE - all steps succeeded." -ForegroundColor Green
    Write-Host "Open a NEW terminal afterwards so PATH/profile changes apply."
}
