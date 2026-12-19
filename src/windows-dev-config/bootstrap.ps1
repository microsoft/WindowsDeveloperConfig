<#
.SYNOPSIS
  Fetches the Calm OS developer workstation setup and starts it.

.DESCRIPTION
  Run from the web:

      irm https://raw.githubusercontent.com/microsoft/WindowsDeveloperConfig/main/src/windows-dev-config/bootstrap.ps1 | iex

  Elevates, verifies Microsoft signatures, and installs the repository-root release
  under %ProgramData%\CalmOS with Administrator/SYSTEM write access.
  Files stay on disk for helper loading and reboot resume.
  Production requests process-scoped RemoteSigned. -AllowUnsigned uses src/ without
  signature checks or execution-policy changes.

  To select a branch, tag, or full 40-character commit SHA:

      & ([scriptblock]::Create((irm <url>))) -Ref 'v1.2.3'

  To apply one workload from definitions.json instead of the full Windows Dev Config setup:

      & ([scriptblock]::Create((irm <url>))) -Workload winui

  To leave out settings, steps, or packages, pass their ids (comma-separated or as an array):

      & ([scriptblock]::Create((irm <url>))) -Action Full -Skip registry-system/Sudo,fonts/CascadiaDefaultFont,Microsoft.AzureCLI

  Setup finishes everything that doesn't need a restart first. When something, such as WSL, still
  needs one, it asks "Restart now? [Y/n]" if someone is at the console; otherwise it reports exit
  code 3010. Either way, after the restart run the same command again; it picks up where it left off.
  Callers that handle the restart themselves pass -NoRestart, which never restarts or asks. To let
  setup restart and resume by itself, as for VMs and labs, pass -RestartWhenNeeded or set
  $env:DEVCONFIG_RESTART_WHEN_NEEDED = '1' before a short-link one-liner:

      & ([scriptblock]::Create((irm <url>))) -RestartWhenNeeded

  To run a standalone AI installer with its verified dependencies:

      & ([scriptblock]::Create((irm <url>))) -Scenario cuda

  Tools that run the unsigned source copy can pin what it downloads instead. -PayloadSha256 takes the SHA-256 of
  bootstrap.ps1 and steps/_security.ps1 as fetched, and digests of the setup tree in the -Ref archive and, for
  -Scenario, of its Workloads tree; setup stops before running anything that doesn't match.
  src/tools/get-payload-digests.ps1 prints the value for a commit:

      & ([scriptblock]::Create($pinnedBootstrap)) -Ref <commit> -AllowUnsigned -PayloadSha256 'bootstrap.ps1=<sha256>,steps/_security.ps1=<sha256>,tree=<sha256>,workloads=<sha256>'
#>

[CmdletBinding()]
param(
    [string] $Ref = 'main',
    [string] $InstallRoot,
    [switch] $AllowUnsigned,
    [switch] $NoLaunch,
    [ValidateSet('Full', 'Partial', 'Uninstall')] [string] $Action = 'Full',
    [ValidatePattern('^[a-z0-9]+(-[a-z0-9]+)*$')] [string] $Workload = 'devconfig',
    [ValidateSet('', 'local-ai', 'pytorch', 'cuda', 'rocm', 'intel-ai', 'llama.cpp', 'ollama', 'foundry')] [string] $Scenario = '',
    [ValidateSet('Auto', 'CPU', 'CUDA', 'ROCm', 'XPU')] [string] $AiBackend = 'Auto',
    [ValidateSet('None', 'LlamaCpp', 'Ollama', 'Foundry')] [string] $AiRuntime = 'None',
    [switch] $RequireTriton,
    [switch] $PlanOnly,
    [string] $ReportRoot,
    [switch] $Progress,
    [switch] $NoWait,
    [string[]] $Skip,
    [switch] $RestartWhenNeeded,
    [switch] $NoRestart,
    [string[]] $PayloadSha256
)

