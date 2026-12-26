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

  Resume: completed steps are recorded in profile-state.json and skipped on
  re-run. After a reboot or interruption just run the script again.

  Dry run: -ListOnly prints the step plan without executing anything.
  -DryRun executes orchestration but stubs every installer (no downloads).
  -PlanOnly installs ONLY the pre-elementary bootstrap (App Installer + pwsh
  + git + gh + copilot), then validates every other step cheaply: engine
  workload definitions load, irm shims are fetched, AI scenarios run with
  -PlanOnly. No language/AI downloads. Fast from-zero verification.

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
    # Install only the pre-elementary bootstrap, then validate all other
    # steps without downloading (plan-only). Fast from-zero verification.
    [switch] $PlanOnly,
    # Run only the pre-elementary bootstrap stage, then exit.
    [switch] $BootstrapOnly,
    # Skip the pre-elementary bootstrap stage.
    [switch] $SkipBootstrap,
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

# Plan-only validation of an engine workload definition (no installs):
# loads the hashtable and confirms every phase file exists.
function Invoke-EngineWorkloadPlan {
    param(
        [Parameter(Mandatory)] [string] $Name,
        [Parameter(Mandatory)] [string] $Workload
    )
    if ($ListOnly) {
        Write-Host ("  [plan] {0}  --  validate workload definition '{1}'" -f $Name, $Workload)
        return
    }
    $path = Join-Path $RepoRoot "src\windows-dev-config\workloads\$Workload.ps1"
    if (-not (Test-Path -LiteralPath $path)) { throw "Workload definition not found: $path" }
    $def = & $path -Action Full
    if (-not $def['Name'] -or -not $def['Phases']) { throw "Workload '$Workload' did not return a valid definition." }
    foreach ($phase in $def['Phases']) {
        $phasePath = Join-Path $RepoRoot "src\windows-dev-config\steps\$($phase['File'])"
        if (-not (Test-Path -LiteralPath $phasePath)) { throw "Phase file missing for '$Workload': $phasePath" }
    }
    Write-Host "  [plan-ok] $Name  ($($def['Name']) - $($def['Phases'].Count) phases)" -ForegroundColor Green
}

# Plan-only check of a signed irm shim: fetch only, do not invoke.
function Invoke-IrmPlan {
    param(
        [Parameter(Mandatory)] [string] $Name,
        [Parameter(Mandatory)] [string] $Url
    )
    if ($ListOnly) {
        Write-Host ("  [plan] {0}  --  fetch $Url" -f $Name)
        return
    }
    $launcher = irm $Url -UseBasicParsing
    Write-Host "  [plan-ok] $Name  fetched $($launcher.Length) bytes from $Url" -ForegroundColor Green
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
            # %LOCALAPPDATA%\DevConfig\cache (sandbox tests seed this).
            $cached = Join-Path $env:LOCALAPPDATA "DevConfig\cache\$name"
            if (Test-Path -LiteralPath $cached) {
                Copy-Item -LiteralPath $cached -Destination $path -Force
                Write-Host "  Using cached $name"
            } else {
                Invoke-WebRequest -Uri "https://github.com/microsoft/winget-cli/releases/download/v$version/$name" `
                    -OutFile $path -UseBasicParsing -ErrorAction Stop
            }
            if ((Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash -ne $assets[$name]) {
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
        # Refresh PATH for this session.
        $env:PATH = [Environment]::GetEnvironmentVariable('PATH', 'Machine') + ';' + [Environment]::GetEnvironmentVariable('PATH', 'User')
        if (-not (Get-Command winget.exe -ErrorAction SilentlyContinue)) {
            throw 'winget.exe still not on PATH after App Installer install.'
        }
        Write-Host "  App Installer $version installed."
    } finally {
        Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue
    }
}

function Test-HostTool {
    # Reuse a tool already present on the host instead of downloading from 0.
    # In Windows Sandbox the host tools are not visible; this is a no-op there.
    param([Parameter(Mandatory)] [string] $Command)
    $found = Get-Command $Command -ErrorAction SilentlyContinue
    if ($found) { Write-Host "  host tool reused: $Command ($($found.Source))"; return $true }
    return $false
}

function Install-WingetPackage {
    param(
        [Parameter(Mandatory)] [string] $Id,
        [Parameter(Mandatory)] [string] $Command
    )
    if (Test-HostTool $Command) { return }
    winget install --id $Id --source winget --silent `
        --accept-package-agreements --accept-source-agreements --disable-interactivity
    if ($LASTEXITCODE -ne 0) { throw "winget install $Id failed (exit $LASTEXITCODE)." }
    # PATH may need refreshing for this session. Poll briefly: winget's
    # machine-PATH update can lag the install return.
    for ($i = 0; $i -lt 10; $i++) {
        $env:PATH = [Environment]::GetEnvironmentVariable('PATH', 'Machine') + ';' + [Environment]::GetEnvironmentVariable('PATH', 'User')
        if (Get-Command $Command -ErrorAction SilentlyContinue) { break }
        Start-Sleep -Seconds 1
    }
    if (-not (Get-Command $Command -ErrorAction SilentlyContinue)) {
        Write-Warning "$Id installed but $Command is not yet on PATH; a new terminal will see it."
    }
}

function Invoke-BootstrapStage {
    if ($ListOnly) {
        Write-Host "  [plan] bootstrap  --  App Installer (pinned) + pwsh 7 + git + gh + copilot"
        return
    }
    if ($DryRun) {
        Write-Host "  [dry-run] bootstrap stubbed" -ForegroundColor Yellow
        return
    }
    Write-Host ""
    Write-Host "=== [bootstrap] ===" -ForegroundColor Cyan
    Write-Host "  Pre-elementary chain: App Installer (pinned 1.29.380) + pwsh + git + gh + copilot"
    Install-AppInstallerPinned
    Install-WingetPackage -Id 'Microsoft.PowerShell' -Command 'pwsh.exe'
    Install-WingetPackage -Id 'Git.Git' -Command 'git.exe'
    Install-WingetPackage -Id 'GitHub.cli' -Command 'gh.exe'
    Install-WingetPackage -Id 'GitHub.Copilot' -Command 'copilot.exe'
    Write-Host "[bootstrap] done" -ForegroundColor Green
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
    Write-Host "dev-profile $(if($ListOnly){'plan'}elseif($PlanOnly){'plan-only'}else{'dry-run'})" -ForegroundColor Cyan
}

# --- 0. Bootstrap ----------------------------------------------------------------

if (-not $SkipBootstrap) {
    Invoke-BootstrapStage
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

# --- 2. WSL Comfort --------------------------------------------------------------

if (-not $SkipWslComfort) {
    if ($PlanOnly) { Invoke-IrmPlan -Name 'wsl-comfort' -Url 'https://aka.ms/devconfig/wsl-comfort/setup.ps1' }
    else { Invoke-IrmStep -Name 'wsl-comfort' -Url 'https://aka.ms/devconfig/wsl-comfort/setup.ps1' }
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
    Write-Host "PROFILE COMPLETE - all steps succeeded." -ForegroundColor Green
    Write-Host "Open a NEW terminal afterwards so PATH/profile changes apply."
}
