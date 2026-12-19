<#
.SYNOPSIS
  Selects a WinGet front end and installs or queries packages.
#>

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

# Prefer structured module results; use winget.exe when the module is unavailable.
$Script:DevConfigWinGetMode = 'Module'
$Script:DevConfigWingetSourceFailure = $null

# Exit codes are stable across locales; console text is not.
$Script:DevConfigWingetNotFound  = -1978335212   # 0x8A150014 no installed package matched
$Script:DevConfigWingetNoUpgrade = -1978335189   # 0x8A15002B already at the latest applicable version

# Update the version and both official release asset hashes together.
$Script:DevConfigWinGetTargetVersion = [version]'1.29.380'
$Script:DevConfigWinGetAssets = [ordered]@{
    'Microsoft.DesktopAppInstaller_8wekyb3d8bbwe.msixbundle' = '65DEA9C01CE08EE7B763366B27C0E651F97DB857C11CA9B9C301826C10092F2E'
    'DesktopAppInstaller_Dependencies.zip' = 'BA875AFE9D190F61218985AC0292A99D1DB710BF93E13C68944CA9D89F0D82D1'
}

# PowerShell 7's PackageManagement puts the user's Documents module folder back on PSModulePath, so the module is
# imported by its full path from the admin-owned folders, never by name.
function Get-DevConfigWinGetModuleManifest {
    param([string] $ProgramFiles = [Environment]::GetFolderPath('ProgramFiles'))
    $roots = @(
        (Join-Path $PSHOME 'Modules')
        if ($PSVersionTable.PSEdition -eq 'Core') { Join-Path $ProgramFiles 'PowerShell\Modules' }
        (Join-Path $ProgramFiles 'WindowsPowerShell\Modules')
    )
    $manifests = @(foreach ($root in $roots) {
        $folder = Join-Path $root 'Microsoft.WinGet.Client'
        if (-not (Test-Path -LiteralPath $folder -PathType Container)) { continue }
        foreach ($version in @(Get-ChildItem -LiteralPath $folder -Directory -ErrorAction SilentlyContinue)) {
            $parsed = $null
            $manifest = Join-Path $version.FullName 'Microsoft.WinGet.Client.psd1'
            if ([version]::TryParse($version.Name, [ref]$parsed) -and (Test-Path -LiteralPath $manifest -PathType Leaf)) {
                [pscustomobject]@{ Version = $parsed; Path = $manifest }
            }
        }
    })
    if ($manifests.Count -eq 0) { return $null }
    return ($manifests | Sort-Object Version -Descending | Select-Object -First 1).Path
}

function Import-DevConfigWinGetModule {
    $manifest = Get-DevConfigWinGetModuleManifest
    if (-not $manifest) {
        throw 'The WinGet module is not installed for all users.'
    }
    Import-Module -Name $manifest -ErrorAction Stop
}

function Install-DevConfigWinGetModule {
    Enable-DevConfigModernTls

    try {
        # A fresh machine can prompt to install the NuGet provider on first use; bootstrap it non-interactively first.
        if (-not (Get-PackageProvider -Name NuGet -ListAvailable -ErrorAction SilentlyContinue)) {
            Install-PackageProvider -Name NuGet -Force -ErrorAction Stop | Out-Null
        }
        if (-not (Get-PSRepository -Name PSGallery -ErrorAction SilentlyContinue)) {
            Register-PSRepository -Default -ErrorAction Stop
        }

        # Retry module download because it is the most network-dependent call in the run.
        Invoke-DevConfigRetry -Name 'WinGet module download' -MaxAttempts 4 -InitialDelaySeconds 10 -ScriptBlock {
            Install-Module -Name Microsoft.WinGet.Client -Repository PSGallery -Scope AllUsers -Force -AllowClobber -ErrorAction Stop | Out-Null
        }
    } finally {
        # PackageManagement opens runspaces, which put the user's module folder back on the path.
        Reset-DevConfigModulePath
    }
}

# Safe to call repeatedly: the second call onwards is a no-op once a front end is chosen.
function Initialize-DevConfigWinGet {
    if (Get-Module -Name Microsoft.WinGet.Client) {
        return
    }
    if ($Script:DevConfigWinGetMode -eq 'Cli') {
        return
    }

    if (Get-DevConfigWinGetModuleManifest) {
        try {
            Import-DevConfigWinGetModule
            $Script:DevConfigWinGetMode = 'Module'
            return
        } catch {
            # Reinstall the module if an earlier run left a partial module folder.
            $reason = $_.Exception.Message
            Write-Host '  The WinGet module is installed but did not load -- reinstalling it.' -ForegroundColor Yellow
        }
    }

    Write-Host '  Setting up the WinGet PowerShell module...' -ForegroundColor DarkCyan
    Write-Host '  (First time only. This can take a few minutes.)' -ForegroundColor DarkGray
    try {
        Install-DevConfigWinGetModule
        Import-DevConfigWinGetModule
        $Script:DevConfigWinGetMode = 'Module'
        return
    } catch {
        $reason = $_.Exception.Message
    }

    if (-not (Test-DevConfigWingetCliUsable)) {
        throw "The WinGet PowerShell module isn't usable on this machine ($reason), and the built-in winget command isn't working either. Check your internet connection or proxy settings, then run this again."
    }

    Write-Host '  Using the built-in winget command instead.' -ForegroundColor Yellow
    Write-Verbose "WinGet module unavailable: $reason"
    $Script:DevConfigWinGetMode = 'Cli'
}

