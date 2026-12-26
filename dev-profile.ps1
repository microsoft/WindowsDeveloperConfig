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
    [switch] $SkipMcp,
    # Overwrite an existing opencode.json with the template (default: keep).
    [switch] $ForceMcp,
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
    # Seed %LOCALAPPDATA%\DevConfig\cache\winget\ with host installers
    # (resumable, hash-verified) and exit. Sandboxes then install from cache.
    [switch] $SeedCacheOnly,
    # Windows Sandbox host sharing: host tool directories are mapped
    # read-only (C:\host-tools, C:\host-git, C:\host-python, C:\host-node,
    # C:\host-pwsh). Skip any install whose tool is already present via
    # those mappings. No downloads for shared tools.
    [switch] $UseHostTools,
    # Host-tool directories to add to PATH when -UseHostTools is set.
    # Defaults assume the sandbox mapping layout from hostshare.wsb.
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

# Cache-first installer: if a hash-verified installer for $Id exists under
# %LOCALAPPDATA%\DevConfig\cache\winget\<Id>\, install it directly instead
# of downloading from 0. Seed the cache on the host with Seed-HostCache.
function Install-FromCache {
    param(
        [Parameter(Mandatory)] [string] $Id,
        [Parameter(Mandatory)] [string] $Command
    )
    $cacheDir = Join-Path $env:LOCALAPPDATA "DevConfig\cache\winget\$Id"
    if (-not (Test-Path -LiteralPath $cacheDir)) { return $false }
    $files = Get-ChildItem -LiteralPath $cacheDir -File -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -match '\.(msixbundle|msix|exe|msi)$' }
    if (-not $files) { return $false }
    $file = $files[0]
    # Verify against the .sha256 sidecar when present.
    $sidecar = "$($file.FullName).sha256"
    if (Test-Path -LiteralPath $sidecar) {
        $expected = (Get-Content -LiteralPath $sidecar -Raw).Split()[0].Trim().ToLowerInvariant()
        $actual = (Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256).Hash.ToLowerInvariant()
        if ($actual -ne $expected) { throw "Cached installer hash mismatch for $Id ($($file.Name))." }
    }
    Write-Host "  Installing $Id from host cache: $($file.Name)"
    switch ($file.Extension.ToLowerInvariant()) {
        '.msixbundle' { Add-AppxPackage -Path $file.FullName -ForceTargetApplicationShutdown -ErrorAction Stop }
        '.msi' {
            $p = Start-Process -FilePath 'msiexec.exe' -ArgumentList @('/i', "`"$($file.FullName)`"", '/qn', '/norestart') -Wait -PassThru
            if ($p.ExitCode -ne 0) { throw "msiexec for $Id failed (exit $($p.ExitCode))." }
        }
        '.exe' {
            $p = Start-Process -FilePath $file.FullName -ArgumentList @('/VERYSILENT', '/NORESTART', '/SP-') -Wait -PassThru
            if ($p.ExitCode -ne 0) { throw "Installer for $Id failed (exit $($p.ExitCode))." }
        }
    }
    return $true
}

# Seed the host cache once (host-side only): fetch installer URLs + SHA256
# from `winget show`, download resumably with curl, verify, store under
# %LOCALAPPDATA%\DevConfig\cache\winget\<Id>\. Sandboxes then install from
# the mapped cache instead of re-downloading on throttled egress.
function Seed-HostCache {
    param([string[]] $Ids = @('Microsoft.PowerShell', 'Git.Git', 'GitHub.cli', 'GitHub.Copilot', 'Anomaly.OpenCode', 'Microsoft.DotNet.SDK.10'))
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
        # Get-FileHash may be unavailable in restricted shells; fall back to .NET.
        try { $actual = (Get-FileHash -LiteralPath $dest -Algorithm SHA256).Hash.ToLowerInvariant() }
        catch { $actual = ([Security.Cryptography.SHA256]::Create().ComputeHash([IO.File]::ReadAllBytes($dest)) | ForEach-Object { $_.ToString('x2') }) -join '' }
        if ($actual -ne $sha) { Write-Warning "SHA256 mismatch for $id (got $actual, want $sha); removing."; Remove-Item $dest -Force; continue }
        "$sha  $fileName" | Set-Content -LiteralPath "$dest.sha256" -Encoding ASCII
        Write-Host "  cached $id OK"
    }
}

function Install-WingetPackage {
    param(
        [Parameter(Mandatory)] [string] $Id,
        [Parameter(Mandatory)] [string] $Command
    )
    if (Test-HostTool $Command) { return }
    if (Install-FromCache -Id $Id -Command $Command) {
        # Refresh PATH and poll like the winget path below.
        for ($i = 0; $i -lt 10; $i++) {
            $env:PATH = [Environment]::GetEnvironmentVariable('PATH', 'Machine') + ';' + [Environment]::GetEnvironmentVariable('PATH', 'User')
            if (Get-Command $Command -ErrorAction SilentlyContinue) { return }
            Start-Sleep -Seconds 1
        }
        Write-Warning "$Id installed from cache but $Command is not yet on PATH; a new terminal will see it."
        return
    }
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

# --- UseHostTools: add host-shared tool dirs to PATH ------------------------------

if ($UseHostTools) {
    foreach ($p in $HostToolPaths) {
        if (Test-Path -LiteralPath $p) {
            $env:PATH = "$p;$env:PATH"
        }
    }
    # codex ships as codex-x86_64-pc-windows-msvc.exe; expose it as codex.exe.
    $codexDir = 'C:\host-tools\OpenAI.Codex_Microsoft.Winget.Source_8wekyb3d8bbwe'
    $codexExe = Join-Path $codexDir 'codex-x86_64-pc-windows-msvc.exe'
    if (Test-Path -LiteralPath $codexExe) {
        $shim = Join-Path $env:TEMP 'codex.exe'
        if (-not (Test-Path -LiteralPath $shim)) {
            # Copy (not symlink: mapped folders are read-only) for PATH lookup.
            Copy-Item -LiteralPath $codexExe -Destination $shim -Force
            $env:PATH = "$env:TEMP;$env:PATH"
        }
    }
    Write-Host "Host tools enabled: $($HostToolPaths.Count) directories on PATH" -ForegroundColor Cyan
}

# --- Seed cache (host-side only) ---------------------------------------------------

if ($SeedCacheOnly) {
    Write-Host "Seeding host cache under $env:LOCALAPPDATA\DevConfig\cache\winget\" -ForegroundColor Cyan
    Seed-HostCache
    Write-Host "Seed complete." -ForegroundColor Green
    exit 0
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

# --- 6. MCP / OpenCode ----------------------------------------------------------
# Host-reuse applies: if opencode.exe is already on PATH it is reused, and an
# existing ~/.config/opencode/opencode.json is never clobbered unless -ForceMcp.

function Invoke-McpStage {
    if ($ListOnly) {
        Write-Host "  [plan] mcp  --  OpenCode CLI (Anomaly.OpenCode) + 17 MCP servers (template)"
        return
    }
    if ($DryRun) {
        Write-Host "  [dry-run] mcp stubbed" -ForegroundColor Yellow
        return
    }
    if (Test-StepDone 'mcp') {
        Write-Host "  = mcp  already done (state file), skipping" -ForegroundColor DarkGray
        return
    }
    Write-Host ""
    Write-Host "=== [mcp] ===" -ForegroundColor Cyan
    Write-Host "  OpenCode CLI + MCP servers (host tools reused when present)"
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    try {
        $logFile = Join-Path $LogDir ("mcp-{0:yyyyMMdd-HHmmss}.log" -f (Get-Date))
        # Install OpenCode CLI via winget (host reuse inside Install-WingetPackage).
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
            # Substitute %USERPROFILE% placeholders.
            $json = $tpl | ConvertTo-Json -Depth 20
            $json = $json.Replace('%USERPROFILE%', $env:USERPROFILE)
            $json | Set-Content -LiteralPath $cfgPath -Encoding UTF8
            Write-Host "  wrote $cfgPath (template)"
        }
        # Local bins directory for browse.exe / hf.exe (installed separately).
        $binDir = Join-Path $env:USERPROFILE '.local\bin'
        New-Item -ItemType Directory -Path $binDir -Force | Out-Null
        Write-Host "  local bin dir ready: $binDir"
        Set-StepDone 'mcp'
        Write-Host ("[mcp] done in {0:N0}s" -f $sw.Elapsed.TotalSeconds) -ForegroundColor Green
    }
    catch {
        Set-StepFailed 'mcp'
        Write-Host ("[mcp] FAILED after {0:N0}s: {1}" -f $sw.Elapsed.TotalSeconds, $_.Exception.Message) -ForegroundColor Red
        $script:failed.Add('mcp')
    }
    finally { $sw.Stop() }
}

# --- 5. AI -----------------------------------------------------------------------

if (-not $SkipAi) {
    Invoke-ScenarioStep -Name 'ai-pytorch-cuda' -Scenario 'pytorch' -Backend $AiBackend -RequireTriton
    Invoke-ScenarioStep -Name 'ai-llama.cpp' -Scenario 'llama.cpp'
    Invoke-ScenarioStep -Name 'ai-foundry' -Scenario 'foundry'
}
else { Write-Host "Skipping AI workloads per -SkipAi" -ForegroundColor DarkGray }

# --- 6. MCP -----------------------------------------------------------------------

if (-not $SkipMcp) {
    Invoke-McpStage
}
else { Write-Host "Skipping mcp per -SkipMcp" -ForegroundColor DarkGray }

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