function Invoke-CalmOsBootstrap {
    [CmdletBinding()]
    param(
        [string] $Ref = 'main',
        [string] $InstallRoot,
        [switch] $AllowUnsigned,
        [switch] $NoLaunch,
        [ValidateSet('Full', 'Partial', 'Uninstall')] [string] $Action = 'Full',
        [ValidatePattern('^[a-z0-9]+(-[a-z0-9]+)*$')] [string] $Workload = 'devconfig',
        [ValidateSet('', 'local-ai', 'pytorch', 'cuda', 'rocm', 'intel-ai', 'llama.cpp', 'ollama', 'foundry')] [string] $Scenario = '',
        [ValidateSet('Auto', 'CPU', 'CUDA', 'ROCm', 'XPU')] [string] $AiBackend = 'Auto',
        [ValidateSet('None', 'LlamaCpp', 'Ollama', 'Foundry')] [string] $AiRuntime = 'None',
        [switch] $RequireTriton,
        [switch] $PlanOnly,
        [string] $ReportRoot,
        [switch] $Progress,
        [switch] $NoWait,
        [string[]] $Skip,
        [switch] $RestartWhenNeeded,
        [switch] $NoRestart,
        [string[]] $PayloadSha256
    )

    $ErrorActionPreference = 'Stop'
    Set-StrictMode -Version Latest

    # Elevated setup loads modules only from admin-owned folders: never the user's Documents or an inherited path,
    # which a standard user could fill. Listing this edition's folders first also keeps the other edition's out.
    # .NET calls only: no cmdlet runs (or is looked up on PATH or the old module path) before the reset, and the folders
    # come from Windows, not from environment variables the user can set.
    $env:PSModulePath = [string]::Join(';', [string[]]@(
        [IO.Path]::Combine($PSHOME, 'Modules')
        if ($PSVersionTable.PSEdition -eq 'Core') { [IO.Path]::Combine([Environment]::GetFolderPath('ProgramFiles'), 'PowerShell', 'Modules') }
        [IO.Path]::Combine([Environment]::GetFolderPath('ProgramFiles'), 'WindowsPowerShell', 'Modules')
        [IO.Path]::Combine([Environment]::GetFolderPath('System'), 'WindowsPowerShell', 'v1.0', 'Modules')
    ))

    # Keep this helper identical to steps/_retry.ps1; bootstrap must work on its own.
    function Invoke-DevConfigWebRequest {
        param(
            [Parameter(Mandatory)] [hashtable] $Parameters
        )

        $waited = 0.0
        for ($attempt = 1; $attempt -le 4; $attempt++) {
            try {
                return Invoke-WebRequest @Parameters -UseBasicParsing -ErrorAction Stop
            } catch {
                $response = $null
                $networkFailure = $false
                for ($exception = $_.Exception; $null -ne $exception; $exception = $exception.InnerException) {
                    if ($exception -is [Security.Authentication.AuthenticationException]) { throw }
                    if ($exception.PSObject.Properties['Response'] -and $null -ne $exception.Response) {
                        $response = $exception.Response
                    }
                    if ($exception -is [Net.WebException]) {
                        $networkFailure = $exception.Status.ToString() -in @(
                            'Timeout', 'ConnectFailure', 'ConnectionClosed', 'KeepAliveFailure',
                            'NameResolutionFailure', 'ProxyNameResolutionFailure', 'ReceiveFailure', 'SendFailure'
                        )
                    } elseif ($exception.GetType().FullName -in @(
                        'System.Net.Http.HttpRequestException', 'System.Net.Http.HttpIOException',
                        'System.Threading.Tasks.TaskCanceledException', 'System.TimeoutException'
                    )) {
                        $networkFailure = $true
                    }
                }
                $status = if ($null -ne $response) { [int]$response.StatusCode } else { 0 }
                if ($attempt -eq 4 -or
                    ($status -ne 0 -and $status -notin @(408, 429, 500, 502, 503, 504)) -or
                    ($status -eq 0 -and -not $networkFailure)) {
                    throw
                }

                $retryAfter = $null
                if ($null -ne $response) {
                    if ($response.Headers -is [Net.WebHeaderCollection]) {
                        $retryAfter = $response.Headers['Retry-After']
                    } elseif ($response.Headers.Contains('Retry-After')) {
                        $retryAfter = @($response.Headers.GetValues('Retry-After'))[0]
                    }
                }
                $serverDelay = 0.0
                $date = [DateTimeOffset]::MinValue
                if ($retryAfter -match '^\d+$') {
                    if (-not [double]::TryParse($retryAfter, [Globalization.NumberStyles]::None,
                            [Globalization.CultureInfo]::InvariantCulture, [ref]$serverDelay)) { throw }
                } elseif ($retryAfter -and [DateTimeOffset]::TryParse($retryAfter,
                        [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AssumeUniversal, [ref]$date)) {
                    $serverDelay = [Math]::Max(0, [Math]::Ceiling(($date - [DateTimeOffset]::UtcNow).TotalSeconds))
                } elseif ($retryAfter) {
                    Write-Verbose 'Ignoring an invalid Retry-After header.'
                }

                $backoff = 5 * [Math]::Pow(2, $attempt - 1)
                $delay = [Math]::Max($backoff, $serverDelay)
                $remaining = 120 - $waited
                if ($delay -gt $remaining) {
                    Write-Host '  Download retry wait exceeds the remaining two-minute budget.' -ForegroundColor DarkYellow
                    throw
                }
                $jitterMilliseconds = [int][Math]::Floor([Math]::Min($backoff, $remaining - $delay) * 1000)
                $milliseconds = [int]($delay * 1000) + (Get-Random -Minimum 0 -Maximum ($jitterMilliseconds + 1))
                Write-Host "  Download attempt $attempt failed; retrying in $([Math]::Round($milliseconds / 1000, 1))s." -ForegroundColor DarkYellow
                Start-Sleep -Milliseconds $milliseconds
                $waited += $milliseconds / 1000
            }
        }
    }

    # Keep these helpers identical to steps/_pwsh-bootstrap.ps1; bootstrap must work on its own.
    # Program Files folders from Windows itself, not from environment variables the user can set. A 32-bit process also
    # gets the native folder from the 64-bit registry view.
    function Get-DevConfigProgramFilesRoots {
        $native = $null
        try {
            $key = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine, [Microsoft.Win32.RegistryView]::Registry64)
            $native = $key.OpenSubKey('SOFTWARE\Microsoft\Windows\CurrentVersion').GetValue('ProgramFilesDir')
        } catch {
            $native = $null
        }
        $roots = [Collections.Generic.List[string]]::new()
        foreach ($root in @($native, [Environment]::GetFolderPath('ProgramFiles'), [Environment]::GetFolderPath('ProgramFilesX86'))) {
            if ($root -and -not $roots.Contains($root.TrimEnd('\'))) { $roots.Add($root.TrimEnd('\')) }
        }
        return $roots.ToArray()
    }

    function Get-DevConfigPwshExe {
        # Setup runs this host elevated, so only admin-owned installs count: the MSI under Program Files or the Store
        # package under Program Files\WindowsApps. A pwsh.exe on PATH, or a running copy anywhere else, could be one a
        # standard user put there.
        $roots = @(Get-DevConfigProgramFilesRoots)
        $isTrusted = {
            param([string] $Path)
            $full = [IO.Path]::GetFullPath($Path)
            foreach ($root in $roots) {
                if ($full.StartsWith("$root\PowerShell\7\", [StringComparison]::OrdinalIgnoreCase) -or
                    $full.StartsWith("$root\WindowsApps\Microsoft.PowerShell_", [StringComparison]::OrdinalIgnoreCase)) {
                    return $true
                }
            }
            return $false
        }

        if ($PSVersionTable.PSEdition -eq 'Core' -and $PSVersionTable.PSVersion.Major -ge 7) {
            $candidate = Join-Path $PSHOME 'pwsh.exe'
            if ((& $isTrusted $candidate) -and (Test-Path -LiteralPath $candidate -PathType Leaf)) { return $candidate }
        }

        foreach ($root in $roots) {
            $candidate = Join-Path $root 'PowerShell\7\pwsh.exe'
            if (Test-Path -LiteralPath $candidate -PathType Leaf) { return $candidate }
        }

        if (Get-Command 'Get-AppxPackage' -ErrorAction SilentlyContinue) {
            foreach ($package in @(Get-AppxPackage -Name Microsoft.PowerShell -ErrorAction Stop |
                Sort-Object { [version]$_.Version } -Descending)) {
                if (-not $package.InstallLocation -or ([version]$package.Version).Major -lt 7) { continue }
                $candidate = Join-Path $package.InstallLocation 'pwsh.exe'
                if ((& $isTrusted $candidate) -and (Test-Path -LiteralPath $candidate -PathType Leaf)) { return $candidate }
            }
        }

        return $null
    }

    # -PayloadSha256 pins every download that runs, for callers that can't rely on Microsoft signatures (-AllowUnsigned):
    # bootstrap.ps1 and steps/_security.ps1 as fetched, and the setup tree in the -Ref archive, plus its Workloads tree for
    # -Scenario. src/tools/get-payload-digests.ps1 prints the value for a commit. The UAC launcher gets copies of these helpers.
    function ConvertFrom-CalmOsPayloadSha256 {
        param(
            [AllowEmptyCollection()] [AllowEmptyString()] [string[]] $Value
        )

        $digests = @{}
        $entries = @($Value | ForEach-Object { "$_" -split ',' } | ForEach-Object { $_.Trim() })
        if (@($entries | Where-Object { $_ }).Count -eq 0) { $entries = @() }
        foreach ($entry in $entries) {
            if ($entry -cnotmatch '^(bootstrap\.ps1|steps/_security\.ps1|tree|workloads)=([0-9a-fA-F]{64})$') {
                throw "'$entry' is not a -PayloadSha256 entry. Use bootstrap.ps1=<sha256>,steps/_security.ps1=<sha256>,tree=<sha256>, and workloads=<sha256> for -Scenario."
            }
            if ($digests.ContainsKey($Matches[1])) {
                throw "-PayloadSha256 names $($Matches[1]) twice."
            }
            $digests[$Matches[1]] = $Matches[2].ToLowerInvariant()
        }
        foreach ($name in @('bootstrap.ps1', 'steps/_security.ps1', 'tree')) {
            if (-not $digests.ContainsKey($name)) {
                throw "-PayloadSha256 has no digest for $name. Pass bootstrap.ps1, steps/_security.ps1 and tree."
            }
        }
        return $digests
    }

    function Get-CalmOsSha256 {
        param(
            [Parameter(Mandatory)] [AllowEmptyCollection()] [byte[]] $Bytes
        )

        $sha256 = [Security.Cryptography.SHA256]::Create()
        try {
            return [BitConverter]::ToString($sha256.ComputeHash($Bytes)).Replace('-', '').ToLowerInvariant()
        } finally {
            $sha256.Dispose()
        }
    }

    function Assert-CalmOsPayloadSha256 {
        param(
            [Parameter(Mandatory)] [hashtable] $Digests,
            [Parameter(Mandatory)] [string] $Name,
            [Parameter(Mandatory)] [string] $Actual
        )

        if ($Actual -cne $Digests[$Name]) {
            throw "The downloaded $Name doesn't match -PayloadSha256 (expected $($Digests[$Name]), got $Actual). Setup was not started."
        }
    }

    # The tree digest is sha256sum's format: one "<sha256>  <path>`n" line per file, with lowercase hex, paths relative to
    # the tree with / separators, sorted ordinally; the digest is the SHA-256 of those lines as UTF-8.
    function Get-CalmOsTreeSha256 {
        param(
            [Parameter(Mandatory)] [string] $Directory
        )

        $root = (Get-Item -LiteralPath $Directory -Force).FullName.TrimEnd('\') + '\'
        # One record per file: a hashtable would merge paths its comparer treats as equal, leaving a file unhashed.
        $files = @(Get-ChildItem -LiteralPath $root -Recurse -File -Force)
        $paths = [string[]]@($files | ForEach-Object { $_.FullName.Substring($root.Length).Replace('\', '/') })
        $fullNames = [string[]]@($files | ForEach-Object { $_.FullName })
        [Array]::Sort($paths, $fullNames, [StringComparer]::Ordinal)
        $lines = [Text.StringBuilder]::new()
        for ($i = 0; $i -lt $paths.Count; $i++) {
            if ($i -gt 0 -and $paths[$i] -ceq $paths[$i - 1]) {
                throw "The setup folder lists $($paths[$i]) twice. Setup was not started."
            }
            $hash = (Get-FileHash -LiteralPath $fullNames[$i] -Algorithm SHA256).Hash.ToLowerInvariant()
            $null = $lines.Append("$hash  $($paths[$i])`n")
        }
        return Get-CalmOsSha256 -Bytes ([Text.UTF8Encoding]::new($false).GetBytes($lines.ToString()))
    }

    $repo = 'microsoft/WindowsDeveloperConfig'
    $microsoftSignerSubject = 'CN=Microsoft Corporation, O=Microsoft Corporation, L=Redmond, S=Washington, C=US'
    $Workload = $Workload.ToLowerInvariant()
    # The default workload is omitted from command lines so refs that predate workloads still accept them.
    $workloadSuffix = if ($Workload -ne 'devconfig') { " -Workload $Workload" } else { '' }

    # Rejects argument combinations setup can't run. src/tools/generate-catalog.ps1 checks every launcher in
    # definitions.json with this same function, so the catalog can't list arguments the bootstrap refuses.
    function Assert-DevConfigBootstrapArguments {
        param([Parameter(Mandatory)] [System.Collections.IDictionary] $Bound)
        # $PSBoundParameters has no Contains, and an ordered dictionary has no ContainsKey; key names work for both.
        $boundNames = [System.Collections.Generic.HashSet[string]]::new([string[]]@($Bound.Keys), [StringComparer]::OrdinalIgnoreCase)
        $scenario = if ($boundNames.Contains('Scenario')) { [string]$Bound['Scenario'] } else { '' }
        $workload = if ($boundNames.Contains('Workload')) { ([string]$Bound['Workload']).ToLowerInvariant() } else { 'devconfig' }
        $aiBackend = if ($boundNames.Contains('AiBackend')) { [string]$Bound['AiBackend'] } else { 'Auto' }
        $aiRuntime = if ($boundNames.Contains('AiRuntime')) { [string]$Bound['AiRuntime'] } else { 'None' }
        $switchSet = { param($Name) $boundNames.Contains($Name) -and [bool]$Bound[$Name] }
        $skip = @(@($(if ($boundNames.Contains('Skip')) { $Bound['Skip'] })) | ForEach-Object { "$_" -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ })

        $scenarioOptionNames = @('AiBackend', 'AiRuntime', 'RequireTriton', 'PlanOnly', 'ReportRoot')
        if (-not $scenario -and @($scenarioOptionNames | Where-Object { $boundNames.Contains($_) }).Count -gt 0) {
            throw 'AI backend/runtime/report options require -Scenario with a supported AI workload.'
        }
        if ($scenario -and $boundNames.Contains('Action')) {
            throw '-Action configures the full workstation and cannot be combined with -Scenario.'
        }
        if ($scenario -and $workload -ne 'devconfig') {
            throw '-Workload cannot be combined with -Scenario.'
        }
        if ($scenario -and (& $switchSet 'NoWait')) {
            throw '-NoWait applies to -Action and -Workload runs and cannot be combined with -Scenario.'
        }
        if ($scenario -and (& $switchSet 'Progress')) {
            throw '-Progress reports -Action and -Workload runs and cannot be combined with -Scenario.'
        }
        if ($scenario -and $scenario -ne 'local-ai' -and $aiRuntime -ne 'None') {
            throw '-AiRuntime requires -Scenario local-ai.'
        }
        if ($scenario -and $scenario -notin @('local-ai', 'pytorch') -and ($aiBackend -ne 'Auto' -or (& $switchSet 'RequireTriton'))) {
            throw '-AiBackend and -RequireTriton require -Scenario local-ai or pytorch.'
        }
        if ($scenario -and $skip.Count -gt 0) {
            throw '-Skip leaves out workstation setup items and cannot be combined with -Scenario.'
        }
        # Keep identical to $Script:DevConfigSkipIdPattern in steps/_step-runner.ps1. The workload's ids come from
        # the downloaded files, so dev-config.ps1 rejects unknown ones after download and elevation but before setup
        # changes anything; this only rejects malformed ids before UAC.
        foreach ($id in $skip) {
            if ($id -notmatch '^(?:[a-z0-9]+(?:-[a-z0-9]+)*/[a-z0-9]+|[a-z0-9][a-z0-9._+-]*)$') {
                throw "'$id' is not a -Skip id. Use ids such as registry-system/Sudo, fonts/CascadiaFonts, or a WinGet id such as Git.Git."
            }
        }
        if ($scenario -and (& $switchSet 'RestartWhenNeeded')) {
            throw '-RestartWhenNeeded applies to workstation setup and cannot be combined with -Scenario.'
        }
        if ($scenario -and (& $switchSet 'NoRestart')) {
            throw '-NoRestart applies to workstation setup and cannot be combined with -Scenario.'
        }
        if ((& $switchSet 'NoRestart') -and (& $switchSet 'RestartWhenNeeded')) {
            throw '-NoRestart and -RestartWhenNeeded contradict each other; pass one or neither.'
        }
    }
    Assert-DevConfigBootstrapArguments -Bound $PSBoundParameters

    # -Skip arrives as an array from scripts and as one comma-separated string through -File.
    $Skip = @($Skip | ForEach-Object { "$_" -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ } | Select-Object -Unique)
    $skipSuffix = if ($Skip.Count -gt 0) { " -Skip $($Skip -join ',')" } else { '' }
    # Checked whenever it is passed, even empty, so a blank value can't switch the checks off.
    $payloadDigests = $null
    $payloadArgument = ''
    if ($PSBoundParameters.ContainsKey('PayloadSha256')) {
        $payloadDigests = ConvertFrom-CalmOsPayloadSha256 -Value $PayloadSha256
        # -Scenario also installs and runs the archive's Workloads folder, so it needs that digest too.
        if ($Scenario -and -not $payloadDigests.ContainsKey('workloads')) {
            throw '-PayloadSha256 has no digest for workloads, which -Scenario needs. Pass bootstrap.ps1, steps/_security.ps1, tree and workloads.'
        }
        $payloadArgument = (@('bootstrap.ps1', 'steps/_security.ps1', 'tree', 'workloads') |
            Where-Object { $payloadDigests.ContainsKey($_) } | ForEach-Object { "$_=$($payloadDigests[$_])" }) -join ','
    }
    # Short links can't take parameters, so this variable opts them in the same way. An explicit -NoRestart wins.
    if (-not $Scenario -and -not $RestartWhenNeeded -and -not $NoRestart -and $env:DEVCONFIG_RESTART_WHEN_NEEDED -in @('1', 'true')) {
        $RestartWhenNeeded = [switch]$true
    }
    $restartSuffix = if ($RestartWhenNeeded) { ' -RestartWhenNeeded' } elseif ($NoRestart) { ' -NoRestart' } else { '' }

    # Reject refs that could escape the repository path.
    if ($Ref -notmatch '^[A-Za-z0-9][A-Za-z0-9._/-]*$' -or $Ref.Contains('..')) {
        throw "'$Ref' is not a valid branch, tag or commit name. Use letters, digits, and . _ - / only."
    }

    if (-not $InstallRoot) {
        $defaultInstallDirectory = if ($Scenario -and $AllowUnsigned) {
            'CalmOS-Development'
        } else {
            'CalmOS'
        }
        $InstallRoot = Join-Path ([Environment]::GetFolderPath('CommonApplicationData')) $defaultInstallDirectory
    }
    $InstallRoot = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($InstallRoot)
    if ($InstallRoot -notmatch '^[A-Za-z]:\\[^:]+$') {
        throw '-InstallRoot must be a local directory, not a drive root or network path.'
    }
    if ($ReportRoot) {
        $ReportRoot = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($ReportRoot)
    }

    foreach ($scope in @('MachinePolicy', 'UserPolicy')) {
        $policy = Get-ExecutionPolicy -Scope $scope
        if ($policy -ne 'Undefined') {
            if ($policy -eq 'Restricted') {
                throw "Organization policy ($scope) requires $policy. Script execution is disabled; contact your administrator."
            }
            break
        }
    }

    $shell = Join-Path ([Environment]::GetFolderPath('System')) 'WindowsPowerShell\v1.0\powershell.exe'
    if ($Action -ne 'Uninstall') {
        $pwsh = Get-DevConfigPwshExe
        if ($pwsh) { $shell = $pwsh }
    }
    $escapedShell = [Management.Automation.Language.CodeGeneration]::EscapeSingleQuotedStringContent($shell)
    $arguments = @('-NoProfile')
    if (-not $AllowUnsigned) { $arguments += '-ExecutionPolicy', 'RemoteSigned' }

    function Get-CalmOsElevationCommand {
        param(
            [Parameter(Mandatory)] [string] $Ref,
            [Parameter(Mandatory)] [string] $InstallRoot,
            [switch] $AllowUnsigned,
            [switch] $NoLaunch,
            [ValidateSet('Full', 'Partial', 'Uninstall')] [string] $Action = 'Full',
            [ValidatePattern('^[a-z0-9]+(-[a-z0-9]+)*$')] [string] $Workload = 'devconfig',
            [ValidateSet('', 'local-ai', 'pytorch', 'cuda', 'rocm', 'intel-ai', 'llama.cpp', 'ollama', 'foundry')] [string] $Scenario = '',
            [ValidateSet('Auto', 'CPU', 'CUDA', 'ROCm', 'XPU')] [string] $AiBackend = 'Auto',
            [ValidateSet('None', 'LlamaCpp', 'Ollama', 'Foundry')] [string] $AiRuntime = 'None',
            [switch] $RequireTriton,
            [switch] $PlanOnly,
            [switch] $Progress,
            [switch] $NoWait,
            [string] $ReportRoot,
            [string] $ElevationErrorPath,
            [string[]] $Skip,
            [switch] $RestartWhenNeeded,
            [switch] $NoRestart,
            [string] $PayloadSha256
        )

        $launcher = {
            param(
                [string] $Ref,
                [string] $InstallRoot,
                [switch] $AllowUnsigned,
                [switch] $NoLaunch,
                [ValidateSet('Full', 'Partial', 'Uninstall')] [string] $Action = 'Full',
                [ValidatePattern('^[a-z0-9]+(-[a-z0-9]+)*$')] [string] $Workload = 'devconfig',
                [ValidateSet('', 'local-ai', 'pytorch', 'cuda', 'rocm', 'intel-ai', 'llama.cpp', 'ollama', 'foundry')] [string] $Scenario = '',
                [ValidateSet('Auto', 'CPU', 'CUDA', 'ROCm', 'XPU')] [string] $AiBackend = 'Auto',
                [ValidateSet('None', 'LlamaCpp', 'Ollama', 'Foundry')] [string] $AiRuntime = 'None',
                [switch] $RequireTriton,
                [switch] $PlanOnly,
                [switch] $Progress,
                [switch] $NoWait,
                [string] $ReportRoot,
                [string] $ElevationErrorPath,
                [string[]] $Skip,
                [switch] $RestartWhenNeeded,
                [switch] $NoRestart,
                [string] $PayloadSha256
            )

            $ErrorActionPreference = 'Stop'
            Set-StrictMode -Version Latest
            # Elevated setup loads modules only from admin-owned folders: never the user's Documents or an inherited path,
            # which a standard user could fill. Listing this edition's folders first also keeps the other edition's out.
            # .NET calls only: no cmdlet runs (or is looked up on PATH or the old module path) before the reset, and the folders
            # come from Windows, not from environment variables the user can set.
            $env:PSModulePath = [string]::Join(';', [string[]]@(
                [IO.Path]::Combine($PSHOME, 'Modules')
                if ($PSVersionTable.PSEdition -eq 'Core') { [IO.Path]::Combine([Environment]::GetFolderPath('ProgramFiles'), 'PowerShell', 'Modules') }
                [IO.Path]::Combine([Environment]::GetFolderPath('ProgramFiles'), 'WindowsPowerShell', 'Modules')
                [IO.Path]::Combine([Environment]::GetFolderPath('System'), 'WindowsPowerShell', 'v1.0', 'Modules')
            ))
            trap {
                if (-not $Scenario) { break }
                try {
                    [IO.File]::WriteAllText(
                        $ElevationErrorPath,
                        ($_ | Out-String),
                        [Text.UTF8Encoding]::new($false))
                } catch {
                    Write-Warning "Could not save scenario diagnostics: $($_.Exception.Message)"
                }
                exit 1
            }
            [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
            $flow = if ($AllowUnsigned) { 'src/windows-dev-config' } else { 'windows-dev-config' }
            $baseUri = "https://raw.githubusercontent.com/microsoft/WindowsDeveloperConfig/$Ref/$flow"
            $payloadDigests = if ($PayloadSha256) { ConvertFrom-CalmOsPayloadSha256 -Value $PayloadSha256 } else { $null }
            $securityResponse = Invoke-DevConfigWebRequest -Parameters @{
                Uri = "$baseUri/steps/_security.ps1"; TimeoutSec = 60
            }
            # Pinned runs execute exactly the bytes they checked, whatever content type the server reports.
            $securityCode = if ($payloadDigests) {
                $securityBytes = $securityResponse.RawContentStream.ToArray()
                Assert-CalmOsPayloadSha256 -Digests $payloadDigests -Name 'steps/_security.ps1' -Actual (Get-CalmOsSha256 -Bytes $securityBytes)
                [Text.UTF8Encoding]::new($false).GetString($securityBytes).TrimStart([char]0xFEFF)
            } else {
                $securityResponse.Content.TrimStart([char]0xFEFF)
            }
            if (-not $AllowUnsigned) {
                $signature = Get-AuthenticodeSignature -Content ([Text.Encoding]::Unicode.GetBytes($securityCode)) -SourcePathOrExtension '.ps1'
                if ($signature.Status -ne 'Valid' -or -not $signature.SignerCertificate -or
                    $signature.SignerCertificate.Subject -ne 'CN=Microsoft Corporation, O=Microsoft Corporation, L=Redmond, S=Washington, C=US') {
                    throw 'The setup security helper failed Microsoft signature verification. Setup was not started.'
                }
            }
            . ([scriptblock]::Create($securityCode))

            $work = New-DevConfigProtectedDirectory -Path (Join-Path ([Environment]::GetFolderPath('CommonApplicationData')) ("CalmOS-bootstrap-" + [guid]::NewGuid().ToString('N')))
            try {
                $bootstrap = Join-Path $work 'bootstrap.ps1'
                Invoke-DevConfigWebRequest -Parameters @{
                    Uri = "$baseUri/bootstrap.ps1"; OutFile = $bootstrap; TimeoutSec = 60
                }
                Assert-DevConfigProtectedTree -Directory $work
                if ($payloadDigests) {
                    Assert-CalmOsPayloadSha256 -Digests $payloadDigests -Name 'bootstrap.ps1' `
                        -Actual (Get-FileHash -LiteralPath $bootstrap -Algorithm SHA256).Hash.ToLowerInvariant()
                }
                if (-not $AllowUnsigned) {
                    Assert-DevConfigMicrosoftSigned -Directory $work
                }
                $InstallRoot = New-DevConfigProtectedDirectory -Path $InstallRoot
                $target = Join-Path $InstallRoot 'bootstrap.ps1'
                Copy-Item -LiteralPath $bootstrap -Destination $target -Force
                Assert-DevConfigProtectedTree -Directory $InstallRoot
                if ((Get-FileHash -LiteralPath $bootstrap).Hash -ne (Get-FileHash -LiteralPath $target).Hash) {
                    throw 'The installed bootstrap does not match the verified download. Setup was not started.'
                }
                Unblock-File -LiteralPath $target
            } finally {
                if (Test-Path -LiteralPath $work) {
                    Remove-Item -LiteralPath $work -Recurse -Force
                }
            }

            $shellName = if ($PSVersionTable.PSEdition -eq 'Core') { 'pwsh.exe' } else { 'powershell.exe' }
            $arguments = @('-NoProfile')
            if (-not $AllowUnsigned) { $arguments += '-ExecutionPolicy', 'RemoteSigned' }
            $arguments += '-File', $target, '-Ref', $Ref, '-InstallRoot', $InstallRoot
            if ($Scenario) {
                $arguments += '-Scenario', $Scenario, '-AiBackend', $AiBackend, '-AiRuntime', $AiRuntime
                if ($RequireTriton) { $arguments += '-RequireTriton' }
                if ($PlanOnly) { $arguments += '-PlanOnly' }
                if ($ReportRoot) { $arguments += '-ReportRoot', $ReportRoot }
            } else {
                $arguments += '-Action', $Action
                if ($Workload -ne 'devconfig') { $arguments += '-Workload', $Workload }
                if ($Skip) { $arguments += '-Skip', ($Skip -join ',') }
                if ($RestartWhenNeeded) { $arguments += '-RestartWhenNeeded' }
                if ($NoRestart) { $arguments += '-NoRestart' }
            }
            if ($AllowUnsigned) { $arguments += '-AllowUnsigned' }
            if ($NoLaunch) { $arguments += '-NoLaunch' }
            if ($Progress) { $arguments += '-Progress' }
            if ($NoWait) { $arguments += '-NoWait' }
            if ($PayloadSha256) { $arguments += '-PayloadSha256', $PayloadSha256 }
            & (Join-Path $PSHOME $shellName) @arguments
            # 3010 means setup worked but Windows needs a restart; pass it on instead of reporting a failure.
            if ($LASTEXITCODE -eq 3010 -and -not $Scenario) {
                exit 3010
            }
            if ($LASTEXITCODE -ne 0) {
                throw "Bootstrap finished with exit code $LASTEXITCODE."
            }
        }

        # PowerShell also recognizes smart quotes as string delimiters.
        $escapedRef = [Management.Automation.Language.CodeGeneration]::EscapeSingleQuotedStringContent($Ref)
        $escapedRoot = [Management.Automation.Language.CodeGeneration]::EscapeSingleQuotedStringContent($InstallRoot)
        $command = "function Invoke-DevConfigWebRequest {`n${function:Invoke-DevConfigWebRequest}`n}`n" +
            "& {`n$launcher`n} -Ref '$escapedRef' -InstallRoot '$escapedRoot'"
        if ($Scenario) {
            $escapedErrorPath = [Management.Automation.Language.CodeGeneration]::EscapeSingleQuotedStringContent($ElevationErrorPath)
            $command += " -Scenario '$Scenario' -AiBackend '$AiBackend' -AiRuntime '$AiRuntime'"
            $command += " -ElevationErrorPath '$escapedErrorPath'"
            if ($RequireTriton) { $command += ' -RequireTriton' }
            if ($PlanOnly) { $command += ' -PlanOnly' }
            if ($ReportRoot) {
                $escapedReportRoot = [Management.Automation.Language.CodeGeneration]::EscapeSingleQuotedStringContent($ReportRoot)
                $command += " -ReportRoot '$escapedReportRoot'"
            }
        } else {
            $command += " -Action '$Action'"
            if ($Workload -ne 'devconfig') { $command += " -Workload '$Workload'" }
            if ($Skip) {
                $escapedSkip = [Management.Automation.Language.CodeGeneration]::EscapeSingleQuotedStringContent($Skip -join ',')
                $command += " -Skip '$escapedSkip'"
            }
            if ($RestartWhenNeeded) { $command += ' -RestartWhenNeeded' }
            if ($NoRestart) { $command += ' -NoRestart' }
        }
        if ($AllowUnsigned) { $command += ' -AllowUnsigned' }
        if ($NoLaunch) { $command += ' -NoLaunch' }
        if ($Progress) { $command += ' -Progress' }
        if ($NoWait) { $command += ' -NoWait' }
        if ($PayloadSha256) {
            $command = "function ConvertFrom-CalmOsPayloadSha256 {`n${function:ConvertFrom-CalmOsPayloadSha256}`n}`n" +
                "function Get-CalmOsSha256 {`n${function:Get-CalmOsSha256}`n}`n" +
                "function Assert-CalmOsPayloadSha256 {`n${function:Assert-CalmOsPayloadSha256}`n}`n" + $command +
                " -PayloadSha256 '$([Management.Automation.Language.CodeGeneration]::EscapeSingleQuotedStringContent($PayloadSha256))'"
        }
        # Start-Process joins arguments; Windows quoting keeps the command intact.
        return '"' + [regex]::Replace($command, '(\\*)"', '$1$1\"') + '"'
    }

    # Windows PowerShell 5.1 still defaults to protocols GitHub no longer accepts.
    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    } catch {
        Write-Verbose "Could not raise the TLS version: $($_.Exception.Message)"
    }

    function Resolve-CalmOsRef {
        param(
            [Parameter(Mandatory)] [string] $Ref
        )

        if ($Ref -match '^[a-fA-F0-9]{40}$') {
            return $Ref
        }

        try {
            $response = Invoke-DevConfigWebRequest -Parameters @{
                Uri = "https://github.com/$repo.git/info/refs?service=git-upload-pack"
                Headers = @{ 'Git-Protocol' = 'version=0' }; TimeoutSec = 60
            }
        } catch {
            throw "Could not resolve '$Ref' from $repo ($($_.Exception.Message)). Check your internet connection or proxy settings, then run this again."
        }
        $advertisement = if ($response.Content -is [byte[]]) {
            [Text.Encoding]::UTF8.GetString($response.Content)
        } else {
            [string]$response.Content
        }
        if (-not $advertisement.StartsWith("001e# service=git-upload-pack`n0000")) {
            throw "GitHub did not return Git refs for $repo. Setup was not started."
        }

        $names = if ($Ref.StartsWith('refs/') -or $Ref -ceq 'HEAD') {
            @($Ref)
        } else {
            @("refs/tags/$Ref", "refs/heads/$Ref")
        }
        foreach ($name in $names) {
            # Annotated tags advertise the target commit with a ^{} suffix.
            foreach ($candidate in @("$name^{}", $name)) {
                $pattern = '(?m)^(?:0000)?[a-fA-F0-9]{4}([a-fA-F0-9]{40}) ' +
                    [regex]::Escape($candidate) + '(?:\x00[^\n]*)?\r?$'
                $match = [regex]::Match($advertisement, $pattern)
                if ($match.Success) {
                    return $match.Groups[1].Value
                }
            }
        }
        throw "$repo has no advertised branch or tag called '$Ref'. Check the name, or use a full 40-character commit SHA."
    }

    $refName = $Ref
    $Ref = Resolve-CalmOsRef -Ref $Ref
    $flow = if ($AllowUnsigned) { 'src/windows-dev-config' } else { 'windows-dev-config' }

    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = [Security.Principal.WindowsPrincipal]::new($identity)
    if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        # The elevated window closes on errors, so a ref without the workload is reported here, before UAC.
        if (-not $Scenario -and $Workload -ne 'devconfig') {
            # Refs with definitions.json list their workloads there; older refs have one file per workload.
            $found = $null
            try {
                $definitionsText = (Invoke-DevConfigWebRequest -Parameters @{
                        Uri = "https://raw.githubusercontent.com/$repo/$Ref/$flow/definitions.json"; TimeoutSec = 60
                    }).Content
                $found = @((ConvertFrom-Json -InputObject $definitionsText).workloads | Where-Object { $_.kind -eq 'devconfig' -and $_.id -eq $Workload }).Count -gt 0
            } catch {
                $failure = $_
                $status = $null
                try { $status = [int]$failure.Exception.Response.StatusCode } catch { }
                if ($status -ne 404) { throw $failure }
            }
            if ($null -eq $found) {
                try {
                    $null = Invoke-DevConfigWebRequest -Parameters @{
                        Uri = "https://raw.githubusercontent.com/$repo/$Ref/$flow/workloads/$Workload.ps1"
                        Method = 'Head'; TimeoutSec = 60
                    }
                    $found = $true
                } catch {
                    $failure = $_
                    $status = $null
                    try { $status = [int]$failure.Exception.Response.StatusCode } catch { }
                    if ($status -ne 404) { throw $failure }
                    $found = $false
                }
            }
            if (-not $found) {
                throw "'$refName' doesn't contain the '$Workload' workload under $flow. Check the workload name, or pick a newer -Ref."
            }
        }
        $elevationErrorPath = if ($Scenario) {
            Join-Path $env:TEMP "CalmOS-bootstrap-error-$([guid]::NewGuid().ToString('N')).txt"
        } else { '' }
        $command = Get-CalmOsElevationCommand -Ref $Ref -InstallRoot $InstallRoot -AllowUnsigned:$AllowUnsigned -NoLaunch:$NoLaunch `
            -Action $Action -Workload $Workload -Scenario $Scenario -AiBackend $AiBackend -AiRuntime $AiRuntime `
            -RequireTriton:$RequireTriton -PlanOnly:$PlanOnly -ReportRoot $ReportRoot -Progress:$Progress -NoWait:$NoWait `
            -ElevationErrorPath $elevationErrorPath -Skip $Skip -RestartWhenNeeded:$RestartWhenNeeded -NoRestart:$NoRestart `
            -PayloadSha256 $payloadArgument
        Write-Host 'Setup needs Administrator rights (a UAC prompt will appear)...' -ForegroundColor Yellow
        # AI runtimes can outlive setup; workstation actions still wait for the process tree.
        $proc = Start-Process -FilePath $shell -ArgumentList ($arguments + @('-Command', $command)) -Verb RunAs -Wait:(-not $Scenario) -PassThru
        if ($Scenario) { $proc.WaitForExit() }
        # 3010 is "succeeded, restart required": report it through $LASTEXITCODE instead of throwing.
        if ($proc.ExitCode -eq 3010 -and -not $Scenario) {
            Write-Host ''
            if ($RestartWhenNeeded) {
                Write-Host 'Setup continues after Windows restarts and you sign back in.' -ForegroundColor Yellow
            } else {
                Write-Host 'Setup needs a restart to finish. Restart Windows, then run the same command again; it picks up where it left off.' -ForegroundColor Yellow
            }
            $global:LASTEXITCODE = 3010
            return
        }
        if ($proc.ExitCode -ne 0) {
            if (-not $Scenario) {
                throw "Elevated setup exited with code $($proc.ExitCode). No further setup was started."
            }
            $detail = if (Test-Path -LiteralPath $elevationErrorPath) {
                (Get-Content -LiteralPath $elevationErrorPath -Raw).Trim()
            } else {
                'The elevated process did not return diagnostic output.'
            }
            Remove-Item -LiteralPath $elevationErrorPath -Force -ErrorAction SilentlyContinue
            throw "Elevated setup exited with code $($proc.ExitCode). No further setup was started.`n$detail"
        }
        if ($Scenario) {
            Remove-Item -LiteralPath $elevationErrorPath -Force -ErrorAction SilentlyContinue
        }
        if ($NoLaunch) {
            if ($Scenario) {
                $scenarioTarget = Join-Path $InstallRoot "Scenarios\$Scenario\Workloads\$Scenario\install.ps1"
                Write-Host "Scenario files are ready at $scenarioTarget." -ForegroundColor Cyan
            } else {
                $escapedTarget = [Management.Automation.Language.CodeGeneration]::EscapeSingleQuotedStringContent((Join-Path $InstallRoot 'dev-config.ps1'))
                Write-Host "Run when ready: & '$escapedShell' $($arguments -join ' ') -File '$escapedTarget' -Action $Action$workloadSuffix$skipSuffix$restartSuffix$(if ($AllowUnsigned) { ' -AllowUnsigned' })$(if ($Progress) { ' -Progress' })$(if ($NoWait) { ' -NoWait' })"
            }
        }
        return
    }

    function Save-CalmOsArchive {
        param(
            [Parameter(Mandatory)] [string] $Destination
        )

        try {
            Invoke-DevConfigWebRequest -Parameters @{
                Uri = "https://github.com/$repo/archive/$Ref.zip"; OutFile = $Destination; TimeoutSec = 300
            }
        } catch {
            throw "Could not download '$Ref' from $repo ($($_.Exception.Message)). Check your internet connection or proxy settings, then run this again."
        }
    }

    Write-Host ''
    if ($Scenario) {
        Write-Host "Windows Developer Config: $Scenario scenario" -ForegroundColor Cyan
    } elseif ($Workload -eq 'devconfig') {
        Write-Host 'Calm OS setup' -ForegroundColor Cyan
    } else {
        Write-Host "Windows Developer Config: $Workload workload" -ForegroundColor Cyan
    }
    Write-Host "  Fetching '$Ref' from $repo..." -ForegroundColor DarkGray

    $securityResponse = Invoke-DevConfigWebRequest -Parameters @{
        Uri = "https://raw.githubusercontent.com/$repo/$Ref/$flow/steps/_security.ps1"; TimeoutSec = 60
    }
    # Pinned runs execute exactly the bytes they checked, whatever content type the server reports.
    $securityCode = if ($payloadDigests) {
        $securityBytes = $securityResponse.RawContentStream.ToArray()
        Assert-CalmOsPayloadSha256 -Digests $payloadDigests -Name 'steps/_security.ps1' -Actual (Get-CalmOsSha256 -Bytes $securityBytes)
        [Text.UTF8Encoding]::new($false).GetString($securityBytes).TrimStart([char]0xFEFF)
    } else {
        $securityResponse.Content.TrimStart([char]0xFEFF)
    }
    if (-not $AllowUnsigned) {
        # Windows PowerShell requires UTF-16LE for in-memory signature verification.
        $signature = Get-AuthenticodeSignature -Content ([Text.Encoding]::Unicode.GetBytes($securityCode)) -SourcePathOrExtension '.ps1'
        if ($signature.Status -ne 'Valid' -or -not $signature.SignerCertificate -or
            $signature.SignerCertificate.Subject -ne $microsoftSignerSubject) {
            throw "The setup security helper failed Microsoft signature verification ($($signature.Status)). Setup was not started."
        }
    }
    . ([scriptblock]::Create($securityCode))

    $work = New-DevConfigProtectedDirectory -Path (Join-Path ([Environment]::GetFolderPath('CommonApplicationData')) ("CalmOS-download-" + [guid]::NewGuid().ToString('N')))
    try {
        $zip = Join-Path $work 'source.zip'
        Save-CalmOsArchive -Destination $zip
        $expanded = Join-Path $work 'expanded'
        Expand-Archive -LiteralPath $zip -DestinationPath $expanded -Force

        $top = Get-ChildItem -LiteralPath $expanded -Directory | Select-Object -First 1
        if (-not $top) {
            throw "The download from '$Ref' was empty. Check that the branch or tag name is right."
        }

        $signed = Join-Path $top.FullName 'windows-dev-config'
        $source = Join-Path (Join-Path $top.FullName 'src') 'windows-dev-config'
        $setupDir = if ($AllowUnsigned) { $source } else { $signed }
        if (-not ((Test-Path (Join-Path $setupDir 'bootstrap.ps1')) -and (Test-Path (Join-Path $setupDir 'dev-config.ps1')) -and (Test-Path (Join-Path $setupDir 'steps\_security.ps1')))) {
            throw "'$Ref' doesn't contain the requested setup under $flow. Use -AllowUnsigned only for the source copy."
        }
        # Refs that predate workloads have no workloads folder but still run the default setup. Refs with
        # definitions.json list their workloads there (dev-config.ps1 verifies the file before using it).
        $workloadsDir = Join-Path $setupDir 'workloads'
        $definitionsPath = Join-Path $setupDir 'definitions.json'
        $hasWorkload = if ($Workload -eq 'devconfig') { $true }
        elseif (Test-Path -LiteralPath $definitionsPath -PathType Leaf) {
            @((Get-Content -LiteralPath $definitionsPath -Raw | ConvertFrom-Json).workloads | Where-Object { $_.kind -eq 'devconfig' -and $_.id -eq $Workload }).Count -gt 0
        } else { Test-Path -LiteralPath (Join-Path $workloadsDir "$Workload.ps1") -PathType Leaf }
        if (-not $hasWorkload) {
            throw "'$Ref' doesn't contain the '$Workload' workload under $flow. Check the workload name, or pick a newer -Ref."
        }
        Assert-DevConfigProtectedTree -Directory $setupDir
        if ($payloadDigests) {
            Assert-CalmOsPayloadSha256 -Digests $payloadDigests -Name 'tree' -Actual (Get-CalmOsTreeSha256 -Directory $setupDir)
        }
        if ($AllowUnsigned) {
            Write-Host '  Using the unsigned source copy because -AllowUnsigned was passed.' -ForegroundColor Yellow
        } else {
            Write-Host '  Using the signed release copy.' -ForegroundColor DarkGray
            Assert-DevConfigMicrosoftSigned -Directory $setupDir
        }

        $InstallRoot = New-DevConfigProtectedDirectory -Path $InstallRoot

        if ($Scenario) {
            $workloadsDir = if ($AllowUnsigned) {
                Join-Path (Join-Path $top.FullName 'src') 'Workloads'
            } else {
                Join-Path $top.FullName 'Workloads'
            }
            if (-not ((Test-Path (Join-Path $workloadsDir "$Scenario\install.ps1")) -and
                    (Test-Path (Join-Path $workloadsDir '_common\content-hashes.ps1')))) {
                throw "'$Ref' does not contain the requested $Scenario workload under the selected signed/source tree."
            }
            Assert-DevConfigProtectedTree -Directory $workloadsDir
            if ($payloadDigests) {
                Assert-CalmOsPayloadSha256 -Digests $payloadDigests -Name 'workloads' -Actual (Get-CalmOsTreeSha256 -Directory $workloadsDir)
            }
            if (-not $AllowUnsigned) {
                Assert-DevConfigMicrosoftSigned -Directory $workloadsDir
            }
            . (Join-Path $workloadsDir '_common\content-hashes.ps1')
            Assert-DevConfigWorkloadContent -WorkloadsRoot $workloadsDir

            $scenariosRoot = New-DevConfigProtectedDirectory -Path (Join-Path $InstallRoot 'Scenarios')
            $scenarioRoot = New-DevConfigProtectedDirectory -Path (Join-Path $scenariosRoot $Scenario)
            foreach ($existing in @('Workloads', 'windows-dev-config')) {
                $existingPath = Join-Path $scenarioRoot $existing
                if (Test-Path -LiteralPath $existingPath) {
                    Remove-Item -LiteralPath $existingPath -Recurse -Force
                }
            }
            Copy-Item -LiteralPath $workloadsDir -Destination $scenarioRoot -Recurse -Force
            $scenarioWindowsDevConfig = New-Item -ItemType Directory -Path (Join-Path $scenarioRoot 'windows-dev-config') -Force
            Copy-Item -LiteralPath (Join-Path $setupDir 'steps') -Destination $scenarioWindowsDevConfig.FullName -Recurse -Force
            Assert-DevConfigProtectedTree -Directory $scenarioRoot
            if (-not $AllowUnsigned) {
                Assert-DevConfigMicrosoftSigned -Directory $scenarioRoot
            }
            . (Join-Path $scenarioRoot 'Workloads\_common\content-hashes.ps1')
            Assert-DevConfigWorkloadContent -WorkloadsRoot (Join-Path $scenarioRoot 'Workloads')
            Get-ChildItem -LiteralPath $scenarioRoot -Recurse -Filter '*.ps1' -File | Unblock-File

            Remove-Item -LiteralPath $work -Recurse -Force
            $target = Join-Path $scenarioRoot "Workloads\$Scenario\install.ps1"
            Write-Host "  Scenario ready in $scenarioRoot" -ForegroundColor DarkGray
            $scenarioArguments = @('-NoProfile')
            if (-not $AllowUnsigned) { $scenarioArguments += '-ExecutionPolicy', 'RemoteSigned' }
            $scenarioArguments += '-File', $target
            if ($Scenario -in @('local-ai', 'pytorch')) { $scenarioArguments += '-Backend', $AiBackend }
            if ($Scenario -eq 'local-ai') { $scenarioArguments += '-Runtime', $AiRuntime }
            if ($RequireTriton) { $scenarioArguments += '-RequireTriton' }
            if ($PlanOnly) { $scenarioArguments += '-PlanOnly' }
            if ($ReportRoot) {
                if ($Scenario -eq 'local-ai') {
                    $scenarioArguments += '-ReportRoot', $ReportRoot
                } else {
                    $scenarioArguments += '-ReportPath', (Join-Path $ReportRoot "$Scenario.json")
                }
            }
            if ($NoLaunch) {
                $displayArguments = $scenarioArguments | ForEach-Object {
                    "'$([Management.Automation.Language.CodeGeneration]::EscapeSingleQuotedStringContent($_))'"
                }
                Write-Host "Run when ready: & '$escapedShell' $($displayArguments -join ' ')" -ForegroundColor Cyan
                return
            }
            & $shell @scenarioArguments
            $scenarioExitCode = $LASTEXITCODE
            if ($scenarioExitCode -ne 0) {
                throw "$Scenario scenario finished with exit code $scenarioExitCode."
            }
            return
        }

        # Keep logs and progress when replacing setup scripts.
        Copy-Item -LiteralPath (Join-Path $setupDir 'bootstrap.ps1'), (Join-Path $setupDir 'dev-config.ps1') -Destination $InstallRoot -Force
        Copy-Item -LiteralPath (Join-Path $setupDir 'steps') -Destination $InstallRoot -Recurse -Force
        if (Test-Path -LiteralPath $definitionsPath) {
            Copy-Item -LiteralPath $definitionsPath -Destination $InstallRoot -Force
        }
        if (Test-Path -LiteralPath $workloadsDir) {
            Copy-Item -LiteralPath $workloadsDir -Destination $InstallRoot -Recurse -Force
        }
        Assert-DevConfigProtectedTree -Directory $InstallRoot
        if (-not $AllowUnsigned) {
            Assert-DevConfigMicrosoftSigned -Directory $InstallRoot
        }
        Get-ChildItem -LiteralPath $InstallRoot -Recurse -Filter '*.ps1' -File | Unblock-File

        # Clean up before setup asks for a restart.
        Remove-Item -LiteralPath $work -Recurse -Force
        $target = Join-Path $InstallRoot 'dev-config.ps1'
        Write-Host "  Ready in $InstallRoot" -ForegroundColor DarkGray

        if ($NoLaunch) {
            $escapedTarget = [Management.Automation.Language.CodeGeneration]::EscapeSingleQuotedStringContent($target)
            $command = "& '$escapedShell' $($arguments -join ' ') -File '$escapedTarget' -Action $Action$workloadSuffix$skipSuffix$restartSuffix"
            if ($AllowUnsigned) { $command += ' -AllowUnsigned' }
            if ($Progress) { $command += ' -Progress' }
            if ($NoWait) { $command += ' -NoWait' }
            Write-Host "Run when ready: $command" -ForegroundColor Cyan
            return
        }

        $arguments += '-File', "`"$target`"", '-Action', $Action
        if ($Workload -ne 'devconfig') { $arguments += '-Workload', $Workload }
        # -File passes this as one string; dev-config.ps1 splits it at the commas.
        if ($Skip.Count -gt 0) { $arguments += '-Skip', ($Skip -join ',') }
        if ($RestartWhenNeeded) { $arguments += '-RestartWhenNeeded' }
        if ($NoRestart) { $arguments += '-NoRestart' }
        if ($AllowUnsigned) { $arguments += '-AllowUnsigned' }
        if ($Progress) { $arguments += '-Progress' }
        if ($NoWait) { $arguments += '-NoWait' }
        $start = @{ FilePath = $shell; ArgumentList = $arguments; Wait = $true; PassThru = $true }
        if ($Action -ne 'Uninstall') { $start.NoNewWindow = $true }
        $proc = Start-Process @start

        # 3010 is "succeeded, restart required"; dev-config.ps1 has already said what to do next.
        if ($proc.ExitCode -eq 3010) {
            $global:LASTEXITCODE = 3010
            return
        }
        # Throw to avoid closing the caller's console.
        if ($proc.ExitCode -ne 0) {
            throw "Setup finished with exit code $($proc.ExitCode). The log is in $InstallRoot."
        }
    } finally {
        if (Test-Path -LiteralPath $work) {
            Remove-Item -LiteralPath $work -Recurse -Force
        }
    }
}

$global:LASTEXITCODE = 0
Invoke-CalmOsBootstrap @PSBoundParameters
# Run from a .ps1 file, report a needed restart as the exit code. Pasted or downloaded copies (irm | iex)
# leave it in $LASTEXITCODE, because exiting would close the caller's console.
if (${function:Invoke-CalmOsBootstrap}.File -and $global:LASTEXITCODE -eq 3010) {
    exit 3010
}