function Invoke-DevConfigWinGetDeployment {
    param(
        [string] $Directory = ''
    )

    # Keep Appx operations in Windows PowerShell to avoid dependency-array remoting issues.
    $deployment = {
        param([string] $Directory)
        $ErrorActionPreference = 'Stop'
        $ProgressPreference = 'SilentlyContinue'
        try {
            if ($Directory) {
                $architectures = switch ([Environment]::GetEnvironmentVariable('PROCESSOR_ARCHITECTURE', 'Machine')) {
                    'AMD64' { 'x64'; 'x86' }
                    'ARM64' { 'arm64'; 'x64'; 'x86' }
                    'x86'   { 'x86' }
                    default { throw 'Unsupported Windows architecture for WinGet deployment.' }
                }
                $dependenciesRoot = Join-Path $Directory 'Dependencies'
                Expand-Archive -LiteralPath (Join-Path $Directory 'DesktopAppInstaller_Dependencies.zip') `
                    -DestinationPath $dependenciesRoot -ErrorAction Stop
                $dependencies = @(
                    foreach ($architecture in $architectures) {
                        $packages = @(Get-ChildItem -LiteralPath (Join-Path $dependenciesRoot $architecture) -Filter '*.appx' -File)
                        if (-not $packages.Count) {
                            throw "WinGet dependencies are missing for $architecture."
                        }
                        $packages.FullName
                    }
                )
                $bundle = Join-Path $Directory 'Microsoft.DesktopAppInstaller_8wekyb3d8bbwe.msixbundle'
                Add-Type -AssemblyName System.IO.Compression.FileSystem
                $dependencies = @(
                    foreach ($dependency in $dependencies) {
                        $archive = [IO.Compression.ZipFile]::OpenRead($dependency)
                        try {
                            $entry = $archive.GetEntry('AppxManifest.xml')
                            if (-not $entry) { throw "Missing AppxManifest.xml in $dependency." }
                            $reader = [IO.StreamReader]::new($entry.Open())
                            try { $manifest = [xml]$reader.ReadToEnd() } finally { $reader.Dispose() }
                        } finally { $archive.Dispose() }
                        $identity = $manifest.Package.Identity
                        if (-not $identity.Name -or -not $identity.Publisher -or -not $identity.ProcessorArchitecture -or -not $identity.Version) {
                            throw "Incomplete dependency identity in $dependency."
                        }
                        $installed = @(Get-AppxPackage -Name $identity.Name -ErrorAction Stop | Where-Object {
                            $_.Publisher -eq $identity.Publisher -and
                            [string]$_.Architecture -eq $identity.ProcessorArchitecture -and
                            [version]$_.Version -ge [version]$identity.Version
                        })
                        if (-not $installed.Count) { $dependency }
                    }
                )
                $parameters = @{ Path = $bundle; ForceTargetApplicationShutdown = $true; ErrorAction = 'Stop' }
                if ($dependencies.Count) { $parameters.DependencyPath = $dependencies }
                Add-AppxPackage @parameters
            } else {
                $package = Get-AppxPackage -Name Microsoft.DesktopAppInstaller |
                    Sort-Object Version -Descending | Select-Object -First 1
                if (-not $package) {
                    $package = Get-AppxPackage -Name Microsoft.DesktopAppInstaller -AllUsers |
                        Sort-Object Version -Descending | Select-Object -First 1
                }
                if (-not $package -or -not $package.InstallLocation) {
                    throw 'No installed App Installer package is available to register.'
                }
                Add-AppxPackage -Register (Join-Path $package.InstallLocation 'AppxManifest.xml') `
                    -DisableDevelopmentMode -ForceTargetApplicationShutdown -ErrorAction Stop
            }
            exit 0
        } catch {
            Write-Error -ErrorRecord $_ -ErrorAction Continue
            exit 1
        }
    }
    $escapedDirectory = [Management.Automation.Language.CodeGeneration]::EscapeSingleQuotedStringContent($Directory)
    $command = "& { $deployment } '$escapedDirectory'"
    $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($command))
    $systemDirectory = if ([Environment]::Is64BitOperatingSystem -and -not [Environment]::Is64BitProcess) { 'Sysnative' } else { 'System32' }
    $shell = Join-Path ([Environment]::GetFolderPath('Windows')) "$systemDirectory\WindowsPowerShell\v1.0\powershell.exe"
    $result = Invoke-DevConfigNativeCommand -FilePath $shell `
        -Arguments @('-NoProfile', '-NonInteractive', '-EncodedCommand', $encoded) -TimeoutSeconds 600
    if ($null -eq $result.ExitCode -or $result.ExitCode -ne 0) {
        throw "WinGet package deployment failed ($($result.ExitCode)): $(([string]$result.Output).Trim())"
    }
    Update-DevConfigSessionPath
}

function Install-DevConfigWinGetRelease {
    Enable-DevConfigModernTls
    $ProgressPreference = 'SilentlyContinue'
    $directory = Join-Path ([IO.Path]::GetTempPath()) "DevConfig-WinGet-$([guid]::NewGuid().ToString('N'))"
    New-Item -ItemType Directory -Path $directory -ErrorAction Stop | Out-Null
    try {
        $baseUri = "https://github.com/microsoft/winget-cli/releases/download/v$Script:DevConfigWinGetTargetVersion"
        foreach ($asset in $Script:DevConfigWinGetAssets.GetEnumerator()) {
            $path = Join-Path $directory $asset.Key
            Invoke-DevConfigWebRequest -Parameters @{
                Uri = "$baseUri/$($asset.Key)"; OutFile = $path; TimeoutSec = 300
            }
            if ((Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash -ne $asset.Value) {
                throw "WinGet release asset failed SHA-256 verification: $($asset.Key)"
            }
        }
        Invoke-DevConfigWinGetDeployment -Directory $directory
    } finally {
        Remove-Item -LiteralPath $directory -Recurse -Force -ErrorAction Stop
    }
}

function Confirm-DevConfigWinGetReady {
    param([switch] $AllowCliFallback)

    if ($Script:DevConfigWinGetMode -eq 'Cli') {
        return
    }

    for ($attempt = 1; $attempt -le 2; $attempt++) {
        try {
            Invoke-DevConfigWingetSourceOperation -Name 'WinGet source query' -ScriptBlock {
                Get-WinGetPackage -Source winget -ErrorAction Stop
            } | Out-Null
            return
        } catch {
            $moduleError = $_.Exception.Message
            if ($AllowCliFallback -and
                $_.Exception.GetType().FullName -eq 'Microsoft.WinGet.Client.Engine.Exceptions.WinGetIntegrityException' -and
                [string]$_.Exception.Category -eq 'AppInstallerNotInstalled') {
                Write-Host "  App Installer is unavailable to the WinGet module ($moduleError). Checking the built-in winget command..." -ForegroundColor Yellow
                break
            }
            # 0x800706BA means the module could not reach WinGet's RPC server.
            if ($_.Exception.HResult -ne -2147023174) { throw }
        }

        if ($attempt -eq 1) {
            Write-Host "  The WinGet module could not connect ($moduleError). Repairing WinGet..." -ForegroundColor Yellow
            try {
                Invoke-DevConfigWinGetDeployment
            } catch {
                Write-Host "  WinGet repair did not complete: $($_.Exception.Message)" -ForegroundColor Yellow
            }
        }
    }

    try {
        Invoke-DevConfigWingetSourceOperation -Name 'WinGet CLI source query' -ScriptBlock {
            $listed = Invoke-DevConfigWingetCli -Arguments @('list', '--source', 'winget', '--accept-source-agreements', '--disable-interactivity')
            if ($listed.ExitCode -ne 0 -and $listed.ExitCode -ne $Script:DevConfigWingetNotFound) {
                throw [Runtime.InteropServices.COMException]::new("winget list failed with exit code $($listed.ExitCode)", $listed.ExitCode)
            }
        }
    } catch {
        throw "The WinGet module cannot connect ($moduleError), and winget.exe cannot query packages ($($_.Exception.Message)). Update App Installer from the Microsoft Store, then reopen PowerShell and run setup again."
    }

    Write-Host '  The WinGet module still cannot connect. Using the built-in winget command instead.' -ForegroundColor Yellow
    $Script:DevConfigWinGetMode = 'Cli'
}

# Exit code, not console text: winget output is localized and reformatted between versions.
function Invoke-DevConfigWingetCli {
    param(
        [Parameter(Mandatory)] [string[]] $Arguments
    )
    return Invoke-DevConfigNativeCommand -FilePath 'winget.exe' -Arguments $Arguments
}

function Test-DevConfigWingetSourceFailure {
    param(
        [Parameter(Mandatory)] [Exception] $Exception
    )
    $sourceFailure = $false
    while ($null -ne $Exception) {
        # RPC failures belong to the existing repair and CLI fallback path.
        if ($Exception.HResult -eq -2147023174) { return $false }
        # Missing source data (0x8A15000F), source open failure (0x8A150045), or all sources failed (0x8A15004B).
        if ($Exception.HResult -in @(-1978335217, -1978335163, -1978335157) -or
            $Exception.GetType().FullName -eq 'Microsoft.WinGet.Client.Engine.Exceptions.CatalogConnectException') {
            $sourceFailure = $true
        }
        $Exception = $Exception.InnerException
    }
    return $sourceFailure
}

function Invoke-DevConfigWingetSourceOperation {
    param(
        [Parameter(Mandatory)] [string] $Name,
        [Parameter(Mandatory)] [scriptblock] $ScriptBlock,
        [switch] $RetryPackageFailure
    )
    if ($Script:DevConfigWingetSourceFailure) {
        throw $Script:DevConfigWingetSourceFailure
    }
    try {
        Invoke-DevConfigRetry -Name $Name -ScriptBlock $ScriptBlock -ShouldRetry {
            param($Failure)
            $RetryPackageFailure -or (Test-DevConfigWingetSourceFailure -Exception $Failure.Exception)
        }
    } catch {
        if (Test-DevConfigWingetSourceFailure -Exception $_.Exception) {
            $Script:DevConfigWingetSourceFailure = "The winget source is unavailable after retries. Remaining package operations are skipped for this run. Check your connection and WinGet source configuration, then run setup again. $($_.Exception.Message)"
            throw $Script:DevConfigWingetSourceFailure
        }
        throw
    }
}

# App Execution Alias stubs can exist without a registered App Installer package, so invoke winget.exe.
function Test-DevConfigWingetCliUsable {
    if (-not (Get-Command winget.exe -ErrorAction SilentlyContinue)) {
        return $false
    }
    try {
        return (Invoke-DevConfigWingetCli -Arguments @('--version')).ExitCode -eq 0
    } catch {
        Write-Verbose "winget.exe is present but could not run: $($_.Exception.Message)"
        return $false
    }
}

# WinGet reports versions as text with optional prefixes or suffixes, so parse before comparing.
function ConvertTo-DevConfigWinGetVersion {
    param(
        [AllowNull()] [AllowEmptyString()] [string] $Text
    )
    if (-not $Text) {
        return $null
    }
    $match = [regex]::Match($Text, '(\d+)\.(\d+)(?:\.(\d+))?')
    if (-not $match.Success) {
        return $null
    }
    $build = if ($match.Groups[3].Success) { $match.Groups[3].Value } else { '0' }
    return [version]"$($match.Groups[1].Value).$($match.Groups[2].Value).$build"
}

# winget.exe runs in a fresh process, so it is the only source that reflects an in-place update:
# the module resolves the engine version once and keeps reporting it for the life of this process.
function Get-DevConfigWinGetVersion {
    param(
        [switch] $CliOnly
    )

    # Skip the call when the alias is missing so a bare machine does not log a failed launch.
    if (Get-Command winget.exe -ErrorAction SilentlyContinue) {
        try {
            $result = Invoke-DevConfigWingetCli -Arguments @('--version')
            if ($result.ExitCode -eq 0) {
                $fromCli = ConvertTo-DevConfigWinGetVersion -Text ([string]$result.Output)
                if ($fromCli) {
                    return $fromCli
                }
            }
        } catch {
            Write-Verbose "winget.exe --version could not run: $($_.Exception.Message)"
        }
    }

    if ($CliOnly -or $Script:DevConfigWinGetMode -eq 'Cli') {
        return $null
    }

    try {
        return ConvertTo-DevConfigWinGetVersion -Text ([string](Get-WinGetVersion -ErrorAction Stop))
    } catch {
        Write-Verbose "Get-WinGetVersion failed: $($_.Exception.Message)"
        return $null
    }
}

# Quiet by design: this runs on every invocation, including the follow-up verification.
function Test-DevConfigWinGetTargetVersion {
    # An unreadable version means WinGet is missing or broken, which the update path repairs.
    $current = Get-DevConfigWinGetVersion -CliOnly
    if (-not $current) {
        return $false
    }

    # Store and Windows builds can lead the pinned release; never downgrade them.
    return ($current -ge $Script:DevConfigWinGetTargetVersion)
}

# WinGet can report its previous version briefly after updating itself in place.
function Wait-DevConfigWinGetVersionSettled {
    for ($attempt = 1; $attempt -le 5; $attempt++) {
        if (Test-DevConfigWinGetTargetVersion) {
            return $true
        }
        if ($attempt -eq 1) {
            Write-Host '  (Updated -- just waiting for WinGet to report its new version...)' -ForegroundColor DarkGray
        }
        Start-Sleep -Seconds 3
    }
    return $false
}

# Update runs only when the installed version does not meet the pinned target.
function Update-DevConfigWinget {
    $current = Get-DevConfigWinGetVersion
    if ($current) {
        Write-Host "  WinGet $current -> $Script:DevConfigWinGetTargetVersion" -ForegroundColor DarkGray
    }

    Write-Host '  (This can take a few minutes.)' -ForegroundColor DarkGray
    try {
        Install-DevConfigWinGetRelease
        if (Wait-DevConfigWinGetVersionSettled) {
            return
        }
        Set-DevConfigStepUnverified -Reason 'WinGet was updated, but it is still reporting its previous version. Re-run to confirm.'
        return
    } catch {
        Write-Host "  WinGet update did not complete: $($_.Exception.Message)" -ForegroundColor Yellow
    }

    # If the update fails, winget.exe may still be usable for package operations.
    if (Test-DevConfigWingetCliUsable) {
        Write-Host '  Falling back to the built-in winget command instead.' -ForegroundColor Yellow
        $Script:DevConfigWinGetMode = 'Cli'
    }

    if (Get-DevConfigWinGetVersion) {
        Set-DevConfigStepUnverified -Reason "WinGet could not be updated to $Script:DevConfigWinGetTargetVersion. The version on this machine still works, so the run carries on -- update App Installer from the Microsoft Store when convenient."
    } else {
        Set-DevConfigStepUnverified -Reason 'WinGet could not be updated and is not reporting a version at all. Update App Installer from the Microsoft Store, then run this again.'
    }
}

function Test-DevConfigWingetPackageInstalled {
    param(
        [Parameter(Mandatory)] [string] $Id,
        # Accepts an installed version that has an update, for apps that update themselves.
        [switch] $AnyVersion
    )
    if ($Script:DevConfigWinGetMode -eq 'Cli') {
        $listed = Invoke-DevConfigWingetSourceOperation -Name "winget list $Id" -ScriptBlock {
            $result = Invoke-DevConfigWingetCli -Arguments @('list', '--id', $Id, '--exact', '--source', 'winget', '--accept-source-agreements')
            if ($result.ExitCode -ne 0 -and $result.ExitCode -ne $Script:DevConfigWingetNotFound) {
                throw [Runtime.InteropServices.COMException]::new("winget list $Id failed with exit code $($result.ExitCode)", $result.ExitCode)
            }
            return $result
        }
        if ($listed.ExitCode -eq $Script:DevConfigWingetNotFound) {
            return $false
        }
        if ($AnyVersion) {
            return $true
        }
        # useLatest requires the package to be current, not only installed, so match the module path.
        return -not (Test-DevConfigWingetUpgradeAvailable -Id $Id)
    }

    # EqualsCaseInsensitive avoids ambiguous substring matches.
    $pkg = Invoke-DevConfigWingetSourceOperation -Name "WinGet package query $Id" -ScriptBlock {
        Get-WinGetPackage -Id $Id -Source winget -MatchOption EqualsCaseInsensitive -ErrorAction Stop
    }
    if (-not $pkg) {
        return $false
    }
    if ($AnyVersion) {
        return $true
    }

    # useLatest requires the package to be current, not only installed.
    return -not $pkg.IsUpdateAvailable
}

function Get-DevConfigWingetPackageState {
    param(
        [Parameter(Mandatory)] [string] $Id
    )
    if ($Script:DevConfigWinGetMode -eq 'Cli') {
        $listed = Invoke-DevConfigWingetSourceOperation -Name "winget list $Id" -ScriptBlock {
            $result = Invoke-DevConfigWingetCli -Arguments @('list', '--id', $Id, '--exact', '--source', 'winget', '--accept-source-agreements')
            if ($result.ExitCode -ne 0 -and $result.ExitCode -ne $Script:DevConfigWingetNotFound) {
                throw [Runtime.InteropServices.COMException]::new("winget list $Id failed with exit code $($result.ExitCode)", $result.ExitCode)
            }
            return $result
        }
        if ($listed.ExitCode -eq $Script:DevConfigWingetNotFound) {
            return [pscustomobject]@{ State = 'Absent'; Package = $null }
        }
        $state = if (Test-DevConfigWingetUpgradeAvailable -Id $Id) { 'UpgradeAvailable' } else { 'Current' }
        return [pscustomobject]@{ State = $state; Package = $null }
    }

    $pkg = Invoke-DevConfigWingetSourceOperation -Name "WinGet package query $Id" -ScriptBlock {
        Get-WinGetPackage -Id $Id -Source winget -MatchOption EqualsCaseInsensitive -ErrorAction Stop
    }
    if (-not $pkg) {
        return [pscustomobject]@{ State = 'Absent'; Package = $null }
    }
    $state = if ($pkg.IsUpdateAvailable) { 'UpgradeAvailable' } else { 'Current' }
    return [pscustomobject]@{ State = $state; Package = $pkg }
}

# winget list exits 0 whether or not an upgrade exists, and every message it prints is localized.
# The package id is the one token in that output that is never translated, so it is what gets matched.
function Test-DevConfigWingetUpgradeAvailable {
    param(
        [Parameter(Mandatory)] [string] $Id
    )
    $upgrade = Invoke-DevConfigWingetSourceOperation -Name "winget upgrade query $Id" -ScriptBlock {
        $result = Invoke-DevConfigWingetCli -Arguments @('list', '--id', $Id, '--exact', '--source', 'winget', '--upgrade-available', '--accept-source-agreements')
        if ($result.ExitCode -ne 0 -and $result.ExitCode -ne $Script:DevConfigWingetNotFound) {
            throw [Runtime.InteropServices.COMException]::new("winget upgrade query $Id failed with exit code $($result.ExitCode)", $result.ExitCode)
        }
        return $result
    }
    if ($upgrade.ExitCode -ne 0) {
        return $false
    }
    # @() keeps the count valid when nothing matches; under Set-StrictMode a bare $null has no Count.
    return @($upgrade.Output -split '\r?\n' | Where-Object { $_ -match ('(^|\s)' + [regex]::Escape($Id) + '(\s|$)') }).Count -gt 0
}

# A package a user installed without administrator rights, such as uv's portable zip, is registered to that user,
# and WinGet refuses to install or upgrade it from an administrator context (0x8A15007D). For packages marked UserScopeOk
# a per-user copy counts: setup upgrades it as the user and installs machine-wide only when there is none.
# WinGet records what it installs for a user in that user's uninstall list, with the package id. Reading it directly
# needs neither winget.exe nor its localized output, which the earlier per-user listing depended on.
$Script:DevConfigUserUninstallKey = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall'
# The registered version, or $null when there is no per-user copy.
function Get-DevConfigWingetUserRegistration {
    param(
        [Parameter(Mandatory)] [string] $Id
    )
    if (-not (Test-Path -LiteralPath $Script:DevConfigUserUninstallKey)) {
        return $null
    }
    foreach ($key in @(Get-ChildItem -LiteralPath $Script:DevConfigUserUninstallKey -ErrorAction Stop)) {
        # Portable packages are keyed "<id>_<source>"; the value names the id either way.
        if ($key.PSChildName.StartsWith("${Id}_", [StringComparison]::OrdinalIgnoreCase) -or
            [string]$key.GetValue('WinGetPackageIdentifier') -eq $Id) {
            return [string]$key.GetValue('DisplayVersion')
        }
    }
    return $null
}

function Get-DevConfigWingetUserScopeState {
    param(
        [Parameter(Mandatory)] [string] $Id
    )
    $userVersion = Get-DevConfigWingetUserRegistration -Id $Id
    if ($null -eq $userVersion) {
        return 'Absent'
    }
    # Elevated for another account (SYSTEM, another administrator, UAC off), this list is that account's, and WinGet
    # would refuse both the machine install and the user's upgrade; say so instead of failing with an error code.
    if ((Test-DevConfigIsAdmin) -and -not (Test-DevConfigRunsForSignedInUser)) {
        throw "$Id is installed for $([Security.Principal.WindowsIdentity]::GetCurrent().Name) only, and WinGet won't change that copy from an administrator context. Run setup signed in as that account, or uninstall $Id there first."
    }
    # The package query sees the user's copy too. If it can't, the user still has the package, so it counts.
    $state = Get-DevConfigWingetPackageState -Id $Id
    if ($state.State -eq 'UpgradeAvailable') {
        return 'UpgradeAvailable'
    }
    # With a machine-wide copy as well, the query reports the newest installed version; an older user copy still needs
    # its upgrade.
    $userParsed = ConvertTo-DevConfigWinGetVersion -Text $userVersion
    $installedParsed = if ($state.Package -and $state.Package.PSObject.Properties['InstalledVersion']) {
        ConvertTo-DevConfigWinGetVersion -Text ([string]$state.Package.InstalledVersion)
    }
    if ($userParsed -and $installedParsed -and $userParsed -lt $installedParsed) {
        return 'UpgradeAvailable'
    }
    return 'Current'
}
# Runs as the signed-in user, the way they installed it; the elevated account can't change a per-user registration.
function Update-DevConfigWingetUserPackage {
    param(
        [Parameter(Mandatory)] [string] $Id
    )
    $arguments = @('upgrade', '--id', $Id, '--exact', '--source', 'winget', '--scope', 'user', '--silent',
        '--accept-package-agreements', '--accept-source-agreements', '--disable-interactivity')
    Invoke-DevConfigWingetSourceOperation -Name "winget upgrade $Id (per-user)" -ScriptBlock {
        $result = Invoke-DevConfigUserTool -Name 'winget.exe' -Arguments $arguments
        # A COMException with winget's code lets a source failure retry like every other winget call.
        if ($null -eq $result.ExitCode -or $result.ExitCode -notin @(0, $Script:DevConfigWingetNoUpgrade)) {
            throw [Runtime.InteropServices.COMException]::new(
                "winget upgrade $Id (per-user) failed with exit code $($result.ExitCode)", [int]$result.ExitCode)
        }
    }
    for ($attempt = 1; $attempt -le 5; $attempt++) {
        if ((Get-DevConfigWingetUserScopeState -Id $Id) -eq 'Current') {
            return
        }
        Start-Sleep -Seconds 3
    }
    Set-DevConfigStepUnverified -Reason "WinGet upgraded the per-user $Id, but its catalog still doesn't list it as current 15s later. Re-run to confirm."
}

function Get-DevConfigWingetInstallArguments {
    param(
        [Parameter(Mandatory)] [string] $Id,
        [switch] $DisableInteractivity
    )
    return @(
        'install', '--id', $Id, '--exact', '--source', 'winget', '--silent',
        '--accept-package-agreements', '--accept-source-agreements'
        if ($DisableInteractivity) { '--disable-interactivity' }
    )
}

function Get-DevConfigWingetUpgradeArguments {
    param(
        [Parameter(Mandatory)] [string] $Id,
        [switch] $DisableInteractivity
    )
    return @(
        'upgrade', '--id', $Id, '--exact', '--source', 'winget', '--silent',
        '--accept-package-agreements', '--accept-source-agreements'
        if ($DisableInteractivity) { '--disable-interactivity' }
    )
}

# Microsoft.WinGet.Client can keep a thread spinning after the installer has exited 0, so Install-WinGetPackage or
# Update-WinGetPackage never returns. Module installs and upgrades therefore run in a child PowerShell process with a
# deadline. A `winget list` read-back decides whether a stuck or timed-out operation actually finished: setup stops the
# child and continues when the package has been in place for a while, and fails the step when it never shows up.
$Script:DevConfigWinGetModuleTimeoutSeconds    = 3600
$Script:DevConfigWinGetReadBackStartSeconds    = 120
$Script:DevConfigWinGetReadBackIntervalSeconds = 30
$Script:DevConfigWinGetStuckSeconds            = 300

# The script the child process runs. It writes the module's result, or the exception chain, to a JSON file, and the
# module's progress records, as they arrive, to a JSON Lines file. The module writes them from its own threads, so the
# cmdlet runs in a nested runspace whose progress stream the child polls.
function Get-DevConfigWinGetModuleScript {
    param(
        [Parameter(Mandatory)] [ValidateSet('Install', 'Update')] [string] $Operation,
        [Parameter(Mandatory)] [string] $Id,
        [Parameter(Mandatory)] [string] $Manifest,
        [Parameter(Mandatory)] [string] $ResultPath,
        [Parameter(Mandatory)] [string] $ProgressPath
    )
    $quote = { param($Value) "'" + [Management.Automation.Language.CodeGeneration]::EscapeSingleQuotedStringContent($Value) + "'" }
    return @"
`$ErrorActionPreference = 'Stop'
# The module formats download sizes with the current culture; invariant keeps the decimal point a point.
[Globalization.CultureInfo]::DefaultThreadCurrentCulture = [Globalization.CultureInfo]::InvariantCulture
[Globalization.CultureInfo]::CurrentCulture = [Globalization.CultureInfo]::InvariantCulture
`$result = [ordered]@{ Succeeded = `$false; Status = ''; Message = ''; Code = 0; HResults = @(); Types = @() }
`$progressPath = $(& $quote $ProgressPath)
`$ps = [PowerShell]::Create()
`$seen = 0
`$flush = {
    while (`$seen -lt `$ps.Streams.Progress.Count) {
        `$record = `$ps.Streams.Progress[`$seen]
        `$seen++
        `$line = [ordered]@{ status = [string]`$record.StatusDescription; percent = [int]`$record.PercentComplete } | ConvertTo-Json -Compress
        [IO.File]::AppendAllText(`$progressPath, `$line + "``n")
    }
}
try {
    `$null = `$ps.AddScript('param(`$Manifest, `$Id) Import-Module -Name `$Manifest -ErrorAction Stop; $Operation-WinGetPackage -Id `$Id -Source winget -Mode Silent -MatchOption EqualsCaseInsensitive -ErrorAction Stop').AddArgument($(& $quote $Manifest)).AddArgument($(& $quote $Id))
    `$pending = `$ps.BeginInvoke()
    while (-not `$pending.IsCompleted) { . `$flush; Start-Sleep -Milliseconds 200 }
    . `$flush
    `$r = @(`$ps.EndInvoke(`$pending))[-1]
    `$result.Succeeded = [bool]`$r.Succeeded()
    `$result.Status = [string]`$r.Status
    if (-not `$result.Succeeded) {
        `$result.Message = [string]`$r.ErrorMessage()
        if (`$null -ne `$r.ExtendedErrorCode) { `$result.Code = [int]`$r.ExtendedErrorCode.HResult }
    }
} catch {
    `$result.Status = 'Exception'
    `$result.Message = `$_.Exception.Message
    for (`$e = `$_.Exception; `$null -ne `$e; `$e = `$e.InnerException) {
        `$result.HResults += [int]`$e.HResult
        `$result.Types += `$e.GetType().FullName
    }
}
[IO.File]::WriteAllText($(& $quote $ResultPath), (`$result | ConvertTo-Json -Compress))
"@
}

