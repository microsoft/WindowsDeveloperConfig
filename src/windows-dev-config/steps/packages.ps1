<#
.SYNOPSIS
  Installs or removes a workload's packages via winget, from one shared package catalog.
#>

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

# uv's programs in the machine PATH, which the elevated session keeps to folders only administrators can change.
function Get-DevConfigUvMachinePath {
    foreach ($name in @('uv', 'uvx', 'uvw')) {
        Get-Command $name -CommandType Application -All -ErrorAction SilentlyContinue |
            Where-Object { $_.Extension -eq '.exe' -and (Test-Path -LiteralPath $_.Source) } |
            Select-Object -ExpandProperty Source
    }
}

# Lists, and with -Remove deletes, uv.exe, uvx.exe and uvw.exe in the user's and machine PATH folders plus uv's
# AppData folders. It runs with the user's own rights, so the administrator session never opens a folder the user can
# change. Files the user may not delete are in admin-only folders, which the administrator session handles.
function Get-DevConfigUserUvScript {
    param(
        [switch] $Remove,
        # Tests pass a PATH value; setup always reads the user's own.
        [string] $UserPath
    )
    $removeLiteral = if ($Remove) { '$true' } else { '$false' }
    $pathSource = if ($PSBoundParameters.ContainsKey('UserPath')) {
        "'" + [Management.Automation.Language.CodeGeneration]::EscapeSingleQuotedStringContent($UserPath) + "'"
    } else {
        "[Environment]::GetEnvironmentVariable('Path', 'Machine') + ';' + [Environment]::GetEnvironmentVariable('Path', 'User')"
    }
    return @"
`$ErrorActionPreference = 'Stop'
`$found = @(foreach (`$entry in ([string]$pathSource) -split ';') {
    `$folder = [Environment]::ExpandEnvironmentVariables(`$entry.Trim().Trim('"'))
    if (`$folder -notmatch '^[A-Za-z]:[\\/]') { continue }
    foreach (`$name in 'uv.exe', 'uvx.exe', 'uvw.exe') {
        try { `$path = [IO.Path]::GetFullPath([IO.Path]::Combine(`$folder, `$name)) } catch { continue }
        if ([IO.File]::Exists(`$path)) { `$path }
    }
}) | Select-Object -Unique
`$found = @(`$found) + @(foreach (`$root in `$env:LOCALAPPDATA, `$env:APPDATA) {
    if (`$root) { `$path = [IO.Path]::Combine(`$root, 'uv'); if ([IO.Directory]::Exists(`$path)) { `$path } }
})
`$failures = @()
if ($removeLiteral) {
    foreach (`$path in `$found) {
        if ([IO.Directory]::Exists(`$path)) {
            # uv's own AppData folders: the user owns them, so every failure counts, and the rest is still removed.
            `$errors = `$null
            Remove-Item -LiteralPath `$path -Recurse -Force -ErrorAction SilentlyContinue -ErrorVariable errors
            foreach (`$e in @(`$errors)) { `$failures += "`${path}: `$(`$e.Exception.Message)" }
            continue
        }
        try {
            # [IO.File] reports access denied the same way in Windows PowerShell 5.1 and PowerShell 7.
            if ([IO.File]::GetAttributes(`$path) -band [IO.FileAttributes]::ReadOnly) { [IO.File]::SetAttributes(`$path, [IO.FileAttributes]::Normal) }
            [IO.File]::Delete(`$path)
        } catch [UnauthorizedAccessException] {
            # A PATH copy the user may not delete is in an admin-only folder, which the administrator session handles.
        } catch {
            `$failures += "`${path}: `$(`$_.Exception.Message)"
        }
    }
}
# Failures go to standard output: Windows PowerShell can wrap its error stream as CLIXML.
if (`$failures.Count -gt 0) { Write-Output (`$failures -join ' '); exit 2 }
[Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes((@(`$found) -join "`n")))
exit 0
"@
}

function Invoke-DevConfigUserUvFile {
    param(
        [switch] $Remove
    )
    $script = Get-DevConfigUserUvScript -Remove:$Remove
    $shell = [IO.Path]::Combine([Environment]::GetFolderPath('System'), 'WindowsPowerShell', 'v1.0', 'powershell.exe')
    $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($script))
    $result = Invoke-DevConfigUserTool -Name $shell -Arguments @('-NoProfile', '-NonInteractive', '-EncodedCommand', $encoded)
    if ($result.ExitCode -ne 0) {
        throw "uv cleanup in the user's folders failed ($($result.ExitCode)): $(([string]$result.Output).Trim())"
    }
    $last = @(([string]$result.Output -split '\r?\n') | Where-Object { $_.Trim() }) | Select-Object -Last 1
    $text = if ($last) { [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($last.Trim())) } else { '' }
    return @($text -split "`n" | Where-Object { $_ })
}

function Get-DevConfigUvCleanupPath {
    Get-DevConfigUvMachinePath
    Invoke-DevConfigUserUvFile
}

function Remove-DevConfigUv {
    param(
        [Parameter(Mandatory)] [string] $Id
    )
    # Every part runs even if another fails, and every failure is reported together.
    $failures = @()
    try {
        if (Test-DevConfigUserTool -Name 'uv') {
            Invoke-DevConfigCleanupCommand -FilePath 'uv' -Arguments @('cache', 'clean') -Unelevated | Out-Null
        }
    } catch {
        $failures += $_.Exception.Message
    }
    try { Invoke-DevConfigPackageCleanup -Ids @($Id) } catch { $failures += $_.Exception.Message }
    try { Invoke-DevConfigUserUvFile -Remove | Out-Null } catch { $failures += $_.Exception.Message }
    try {
        foreach ($path in @(Get-DevConfigUvMachinePath | Select-Object -Unique)) {
            try { Remove-Item -LiteralPath $path -Force } catch { $failures += $_.Exception.Message }
        }
    } catch {
        $failures += $_.Exception.Message
    }
    if ($failures.Count -gt 0) {
        throw ($failures -join ' ')
    }
}
# The Python install manager's execution alias exists before a refreshed PATH reaches this session.
function Get-DevConfigPyManagerPath {
    $path = Join-Path $env:LOCALAPPDATA 'Microsoft\WindowsApps\pymanager.exe'
    if (Test-Path -LiteralPath $path) {
        return $path
    }
    return $null
}

# Holds pip.exe and versioned commands such as python3.14.exe; pymanager install leaves it off PATH.
function Get-DevConfigPythonCommandsPath {
    return (Join-Path $env:LOCALAPPDATA 'Python\bin')
}

# pymanager can print notices around its JSON, so only the JSON line is parsed.
function Get-DevConfigPyManagerList {
    param(
        [Parameter(Mandatory)] [string] $PyManager,
        [Parameter(Mandatory)] [string[]] $Arguments
    )
    $result = Invoke-DevConfigUserTool -Name $PyManager -Arguments (@('list', '--format=json') + $Arguments) -TimeoutSeconds 300
    $json = @(([string]$result.Output -split '\r?\n') | Where-Object { $_.StartsWith('{"versions"') }) | Select-Object -Last 1
    if ($result.ExitCode -ne 0 -or -not $json) {
        throw "pymanager list $($Arguments -join ' ') failed ($($result.ExitCode)): $(([string]$result.Output).Trim())"
    }
    return @(($json | ConvertFrom-Json).versions)
}

# Like a winget package, the runtime counts as done only when it is the newest release in its line.
function Test-DevConfigPythonRuntime {
    param(
        [Parameter(Mandatory)] [string] $Version
    )
    $pymanager = Get-DevConfigPyManagerPath
    if (-not $pymanager) {
        return $false
    }
    $installed = @(Get-DevConfigPyManagerList -PyManager $pymanager -Arguments @('--only-managed', $Version))
    if ($installed.Count -eq 0) {
        return $false
    }
    $latest = @(Get-DevConfigPyManagerList -PyManager $pymanager -Arguments @('--online', '--one', $Version))
    if ($latest.Count -eq 0) {
        throw "The Python install manager found no Python $Version release online."
    }
    $current = @($installed | Where-Object { $_.id -eq $latest[0].id -and $_.'sort-version' -eq $latest[0].'sort-version' })
    return $current.Count -gt 0 -and (Test-DevConfigUserPathEntry -Directory (Get-DevConfigPythonCommandsPath))
}

function Install-DevConfigPythonRuntime {
    param(
        [Parameter(Mandatory)] [string] $Version
    )
    $pymanager = Get-DevConfigPyManagerPath
    if (-not $pymanager) {
        throw 'The pymanager command is missing because the Python install manager did not install. Re-run setup to retry.'
    }
    # --update installs the release when it is missing and replaces an older patch release.
    $result = Invoke-DevConfigUserTool -Name $pymanager -Arguments @('install', '--update', '--yes', $Version) -TimeoutSeconds 1800
    if ($result.ExitCode -ne 0) {
        throw "pymanager install $Version failed ($($result.ExitCode)): $(([string]$result.Output).Trim())"
    }
    Add-DevConfigUserPathEntry -Directory (Get-DevConfigPythonCommandsPath)
}

function Get-DevConfigPythonInstallPath {
    return (Join-Path $env:LOCALAPPDATA 'Python')
}

# The manager's install folder holds its runtimes and commands; purge leaves it empty.
function Test-DevConfigPythonLeftover {
    $installPath = Get-DevConfigPythonInstallPath
    if ((Test-Path -LiteralPath $installPath) -and @(Get-ChildItem -LiteralPath $installPath -Force).Count -gt 0) {
        return $true
    }
    return (Test-DevConfigUserPathEntry -Directory (Get-DevConfigPythonCommandsPath))
}

function Test-DevConfigPythonRemoved {
    param(
        [Parameter(Mandatory)] [string[]] $Ids
    )
    # Removing the manager on its own leaves runtimes behind, so packages alone don't prove cleanup.
    return (-not (Test-DevConfigPythonLeftover)) -and (Invoke-DevConfigPackageCleanup -Ids $Ids -CheckOnly)
}

function Remove-DevConfigPython {
    param(
        [Parameter(Mandatory)] [string] $ManagerId,
        [Parameter(Mandatory)] [string[]] $Ids
    )
    # Uninstalling the manager leaves its runtimes, so purge them while pymanager still exists.
    # Purge also removes the commands directory from the user PATH.
    $pymanager = Get-DevConfigPyManagerPath
    if (-not $pymanager -and (Test-DevConfigPythonLeftover)) {
        # Only pymanager can purge its runtimes, so restore a manager that was removed on its own.
        Invoke-DevConfigCleanupCommand -FilePath 'winget.exe' `
            -Arguments (Get-DevConfigWingetInstallArguments -Id $ManagerId -DisableInteractivity) `
            -SuccessCodes @(0, $Script:DevConfigWingetNoUpgrade) | Out-Null
        $pymanager = Get-DevConfigPyManagerPath
        if (-not $pymanager) {
            throw "Python runtimes remain in $(Get-DevConfigPythonInstallPath), and the Python install manager could not be restored to remove them. Run 'winget install -e --id $ManagerId', then run uninstall again."
        }
    }
    if ($pymanager) {
        Invoke-DevConfigCleanupCommand -FilePath $pymanager -Arguments @('uninstall', '--purge', '--yes') -Unelevated | Out-Null
    }
    Invoke-DevConfigPackageCleanup -Ids $Ids
}

function Remove-DevConfigNvm {
    $uninstallers = @(
        foreach ($scope in @('User', 'Machine')) {
            $nvmHome = [Environment]::GetEnvironmentVariable('NVM_HOME', $scope)
            if ($nvmHome) {
                $path = Join-Path ([Environment]::ExpandEnvironmentVariables($nvmHome)) 'unins000.exe'
                if (Test-Path -LiteralPath $path) { $path }
            }
        }
    ) | Select-Object -Unique
    if (-not $uninstallers) {
        throw 'The NVM uninstaller was not found under NVM_HOME. Repair its installation and retry.'
    }
    foreach ($path in $uninstallers) {
        Invoke-DevConfigCleanupCommand -FilePath $path `
            -Arguments @('/VERYSILENT', '/SUPPRESSMSGBOXES', '/NORESTART', '/SP-') | Out-Null
    }
}

# NVM's installer stores NVM_HOME and NVM_SYMLINK as expandable strings and adds %NVM_HOME%;%NVM_SYMLINK% to
# PATH. Windows doesn't expand a variable inside PATH when that variable is itself an expandable string, so new
# terminals can't find nvm or the node it selects. Plain strings expand, and the PATH entries NVM's uninstaller
# removes stay as they are.
$Script:DevConfigNvmEnvironmentKeys = [ordered]@{
    Machine = 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Environment'
    User    = 'HKCU:\Environment'
}

function Get-DevConfigNvmExpandableVariable {
    param([System.Collections.IDictionary] $Keys = $Script:DevConfigNvmEnvironmentKeys)
    foreach ($scope in $Keys.Keys) {
        $item = Get-Item -LiteralPath $Keys[$scope] -ErrorAction SilentlyContinue
        if (-not $item) { continue }
        foreach ($name in @('NVM_HOME', 'NVM_SYMLINK')) {
            if ($item.GetValueNames() -notcontains $name) { continue }
            $value = [string]$item.GetValue($name, '', [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
            # A value that names another variable needs expanding itself, so it's left alone.
            if ($item.GetValueKind($name) -eq [Microsoft.Win32.RegistryValueKind]::ExpandString -and $value -notmatch '%') {
                [pscustomobject]@{ Scope = $scope; Name = $name; Value = $value }
            }
        }
    }
}

function Test-DevConfigNvmInstalled {
    param([System.Collections.IDictionary] $Keys = $Script:DevConfigNvmEnvironmentKeys)
    foreach ($path in $Keys.Values) {
        $item = Get-Item -LiteralPath $path -ErrorAction SilentlyContinue
        if ($item -and $item.GetValueNames() -contains 'NVM_HOME') { return $true }
    }
    return $false
}

# Not done until NVM is installed and current. Checks run before any install, and an NVM upgrade rewrites the
# variables as expandable strings, so a pending install or upgrade must leave this step to run after it.
function Test-DevConfigNvmPathVariables {
    param(
        [System.Collections.IDictionary] $Keys = $Script:DevConfigNvmEnvironmentKeys,
        [string] $PackageId
    )
    if (-not (Test-DevConfigNvmInstalled -Keys $Keys) -or @(Get-DevConfigNvmExpandableVariable -Keys $Keys).Count -gt 0) {
        return $false
    }
    return (-not $PackageId) -or (Test-DevConfigWingetPackageInstalled -Id $PackageId)
}

function Set-DevConfigNvmPathVariables {
    if (-not (Test-DevConfigNvmInstalled)) {
        throw "NVM_HOME isn't set, so NVM for Windows isn't installed yet. Re-run setup once it is."
    }
    # SetEnvironmentVariable writes a plain string and tells open windows that the environment changed.
    foreach ($variable in @(Get-DevConfigNvmExpandableVariable)) {
        [Environment]::SetEnvironmentVariable($variable.Name, $variable.Value, $variable.Scope)
    }
}

# Every package any workload installs; a workload lists the names it wants, in its own install order.
# KeepOnUninstall, AdditionalUninstallIds, UninstallOrder, and InnoUninstall shape cleanup. UserScopeOk lets a copy
# the user installed for themselves count instead of a machine-wide install. Settings are
# registry values that go with the package: applied after installs and reset first during cleanup.
# Detect lists display-only hints for apps (ArpDisplayName, ArpDisplayNamePrefix, Commands on PATH, and
# %VAR%-rooted Paths); setup never reads them and checks WinGet by Id. @{} means no verified hints.
function Get-DevConfigPackageCatalog {
    # PowerShell's process architecture can differ from Windows' native architecture.
    $architecture = Get-ItemPropertyValue -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Environment' -Name 'PROCESSOR_ARCHITECTURE'
    $vcRedistId = switch ($architecture) {
        'AMD64' { 'Microsoft.VCRedist.2015+.x64' }
        'ARM64' { 'Microsoft.VCRedist.2015+.arm64' }
        default { throw "Unsupported Windows architecture: $architecture" }
    }
    # No verified ARM64 display name yet.
    $vcRedistDetect = switch ($architecture) {
        'AMD64' { @{ ArpDisplayNamePrefix = 'Microsoft Visual C++ v14 Redistributable (x64)' } }
        'ARM64' { @{} }
        default { throw "Unsupported Windows architecture: $architecture" }
    }

    @(
        @{
            Name            = 'Terminal'
            Id              = 'Microsoft.WindowsTerminal'
            Detect          = @{ Commands = @('wt.exe') }
            KeepOnUninstall = $true
        }
        @{
            Name           = 'IntelligentTerminal'
            Id             = 'Microsoft.IntelligentTerminal'
            Detect         = @{}
            UninstallOrder = 12
        }
        @{
            Name           = 'PowerShell'
            Id             = 'Microsoft.PowerShell'
            Detect         = @{ ArpDisplayNamePrefix = 'PowerShell 7'; Commands = @('pwsh.exe'); Paths = @('%ProgramFiles%\PowerShell\7\pwsh.exe') }
            UninstallOrder = 16
            # Declining the PowerShell 7 prerequisite also declines this package.
            SkipIds        = @('prerequisites/PowerShell7')
        }
        @{
            Name           = 'Git'
            Id             = 'Git.Git'
            Detect         = @{ Commands = @('git.exe'); Paths = @('%ProgramFiles%\Git\cmd\git.exe') }
            UninstallOrder = 6
            InnoUninstall  = @{ DisplayName = 'Git'; Publisher = 'The Git Development Community' }
        }
        @{
            Name           = 'GitHubCLI'
            Id             = 'GitHub.cli'
            Detect         = @{ ArpDisplayName = 'GitHub CLI'; Commands = @('gh.exe'); Paths = @('%ProgramFiles%\GitHub CLI\gh.exe') }
            UninstallOrder = 7
        }
        @{
            Name           = 'AzureCLI'
            Id             = 'Microsoft.AzureCLI'
            Detect         = @{ ArpDisplayNamePrefix = 'Microsoft Azure CLI'; Commands = @('az.cmd'); Paths = @('%ProgramFiles%\Microsoft SDKs\Azure\CLI2\wbin\az.cmd') }
            UninstallOrder = 9
        }
        @{
            Name                   = 'GitHubCopilot'
            Id                     = 'GitHub.Copilot'
            Detect                 = @{ Commands = @('copilot.exe') }
            UninstallOrder         = 4
            AdditionalUninstallIds = @('XPDC8MMRVCF73P', 'GitHub Copilot CLI')
        }
        @{
            Name           = 'VSCode'
            Id             = 'Microsoft.VisualStudioCode'
            Detect         = @{ Commands = @('code.cmd'); Paths = @('%ProgramFiles%\Microsoft VS Code\Code.exe', '%LOCALAPPDATA%\Programs\Microsoft VS Code\Code.exe') }
            Large          = $true
            UninstallOrder = 14
            InnoUninstall  = @{ DisplayName = 'Microsoft Visual Studio Code'; Publisher = 'Microsoft Corporation' }
        }
        @{
            Name           = 'DotnetSdk'
            Id             = 'Microsoft.DotNet.SDK.10'
            Detect         = @{ ArpDisplayNamePrefix = 'Microsoft .NET SDK 10.'; Commands = @('dotnet.exe'); Paths = @('%ProgramFiles%\dotnet\dotnet.exe') }
            Large          = $true
            UninstallOrder = 11
        }
        @{
            Name                   = 'Python'
            Id                     = 'Python.PythonInstallManager'
            Detect                 = @{ Commands = @('pymanager.exe'); Paths = @('%LOCALAPPDATA%\Microsoft\WindowsApps\pymanager.exe') }
            # Installed with pymanager after the manager itself; see Install-DevConfigPythonRuntime.
            PythonVersion          = '3.14'
            UninstallOrder         = 5
            # Cleanup also removes the per-version installer and legacy py launcher that earlier setup versions used.
            AdditionalUninstallIds = @('Python.Python.3.14', 'Python.Launcher')
        }
        @{
            Name            = 'VCRedist'
            Id              = $vcRedistId
            Detect          = $vcRedistDetect
            KeepOnUninstall = $true
            # -Skip accepts either architecture's id, so callers need not know which one this machine uses.
            SkipIds         = @('Microsoft.VCRedist.2015+.x64', 'Microsoft.VCRedist.2015+.arm64')
        }
        @{
            Name           = 'UV'
            Id             = 'astral-sh.uv'
            Detect         = @{ ArpDisplayName = 'uv'; Commands = @('uv.exe') }
            UninstallOrder = 1
            # uv's portable zip installs per-user when run without administrator rights; that copy counts.
            UserScopeOk    = $true
        }
        @{
            Name                   = 'NodeJS'
            Id                     = 'OpenJS.NodeJS.LTS'
            Detect                 = @{ ArpDisplayNamePrefix = 'Node.js'; Commands = @('node.exe'); Paths = @('%ProgramFiles%\nodejs\node.exe') }
            UninstallOrder         = 3
            AdditionalUninstallIds = @('OpenJS.NodeJS')
        }
        @{
            Name           = 'nvmForNode'
            Id             = 'CoreyButler.NVMforWindows'
            Detect         = @{ Commands = @('nvm.exe'); Paths = @('%LOCALAPPDATA%\nvm\nvm.exe') }
            UninstallOrder = 2
        }
        @{
            Name           = 'Coreutils'
            Id             = 'Microsoft.Coreutils'
            Detect         = @{ ArpDisplayNamePrefix = 'Coreutils for Windows'; Paths = @('%ProgramFiles%\coreutils\coreutils.exe') }
            UninstallOrder = 10
        }
        @{
            Name           = 'Go'
            Id             = 'GoLang.Go'
            Detect         = @{ ArpDisplayNamePrefix = 'Go Programming Language'; Commands = @('go.exe'); Paths = @('%ProgramFiles%\Go\bin\go.exe') }
            UninstallOrder = 17
        }
        @{
            Name           = 'OhMyPosh'
            Id             = 'JanDeDobbeleer.OhMyPosh'
            Detect         = @{ Commands = @('oh-my-posh.exe') }
            UninstallOrder = 8
        }
        @{
            Name           = 'Php'
            Id             = 'PHP.PHP.8.5'
            Detect         = @{ Commands = @('php.exe') }
            UninstallOrder = 18
        }
        @{
            Name           = 'winappCli'
            Id             = 'Microsoft.WinAppCli'
            Detect         = @{ Commands = @('winapp.exe') }
            UninstallOrder = 15
        }
        @{
            Name           = 'Rustup'
            Id             = 'Rustlang.Rustup'
            Detect         = @{ ArpDisplayNamePrefix = 'Rustup'; Commands = @('rustup.exe'); Paths = @('%USERPROFILE%\.cargo\bin\rustup.exe') }
            UninstallOrder = 19
        }
        @{
            Name           = 'Java'
            Id             = 'Microsoft.OpenJDK.25'
            Detect         = @{ Commands = @('java.exe') }
            UninstallOrder = 20
        }
        @{
            Name           = 'Sqlcmd'
            Id             = 'Microsoft.Sqlcmd'
            Detect         = @{ Commands = @('sqlcmd.exe'); Paths = @('%ProgramFiles%\SqlCmd\sqlcmd.exe') }
            UninstallOrder = 21
        }
        @{
            Name           = 'SQLServerDeveloper'
            Id             = 'Microsoft.SQLServer.2025.Developer'
            Detect         = @{}
            Large          = $true
            # SQL Setup reports an unknown version to WinGet; don't reinstall and create another instance.
            AnyVersion     = $true
            UninstallOrder = 22
        }
        @{
            Name           = 'SSMS'
            Id             = 'Microsoft.SQLServerManagementStudio.22'
            Detect         = @{}
            Large          = $true
            # SSMS updates itself through the Visual Studio Installer, so a rerun must not start an upgrade that needs it closed.
            AnyVersion     = $true
            UninstallOrder = 23
        }
        @{
            Name           = 'PowerToys'
            Id             = 'Microsoft.PowerToys'
            Detect         = @{ ArpDisplayNamePrefix = 'PowerToys'; Paths = @('%LOCALAPPDATA%\PowerToys\PowerToys.exe', '%ProgramFiles%\PowerToys\PowerToys.exe') }
            Large          = $true
            UninstallOrder = 13
            Settings       = @(
                @{
                    Name        = 'PowerToysAOT'
                    KeyPath     = 'HKCU\SOFTWARE\Microsoft\Windows\CurrentVersion\Notifications\Settings\Microsoft.PowerToysWin32'
                    ValueName   = 'Enabled'
                    Value       = 0
                    Description = 'Turn off PowerToys always-on-top notifications'
                }
            )
        }
        # Visual Studio Community 2026 (18.x). steps\visual-studio.ps1 adds workloads to this instance.
        @{
            Name       = 'VisualStudioCommunity'
            Id         = 'Microsoft.VisualStudio.Community'
            Detect     = @{ ArpDisplayNamePrefix = 'Visual Studio Community' }
            Large      = $true
            # Visual Studio updates itself, so a rerun must not start a multi-GB upgrade that needs it closed.
            AnyVersion = $true
        }
    )
}

# Returns catalog entries in the requested order so each workload controls its own install order.
function Get-DevConfigPackage {
    param(
        [Parameter(Mandatory)] [string[]] $Name
    )
    $duplicates = @($Name | Group-Object | Where-Object { $_.Count -gt 1 } | ForEach-Object { $_.Name })
    if ($duplicates.Count -gt 0) {
        throw "Packages listed more than once: $($duplicates -join ', ')."
    }
    $catalog = @(Get-DevConfigPackageCatalog)
    $selected = foreach ($packageName in $Name) {
        $match = @($catalog | Where-Object { $_.Name -eq $packageName })
        if ($match.Count -ne 1) {
            throw "Package '$packageName' is not in the package catalog in steps\packages.ps1."
        }
        $match[0]
    }
    return $selected
}

# -Skip names a package by its WinGet id; skipping it also leaves its settings and its cleanup alone.
function Get-DevConfigPackageSkipIds {
    param(
        [Parameter(Mandatory)] [hashtable] $Package
    )
    return @(@($Package.Id) + @($Package['SkipIds'] | Where-Object { $_ }) | Select-Object -Unique)
}

function Invoke-PackagesPhase {
    param(
        [Parameter(Mandatory)] [string[]] $Packages
    )
    $selected = @(Get-DevConfigPackage -Name $Packages)

    if ($Script:DevConfigAction -eq 'Uninstall') {
        $cleanupPackages = $selected | Where-Object { -not $_['KeepOnUninstall'] } |
            Sort-Object { [int]$_['UninstallOrder'] }
        $steps = @(
            foreach ($package in $selected) {
                foreach ($setting in @($package['Settings'] | Where-Object { $_ })) {
                    New-DevConfigRegistryStep -Setting $setting -Reset `
                        -SkipIds (@(Get-DevConfigSkipId -Name $setting.Name) + (Get-DevConfigPackageSkipIds -Package $package))
                }
            }
            foreach ($package in $cleanupPackages) {
                $packageIds = Get-DevConfigPackageSkipIds -Package $package
                switch ($package.Name) {
                    'UV' {
                        New-DevConfigStep -Name 'UvCleanup' -Description 'Remove uv executables, caches, and local data' -BestEffort -SkipIds $packageIds `
                            -Check {
                                param($Id)
                                @(Get-DevConfigUvCleanupPath).Count -eq 0 -and
                                    (Invoke-DevConfigPackageCleanup -Ids @($Id) -CheckOnly)
                            } `
                            -Apply { param($Id) Remove-DevConfigUv -Id $Id } `
                            -ArgumentList @($package.Id)
                    }
                    'nvmForNode' {
                        New-DevConfigStep -Name 'NvmCleanup' -Description 'Uninstall NVM for Windows' -BestEffort -SkipIds $packageIds `
                            -Check { param($Id) Invoke-DevConfigPackageCleanup -Ids @($Id) -CheckOnly } `
                            -Apply { param($Id) Remove-DevConfigNvm } `
                            -ArgumentList @($package.Id)
                    }
                    'Python' {
                        New-DevConfigStep -Name 'PythonCleanup' -Description 'Remove Python runtimes and uninstall Python (user, machine, and MSIX)' -BestEffort -SkipIds $packageIds `
                            -Check { param($Id, $Ids) Test-DevConfigPythonRemoved -Ids $Ids } `
                            -Apply { param($Id, $Ids) Remove-DevConfigPython -ManagerId $Id -Ids $Ids } `
                            -ArgumentList @($package.Id, @(@($package.Id) + $package.AdditionalUninstallIds))
                    }
                    default {
                        $ids = @($package.Id)
                        if ($package['AdditionalUninstallIds']) {
                            $ids += $package.AdditionalUninstallIds
                        }
                        New-DevConfigStep -Name "$($package.Name)Cleanup" -Description "Uninstall $($package.Name) (user, machine, and MSIX)" -BestEffort -SkipIds $packageIds `
                            -Check { param($Ids, $InnoUninstall) Invoke-DevConfigPackageCleanup -Ids $Ids -InnoUninstall $InnoUninstall -CheckOnly } `
                            -Apply { param($Ids, $InnoUninstall) Invoke-DevConfigPackageCleanup -Ids $Ids -InnoUninstall $InnoUninstall } `
                            -ArgumentList @($ids, $package['InnoUninstall'])
                    }
                }
            }
        )
        Invoke-DevConfigSteps -Steps $steps
        return
    }

    # ArgumentList binds each package's Id at call time instead of relying on closure capture.
    # BestEffort lets independent packages continue; dependent phases verify packages before use.
    $steps = @(
        foreach ($package in $selected) {
            New-DevConfigStep -Name $package.Name -Description "winget install $($package.Id)" -BestEffort `
                -SkipIds (Get-DevConfigPackageSkipIds -Package $package) `
                -Check {
                    param($Id, $Large, $AnyVersion, $UserScopeOk)
                    if ($UserScopeOk) {
                        switch (Get-DevConfigWingetUserScopeState -Id $Id) {
                            'Current' { return $true }
                            'UpgradeAvailable' { return $false }
                        }
                    }
                    Test-DevConfigWingetPackageInstalled -Id $Id -AnyVersion:$AnyVersion
                } `
                -Apply {
                    param($Id, $Large, $AnyVersion, $UserScopeOk)
                    # Checked again here: every step's check runs before any step applies.
                    if ($UserScopeOk -and (Get-DevConfigWingetUserScopeState -Id $Id) -ne 'Absent') {
                        Update-DevConfigWingetUserPackage -Id $Id
                        return
                    }
                    # Large packages can have several quiet download minutes because WinGet reports no progress here.
                    if ($Large) { Write-Host '  (Large download -- several quiet minutes here are normal.)' -ForegroundColor DarkGray }
                    Install-DevConfigWingetPackage -Id $Id
                    Wait-DevConfigWingetPackageSettled -Id $Id -AnyVersion:$AnyVersion
                } `
                -ArgumentList @($package.Id, $package.ContainsKey('Large'), [bool]$package['AnyVersion'], [bool]$package['UserScopeOk'])
            if ($package['PythonVersion']) {
                New-DevConfigStep -Name 'PythonRuntime' -Description "pymanager install $($package.PythonVersion)" -BestEffort `
                    -SkipIds (@(Get-DevConfigSkipId -Name 'PythonRuntime') + (Get-DevConfigPackageSkipIds -Package $package)) `
                    -Check { param($Version) Test-DevConfigPythonRuntime -Version $Version } `
                    -Apply { param($Version) Install-DevConfigPythonRuntime -Version $Version } `
                    -ArgumentList @($package.PythonVersion)
            }
        }
        $nvm = @($selected | Where-Object { $_.Name -eq 'nvmForNode' })
        if ($nvm.Count -gt 0) {
            New-DevConfigStep -Name 'NvmPathVariables' -Description 'Let new terminals find nvm on PATH' -BestEffort `
                -SkipIds (@(Get-DevConfigSkipId -Name 'NvmPathVariables') + (Get-DevConfigPackageSkipIds -Package $nvm[0])) `
                -Check { param($Id) Test-DevConfigNvmPathVariables -PackageId $Id } `
                -Apply { param($Id) Set-DevConfigNvmPathVariables } `
                -ArgumentList @($nvm[0].Id)
        }
        foreach ($package in $selected) {
            foreach ($setting in @($package['Settings'] | Where-Object { $_ })) {
                New-DevConfigRegistryStep -Setting $setting `
                    -SkipIds (@(Get-DevConfigSkipId -Name $setting.Name) + (Get-DevConfigPackageSkipIds -Package $package))
            }
        }
    )

    # WinGet setup is slow, so it is skipped when -Skip leaves no package step to check.
    if (Test-DevConfigStepsToRun -Steps $steps) {
        # Show the header before WinGet setup; skip it when a resumed run summarizes this phase.
        if (-not $Script:DevConfigResumed) {
            Show-DevConfigPhaseHeader
        }
        Initialize-DevConfigWinGet
        try {
            Confirm-DevConfigWinGetReady
        } catch {
            if (-not $Script:DevConfigWingetSourceFailure) { throw }
            Write-Host "  $Script:DevConfigWingetSourceFailure" -ForegroundColor Yellow
        }
    }

    Invoke-DevConfigSteps -Steps $steps
}