# Whether winget.exe lists the package as done: installed for an install, installed and current for an upgrade.
# $null when it can't tell, for example because winget.exe isn't usable.
function Test-DevConfigWinGetReadBack {
    param(
        [Parameter(Mandatory)] [ValidateSet('Install', 'Update')] [string] $Operation,
        [Parameter(Mandatory)] [string] $Id
    )
    try {
        # App Installer can update while setup runs, leaving the folder PATH named at the start unrunnable, so the
        # read-back finds the current copy each time.
        $winget = if (Get-Command -Name Get-DevConfigSystemToolPath -CommandType Function -ErrorAction SilentlyContinue) { Get-DevConfigSystemToolPath -Name 'winget.exe' }
        if (-not $winget) {
            if (-not (Test-DevConfigWingetCliUsable)) { return $null }
            $winget = 'winget.exe'
        }
        $listed = Invoke-DevConfigNativeCommand -FilePath $winget -TimeoutSeconds 120 `
            -Arguments @('list', '--id', $Id, '--exact', '--source', 'winget', '--accept-source-agreements', '--disable-interactivity')
        if ($listed.ExitCode -eq $Script:DevConfigWingetNotFound) { return $false }
        if ($listed.ExitCode -ne 0) { return $null }
        if ($Operation -eq 'Install') { return $true }
        $upgrade = Invoke-DevConfigNativeCommand -FilePath $winget -TimeoutSeconds 120 `
            -Arguments @('list', '--id', $Id, '--exact', '--source', 'winget', '--upgrade-available', '--accept-source-agreements', '--disable-interactivity')
        if ($upgrade.ExitCode -eq $Script:DevConfigWingetNotFound) { return $true }
        if ($upgrade.ExitCode -ne 0) { return $null }
        return @($upgrade.Output -split '\r?\n' | Where-Object { $_ -match ('(^|\s)' + [regex]::Escape($Id) + '(\s|$)') }).Count -eq 0
    } catch {
        Write-Verbose "winget list read-back for $Id failed: $($_.Exception.Message)"
        return $null
    }
}

# A result shaped like the module's, so callers handle a child's answer and a read-back the same way.
function New-DevConfigWinGetModuleResult {
    param([bool] $Succeeded, [string] $Status, [string] $Message, [int] $Code)
    $result = [pscustomobject]@{
        Status            = $Status
        Message           = $Message
        IsSucceeded       = $Succeeded
        ExtendedErrorCode = if ($Code) { [Runtime.InteropServices.COMException]::new($Message, $Code) } else { $null }
    }
    $result | Add-Member -MemberType ScriptMethod -Name Succeeded -Value { $this.IsSucceeded }
    $result | Add-Member -MemberType ScriptMethod -Name ErrorMessage -Value { $this.Message }
    return $result
}

# Relays the child's progress records that arrived since the last call as step.progress events (see -Progress).
# Only complete lines are read; the rest waits for the next call.
function Send-DevConfigWinGetProgress {
    param(
        [Parameter(Mandatory)] [string] $Path,
        [Parameter(Mandatory)] [ref] $Offset
    )
    if (-not (Get-Command -Name Write-DevConfigStepProgress -CommandType Function -ErrorAction SilentlyContinue)) { return }
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return }
    try {
        $stream = [IO.FileStream]::new($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]'ReadWrite, Delete')
        try {
            if ($stream.Length -le $Offset.Value) { return }
            $null = $stream.Seek($Offset.Value, [IO.SeekOrigin]::Begin)
            $buffer = [byte[]]::new($stream.Length - $Offset.Value)
            $read = $stream.Read($buffer, 0, $buffer.Length)
        } finally {
            $stream.Dispose()
        }
        $text = [Text.Encoding]::UTF8.GetString($buffer, 0, $read)
        $end = $text.LastIndexOf("`n")
        if ($end -lt 0) { return }
        $Offset.Value += [Text.Encoding]::UTF8.GetByteCount($text.Substring(0, $end + 1))
        foreach ($line in $text.Substring(0, $end).Split("`n")) {
            if (-not $line.Trim()) { continue }
            $record = $line | ConvertFrom-Json
            $progress = ConvertFrom-DevConfigWinGetProgressRecord -Status $record.status -Percent $record.percent
            if ($progress) { Write-DevConfigStepProgress @progress }
        }
    } catch {
        Write-Verbose "Could not relay WinGet progress: $($_.Exception.Message)"
    }
}

# Microsoft.WinGet.Client's progress record status is the install state ("Downloading", "Installing", ...), or, while
# downloading with a known size, "<downloaded> MB / <total> MB" with one decimal. Returns the stage, percent and
# bytes, or $null for states other than downloading and installing.
function ConvertFrom-DevConfigWinGetProgressRecord {
    param([string] $Status, [int] $Percent = -1)
    $progress = @{}
    if ($Status -match '^\s*([0-9]+(?:[.,][0-9]+)?) MB / ([0-9]+(?:[.,][0-9]+)?) MB\s*$') {
        $progress.Stage = 'downloading'
        $mb = 1MB
        $progress.Bytes = [long][Math]::Round([double]::Parse($Matches[1].Replace(',', '.'), [Globalization.CultureInfo]::InvariantCulture) * $mb)
        $progress.Total = [long][Math]::Round([double]::Parse($Matches[2].Replace(',', '.'), [Globalization.CultureInfo]::InvariantCulture) * $mb)
    } elseif ($Status -eq 'Downloading') {
        $progress.Stage = 'downloading'
    } elseif ($Status -eq 'Installing') {
        $progress.Stage = 'installing'
    } else {
        return $null
    }
    if ($Percent -ge 0 -and $Percent -le 100) { $progress.Percent = $Percent }
    return $progress
}

# Stops the child and waits for it to go, so nothing it holds outlives the step.
function Stop-DevConfigWinGetChild {
    param([Parameter(Mandatory)] [Diagnostics.Process] $Process)
    try {
        if (-not $Process.HasExited) { $Process.Kill() }
        $null = $Process.WaitForExit(10000)
    } catch {
        Write-Verbose "Could not stop the WinGet process: $($_.Exception.Message)"
    }
}

# winget.exe install or upgrade, for when the module's child process can't run. The same deadline and read-back apply.
# Returns a module-shaped result.
function Invoke-DevConfigWinGetCliFallback {
    param(
        [Parameter(Mandatory)] [ValidateSet('Install', 'Update')] [string] $Operation,
        [Parameter(Mandatory)] [string] $Id,
        [Parameter(Mandatory)] [string] $Reason
    )
    $verb = if ($Operation -eq 'Install') { 'install' } else { 'upgrade' }
    $winget = if (Get-Command -Name Get-DevConfigSystemToolPath -CommandType Function -ErrorAction SilentlyContinue) { Get-DevConfigSystemToolPath -Name 'winget.exe' }
    if (-not $winget) {
        if (-not (Test-DevConfigWingetCliUsable)) {
            throw [InvalidOperationException]::new("The WinGet module process for $verb $Id $Reason, and winget.exe isn't usable.")
        }
        $winget = 'winget.exe'
    }
    Write-Host "  The WinGet module process for $verb $Id $Reason Using winget.exe instead." -ForegroundColor Yellow
    $arguments = if ($Operation -eq 'Install') { Get-DevConfigWingetInstallArguments -Id $Id -DisableInteractivity } else { Get-DevConfigWingetUpgradeArguments -Id $Id -DisableInteractivity }
    try {
        $r = Invoke-DevConfigNativeCommand -FilePath $winget -Arguments $arguments -TimeoutSeconds $Script:DevConfigWinGetModuleTimeoutSeconds
    } catch [TimeoutException] {
        if (Test-DevConfigWinGetReadBack -Operation $Operation -Id $Id) {
            return New-DevConfigWinGetModuleResult -Succeeded $true -Status 'ConfirmedByReadBack'
        }
        throw
    }
    if ($r.ExitCode -eq 0) { return New-DevConfigWinGetModuleResult -Succeeded $true -Status 'Ok' }
    if ($r.ExitCode -eq $Script:DevConfigWingetNoUpgrade) { return New-DevConfigWinGetModuleResult -Succeeded $false -Status 'NoApplicableUpgrade' }
    return New-DevConfigWinGetModuleResult -Succeeded $false -Status 'InstallError' -Message "winget.exe exit code $($r.ExitCode)" -Code $r.ExitCode
}
# Runs Install-WinGetPackage or Update-WinGetPackage in a child process and returns its result. Throws what the
# module threw, with the HRESULT that tells a source outage from a package failure, or a TimeoutException when the
# child neither finished nor left the package in place.
function Invoke-DevConfigWinGetModuleCall {
    param(
        [Parameter(Mandatory)] [ValidateSet('Install', 'Update')] [string] $Operation,
        [Parameter(Mandatory)] [string] $Id
    )
    $manifest = Get-DevConfigWinGetModuleManifest
    if (-not $manifest) { throw 'The WinGet module is not installed for all users.' }
    $work = Join-Path ([IO.Path]::GetTempPath()) ('devconfig-winget-' + [guid]::NewGuid().ToString('N'))
    $null = New-Item -ItemType Directory -Path $work -Force
    $resultPath = Join-Path $work 'result.json'
    $progressPath = Join-Path $work 'progress.jsonl'
    $script = Get-DevConfigWinGetModuleScript -Operation $Operation -Id $Id -Manifest $manifest -ResultPath $resultPath -ProgressPath $progressPath
    $progressRead = [ref]0L
    $shell = Join-Path $PSHOME $(if ($PSVersionTable.PSEdition -eq 'Core') { 'pwsh.exe' } else { 'powershell.exe' })
    $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($script))
    $verb = if ($Operation -eq 'Install') { 'install' } else { 'upgrade' }
    $process = $null
    try {
        $process = Start-Process -FilePath $shell -PassThru -NoNewWindow `
            -ArgumentList @('-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-EncodedCommand', $encoded) `
            -RedirectStandardOutput (Join-Path $work 'out.txt') -RedirectStandardError (Join-Path $work 'err.txt')
        # Hold the handle so Windows PowerShell can still read the exit code.
        try { $null = $process.Handle } catch { Write-Verbose 'Could not hold a handle on the WinGet process.' }
        $timer = [Diagnostics.Stopwatch]::StartNew()
        $nextBeat = 60
        $nextReadBack = $Script:DevConfigWinGetReadBackStartSeconds
        $doneSince = $null
        while (-not $process.HasExited) {
            $elapsed = $timer.Elapsed.TotalSeconds
            if ($elapsed -ge $Script:DevConfigWinGetModuleTimeoutSeconds) {
                Stop-DevConfigWinGetChild -Process $process
                if (Test-DevConfigWinGetReadBack -Operation $Operation -Id $Id) {
                    Write-Host "  WinGet didn't return after $verb $Id, but winget list shows it in place; continuing." -ForegroundColor DarkYellow
                    return New-DevConfigWinGetModuleResult -Succeeded $true -Status 'ConfirmedByReadBack'
                }
                throw [TimeoutException]::new("winget $verb $Id didn't finish within $([Math]::Round($Script:DevConfigWinGetModuleTimeoutSeconds / 60)) minutes, so it was stopped, and winget list doesn't show it in place.")
            }
            if ($elapsed -ge $nextReadBack) {
                $nextReadBack = $elapsed + $Script:DevConfigWinGetReadBackIntervalSeconds
                if (Test-DevConfigWinGetReadBack -Operation $Operation -Id $Id) {
                    if ($null -eq $doneSince) { $doneSince = $elapsed }
                    if ($elapsed - $doneSince -ge $Script:DevConfigWinGetStuckSeconds) {
                        Stop-DevConfigWinGetChild -Process $process
                        Write-Host "  WinGet kept running after $verb $Id finished; winget list shows it in place, so setup stopped it and continues." -ForegroundColor DarkYellow
                        return New-DevConfigWinGetModuleResult -Succeeded $true -Status 'ConfirmedByReadBack'
                    }
                } else {
                    $doneSince = $null
                }
            }
            if ($elapsed -ge $nextBeat) {
                Write-Host "  still working -- $([int]$timer.Elapsed.TotalMinutes)m so far" -ForegroundColor DarkGray
                $nextBeat += 60
            }
            Send-DevConfigWinGetProgress -Path $progressPath -Offset $progressRead
            Start-Sleep -Milliseconds 250
        }
        $process.WaitForExit()
        Send-DevConfigWinGetProgress -Path $progressPath -Offset $progressRead
        if (-not (Test-Path -LiteralPath $resultPath -PathType Leaf)) {
            # The child couldn't run, for example because a PowerShell 7 upgrade earlier in this run is still replacing
            # its files. winget.exe does the same work without it.
            $errorText = (Get-Content -LiteralPath (Join-Path $work 'err.txt') -Raw -ErrorAction SilentlyContinue)
            $reason = "exited ($($process.ExitCode)) without a result. $([string]$errorText)".Trim()
            return Invoke-DevConfigWinGetCliFallback -Operation $Operation -Id $Id -Reason $reason
        }
        $answer = [IO.File]::ReadAllText($resultPath) | ConvertFrom-Json
        if ($answer.Status -ne 'Exception') {
            return New-DevConfigWinGetModuleResult -Succeeded ([bool]$answer.Succeeded) -Status $answer.Status -Message $answer.Message -Code ([int]$answer.Code)
        }
        # Keep the HRESULT that Test-DevConfigWingetSourceFailure and the RPC fallback look for.
        $hresults = @($answer.HResults | ForEach-Object { [int]$_ })
        $code = @($hresults | Where-Object { $_ -in @(-1978335217, -1978335163, -1978335157, -2147023174) } | Select-Object -First 1)
        if ($code.Count -eq 0 -and @($answer.Types) -contains 'Microsoft.WinGet.Client.Engine.Exceptions.CatalogConnectException') { $code = @(-1978335217) }
        if ($code.Count -eq 0) { $code = @($hresults | Select-Object -First 1) }
        throw [Runtime.InteropServices.COMException]::new([string]$answer.Message, $(if ($code.Count) { $code[0] } else { -2147467259 }))
    } finally {
        if ($process -and -not $process.HasExited) {
            Stop-DevConfigWinGetChild -Process $process
        }
        Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
    }
}

function Install-DevConfigWingetPackage {    param(
        [Parameter(Mandatory)] [string] $Id,
        [switch] $AllowCliFallback,
        [switch] $DisableInteractivity
    )
    Invoke-DevConfigWingetSourceOperation -Name "winget install $Id" -RetryPackageFailure -ScriptBlock {
        if ($Script:DevConfigWinGetMode -eq 'Cli') {
            $r = Invoke-DevConfigWingetCli -Arguments (Get-DevConfigWingetInstallArguments -Id $Id -DisableInteractivity:$DisableInteractivity)
            if ($r.ExitCode -ne 0 -and $r.ExitCode -ne $Script:DevConfigWingetNoUpgrade) {
                throw [Runtime.InteropServices.COMException]::new("winget install $Id failed with exit code $($r.ExitCode)", $r.ExitCode)
            }
            return
        }

        try {
            $result = Invoke-DevConfigWinGetModuleCall -Operation Install -Id $Id
            # NoApplicableUpgrade means the package is already installed and current.
            if (-not $result.Succeeded() -and $result.Status -ne 'NoApplicableUpgrade') {
                throw [InvalidOperationException]::new("winget install $Id failed: $($result.ErrorMessage())", $result.ExtendedErrorCode)
            }
            return
        } catch {
            $moduleError = $_.Exception.Message
            if (-not $AllowCliFallback -or -not (Test-DevConfigWingetCliUsable)) {
                throw
            }
            Write-Host "  WinGet module install failed; retrying with winget.exe ($moduleError)" -ForegroundColor Yellow
            $r = Invoke-DevConfigWingetCli -Arguments (Get-DevConfigWingetInstallArguments -Id $Id -DisableInteractivity:$DisableInteractivity)
            if ($r.ExitCode -ne 0 -and $r.ExitCode -ne $Script:DevConfigWingetNoUpgrade) {
                throw [Runtime.InteropServices.COMException]::new("winget install $Id failed after module fallback (module: $moduleError; CLI exit: $($r.ExitCode))", $r.ExitCode)
            }
            $Script:DevConfigWinGetMode = 'Cli'
        }
    }
}

function Update-DevConfigWingetPackage {
    param(
        [Parameter(Mandatory)] [string] $Id,
        [switch] $AllowCliFallback,
        [switch] $DisableInteractivity
    )
    Invoke-DevConfigWingetSourceOperation -Name "winget upgrade $Id" -RetryPackageFailure -ScriptBlock {
        if ($Script:DevConfigWinGetMode -eq 'Cli') {
            $r = Invoke-DevConfigWingetCli -Arguments (Get-DevConfigWingetUpgradeArguments -Id $Id -DisableInteractivity:$DisableInteractivity)
            if ($r.ExitCode -ne 0 -and $r.ExitCode -ne $Script:DevConfigWingetNoUpgrade) {
                throw [Runtime.InteropServices.COMException]::new("winget upgrade $Id failed with exit code $($r.ExitCode)", $r.ExitCode)
            }
            return
        }

        try {
            $result = Invoke-DevConfigWinGetModuleCall -Operation Update -Id $Id
            if (-not $result.Succeeded() -and $result.Status -ne 'NoApplicableUpgrade') {
                throw [InvalidOperationException]::new("winget module upgrade $Id failed: $($result.ErrorMessage())", $result.ExtendedErrorCode)
            }
            return
        } catch {
            $moduleError = $_.Exception.Message
            if (-not $AllowCliFallback -or -not (Test-DevConfigWingetCliUsable)) {
                throw
            }
            Write-Host "  WinGet module upgrade failed; retrying with winget.exe ($moduleError)" -ForegroundColor Yellow
            $r = Invoke-DevConfigWingetCli -Arguments (Get-DevConfigWingetUpgradeArguments -Id $Id -DisableInteractivity:$DisableInteractivity)
            if ($r.ExitCode -ne 0 -and $r.ExitCode -ne $Script:DevConfigWingetNoUpgrade) {
                throw [Runtime.InteropServices.COMException]::new("winget upgrade $Id failed after module fallback (module: $moduleError; CLI exit: $($r.ExitCode))", $r.ExitCode)
            }
            $Script:DevConfigWinGetMode = 'Cli'
        }
    }
}

function Ensure-DevConfigWingetPackage {
    param(
        [Parameter(Mandatory)] [string] $Id,
        [switch] $AllowCliFallback,
        [switch] $DisableInteractivity
    )

    $state = Get-DevConfigWingetPackageState -Id $Id
    switch ($state.State) {
        'Current' {
            return 'already-current'
        }
        'UpgradeAvailable' {
            Update-DevConfigWingetPackage -Id $Id -AllowCliFallback:$AllowCliFallback -DisableInteractivity:$DisableInteractivity
            $action = 'upgraded'
        }
        'Absent' {
            Install-DevConfigWingetPackage -Id $Id -AllowCliFallback:$AllowCliFallback -DisableInteractivity:$DisableInteractivity
            $action = 'installed'
        }
        default {
            throw "Unknown WinGet package state '$($state.State)' for '$Id'."
        }
    }

    Wait-DevConfigWingetPackageSettled -Id $Id
    if ((Get-DevConfigWingetPackageState -Id $Id).State -ne 'Current') {
        throw "WinGet did not verify '$Id' as installed and current after $action."
    }
    return $action
}

# Get-WinGetPackage catalog reads can lag after install, so wait before checking the result.
function Wait-DevConfigWingetPackageSettled {
    param(
        [Parameter(Mandatory)] [string] $Id,
        [switch] $AnyVersion
    )
    for ($attempt = 1; $attempt -le 5; $attempt++) {
        if (Test-DevConfigWingetPackageInstalled -Id $Id -AnyVersion:$AnyVersion) {
            return
        }
        if ($attempt -eq 1) {
            Write-Host '  (Installed -- just waiting for it to finish registering...)' -ForegroundColor DarkGray
        }
        Start-Sleep -Seconds 3
    }
    $state = if ($AnyVersion) { 'installed' } else { 'current' }
    Set-DevConfigStepUnverified -Reason "WinGet reported $Id installed, but its catalog still doesn't list it as $state 15s later. It's on the machine -- re-run to confirm."
}

function Invoke-DevConfigInnoCleanup {
    param(
        [Parameter(Mandatory)] [string] $DisplayName,
        [Parameter(Mandatory)] [string] $Publisher,
        [Parameter(Mandatory)] [ValidateSet('user', 'machine')] [string] $Scope
    )
    $hive = if ($Scope -eq 'user') { 'HKCU' } else { 'HKLM' }
    foreach ($root in @("${hive}:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall",
            "${hive}:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall")) {
        if (-not (Test-Path -LiteralPath $root)) { continue }
        $keys = Get-ChildItem -LiteralPath $root -ErrorAction Stop |
            Where-Object { $_.PSChildName -like '*_is1' }
        foreach ($key in $keys) {
            $entry = Get-ItemProperty -LiteralPath $key.PSPath -ErrorAction Stop
            if (-not $entry.PSObject.Properties['DisplayName'] -or
                $entry.DisplayName -notin @($DisplayName, "$DisplayName (User)") -or
                -not $entry.PSObject.Properties['Publisher'] -or $entry.Publisher -ne $Publisher) {
                continue
            }
            $command = $entry.PSObject.Properties['UninstallString']
            if (-not $command) {
                throw "The registered $DisplayName uninstaller is missing. Repair its installation and retry."
            }
            $match = [regex]::Match([string]$command.Value, '(?i)^(?:"(?<Path>[^"]+\\unins[0-9]+\.exe)"|(?<Path>[^\s"]+\\unins[0-9]+\.exe))$')
            $path = [Environment]::ExpandEnvironmentVariables($match.Groups['Path'].Value)
            if (-not $match.Success -or $path -notmatch '^(?:[a-zA-Z]:\\|\\\\[^\\]+\\[^\\]+\\)') {
                throw "The registered $DisplayName Inno uninstaller is not a supported executable path. Repair its installation and retry."
            }
            Invoke-DevConfigCleanupCommand -FilePath $path `
                -Arguments @('/VERYSILENT', '/SUPPRESSMSGBOXES', '/NORESTART', '/SP-') | Out-Null
        }
    }
}

function Invoke-DevConfigPackageCleanup {
    param(
        [Parameter(Mandatory)] [string[]] $Ids,
        [hashtable] $InnoUninstall,
        [AllowEmptyCollection()] [string[]] $MsixFamilies = @(),
        [switch] $CheckOnly
    )
    $failures = @()
    $operation = if ($CheckOnly) { 'list' } else { 'uninstall' }
    # Large MSI removals such as Azure CLI can take over 15 minutes on slower machines.
    $timeoutSeconds = if ($CheckOnly) { 900 } else { 3600 }

    # An MSIX goes first, by its package family (name and publisher), for every user and from the provisioned list.
    # WinGet's machine-scope uninstall of one installed for other users or provisioned fails with access denied;
    # afterwards WinGet finds none.
    $MsixFamilies = @($MsixFamilies | Where-Object { $_ })
    if ($MsixFamilies.Count -gt 0) {
        try {
            $installed = @(foreach ($family in $MsixFamilies) {
                Get-AppxPackage -AllUsers -Name ($family -split '_')[0] -ErrorAction Stop | Where-Object { $_.PackageFamilyName -eq $family }
            })
            # A provisioned package's full name is <name>_<version>_<architecture>_<resource>_<publisher id>.
            $provisioned = @(Get-AppxProvisionedPackage -Online -ErrorAction Stop | Where-Object {
                $parts = $_.PackageName -split '_'
                $parts.Count -eq 5 -and "$($parts[0])_$($parts[4])" -in $MsixFamilies
            })
            if ($CheckOnly) {
                if ($installed.Count + $provisioned.Count -gt 0) {
                    return $false
                }
            } else {
                foreach ($package in $provisioned) {
                    Remove-AppxProvisionedPackage -Online -PackageName $package.PackageName -ErrorAction Stop | Out-Null
                }
                foreach ($package in $installed) {
                    Remove-AppxPackage -Package $package.PackageFullName -AllUsers -ErrorAction Stop
                }
            }
        } catch {
            $failures += "$($MsixFamilies -join ', ') (MSIX): $($_.Exception.Message)"
        }
    }

    foreach ($id in $Ids) {
        foreach ($scope in @('user', 'machine')) {
            try {
                if (-not $CheckOnly -and $InnoUninstall) {
                    Invoke-DevConfigInnoCleanup @InnoUninstall -Scope $scope
                }
                $arguments = @($operation, $id)
                if (-not $CheckOnly) {
                    $arguments += '--silent'
                    # Without it WinGet refuses when several versions are installed, as SDKs often are. Uninstall doesn't
                    # update WinGet first, and clients before 1.8 reject the flag, so it is added only where it's known.
                    if (-not (Get-Variable -Name DevConfigWingetAllVersions -Scope Script -ErrorAction SilentlyContinue)) {
                        $version = Get-DevConfigWinGetVersion -CliOnly
                        $Script:DevConfigWingetAllVersions = $null -ne $version -and $version -ge [version]'1.8'
                    }
                    if ($Script:DevConfigWingetAllVersions) {
                        $arguments += '--all-versions'
                    }
                }
                $arguments += '--exact', '--scope', $scope, '--disable-interactivity', '--accept-source-agreements'
                $result = Invoke-DevConfigCleanupCommand -FilePath 'winget.exe' -Arguments $arguments `
                    -SuccessCodes @(0, $Script:DevConfigWingetNotFound) -TimeoutSeconds $timeoutSeconds `
                    -Unelevated:($scope -eq 'user' -and -not $CheckOnly)
                if ($CheckOnly -and $result.ExitCode -eq 0) {
                    return $false
                }
            } catch {
                $failures += "$id ($scope): $($_.Exception.Message)"
            }
        }

        try {
            $packages = @(Get-AppxPackage -AllUsers -Name $id -ErrorAction Stop)
            if ($CheckOnly) {
                if ($packages.Count -gt 0) {
                    return $false
                }
            } else {
                foreach ($package in $packages) {
                    Remove-AppxPackage -Package $package.PackageFullName -AllUsers -ErrorAction Stop
                }
            }
        } catch {
            $failures += "$id (MSIX): $($_.Exception.Message)"
        }
    }

    if ($failures.Count -gt 0) {
        throw ($failures -join "`n")
    }
    if ($CheckOnly) {
        return $true
    }
}
