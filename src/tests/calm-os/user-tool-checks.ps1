<#
.SYNOPSIS
  Elevated setup searches only admin-only folders, takes WinGet from App Installer, and runs per-user tools as the user.
#>
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$sourceRoot = Join-Path $PSScriptRoot '..\..\windows-dev-config'
$stepsDir = Join-Path $sourceRoot 'steps'
function Import-DevConfigSteps {
    . (Join-Path $stepsDir '_elevation.ps1')
    . (Join-Path $stepsDir '_environment.ps1')
       foreach ($name in 'Test-DevConfigAdminOnlyDirectory', 'Test-DevConfigRunsForSignedInUser', 'Invoke-DevConfigUserTool',
        'Test-DevConfigUserTool', 'Get-DevConfigSystemToolPath', 'Get-DevConfigUnelevatedScript', 'Update-DevConfigSessionPath',
        'Invoke-DevConfigCleanupCommand', 'Invoke-DevConfigProcess', 'Get-DevConfigRunsForSignedInUser', 'Test-DevConfigIsLocalBuiltInAdministrator', 'Get-DevConfigSessionId', 'Invoke-DevConfigNativeCommand',
        'Reset-DevConfigModulePath', 'Get-DevConfigProgramFilesRoots', 'Test-DevConfigIsAdmin', 'Get-DevConfigPathValue',
        'New-DevConfigUserOutputFile', 'Read-DevConfigUserOutputFile', 'New-DevConfigAdminOnlyFolder') {
        Set-Item -Path "Function:\script:$name" -Value (Get-Item "Function:\$name").ScriptBlock
    }
}
Import-DevConfigSteps

$script:passed = 0
$script:failed = 0
function Check([string] $Name, [scriptblock] $Action) {
    try {
        & $Action
        $script:passed++
        Write-Host "PASS  $Name"
    } catch {
        $script:failed++
        Write-Host "FAIL  $Name`: $($_.Exception.Message)" -ForegroundColor Red
    } finally {
        Import-DevConfigSteps
        Remove-Variable -Name DevConfigRunsForSignedInUser -Scope Script -ErrorAction SilentlyContinue
        Remove-Variable -Name DevConfigUserToolFound -Scope Script -ErrorAction SilentlyContinue
        $script:DevConfigMachinePathOnly = $false
    }
}
function Assert($Condition, [string] $Message) {
    if (-not $Condition) { throw $Message }
}

$system32 = [Environment]::GetFolderPath('System')
$work = Join-Path ([IO.Path]::GetTempPath()) ('user-tool-checks-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $work | Out-Null
$originalPath = $env:Path
$originalLocation = Get-Location
try {
    Check 'Only folders that only administrators can change count as admin-only' {
        Assert (Test-DevConfigAdminOnlyDirectory -Path $system32) 'System32 must count as admin-only.'
        Assert (Test-DevConfigAdminOnlyDirectory -Path '%SystemRoot%\System32') 'Environment variables must expand.'
        Assert (Test-DevConfigAdminOnlyDirectory -Path $system32.Replace('\', '/')) 'Forward slashes must be accepted.'
        Assert (-not (Test-DevConfigAdminOnlyDirectory -Path $work)) 'A folder in the user temp folder must not count.'
        Assert (-not (Test-DevConfigAdminOnlyDirectory -Path (Join-Path $system32 'no-such-folder-here'))) 'A missing folder must not count.'
        Assert (-not (Test-DevConfigAdminOnlyDirectory -Path '\\localhost\C$\Windows\System32')) 'A network path must not count.'
        Assert (-not (Test-DevConfigAdminOnlyDirectory -Path "$($system32.Substring(0, 2))\")) 'A drive root users can add folders to must not count.'
        Push-Location -LiteralPath $system32
        try {
            Assert (-not (Test-DevConfigAdminOnlyDirectory -Path $system32.Substring(0, 2))) 'A drive-relative entry must not count.'
        } finally {
            Pop-Location
        }
    }

    Check 'A desktop session elevated for its own user needs the limited token; tools never run as administrator there' {
        if ([Diagnostics.Process]::GetCurrentProcess().SessionId -ne 0 -and -not [Security.Principal.WindowsIdentity]::GetCurrent().IsSystem) {
            Assert (Get-DevConfigRunsForSignedInUser) 'This desktop session belongs to the current user.'
        }
        $script = Get-DevConfigUnelevatedScript -FilePath 'tool' -OutputPath 'C:\out.txt' -TimeoutSeconds 60
        $guard = $script.IndexOf('IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)')
        Assert ($guard -gt 0 -and $guard -lt $script.IndexOf('Get-Command')) 'The task must refuse administrator rights before it looks up the tool.'
    }

    $winget = 'C:\Fixture\WindowsApps\Microsoft.DesktopAppInstaller_1.0.0.0_x64__8wekyb3d8bbwe\winget.exe'
    $wingetDir = [IO.Path]::GetDirectoryName($winget)
    $machineValue = "$system32;$work;C:\Missing\Tools"
    $userValue = 'C:\UserTools;C:\Users\Someone\AppData\Local\Microsoft\WindowsApps'
    function Set-PathFixture([bool] $Admin, [bool] $SignedInUser, [bool] $Flag) {
        $script:fixtureAdmin = $Admin
        $script:fixtureSignedIn = $SignedInUser
        $script:DevConfigMachinePathOnly = $Flag
        function script:Test-DevConfigIsAdmin { $script:fixtureAdmin }
        function script:Test-DevConfigRunsForSignedInUser { $script:fixtureSignedIn }
        function script:Get-DevConfigSystemToolPath { param($Name) $winget }
        function script:Get-DevConfigPathValue { param($Scope) if ($Scope -eq 'Machine') { $machineValue } else { $userValue } }
    }

    Check 'Elevated for the signed-in user: admin-only machine folders, App Installer first, no user PATH' {
        Set-PathFixture -Admin $true -SignedInUser $true -Flag $true
        Update-DevConfigSessionPath
        Assert ($env:Path -eq "$wingetDir;$system32") "Unexpected PATH: $env:Path"
    }

    Check 'Elevated as another administrator or SYSTEM: that account keeps its own user PATH' {
        Set-PathFixture -Admin $true -SignedInUser $false -Flag $true
        Update-DevConfigSessionPath
        Assert ($env:Path -eq "$wingetDir;$system32;$userValue") "Unexpected PATH: $env:Path"
    }

    Check 'Unelevated runs and callers without the flag keep the full PATH' {
        foreach ($case in @(@($false, $true), @($true, $false))) {
            Set-PathFixture -Admin $case[0] -SignedInUser $true -Flag $case[1]
            Update-DevConfigSessionPath
            Assert ($env:Path -eq "$machineValue;$userValue") "Unexpected PATH: $env:Path"
        }
    }
    $env:Path = $originalPath

    Check 'WinGet is accepted only from the App Installer package under Program Files\WindowsApps' {
        $root = Join-Path $work 'ProgramFiles'
        $trusted = Join-Path $root 'WindowsApps\Microsoft.DesktopAppInstaller_1.25.0.0_x64__8wekyb3d8bbwe'
        $userCopy = Join-Path $work 'UserApps\Microsoft.DesktopAppInstaller_9.0.0.0_x64__8wekyb3d8bbwe'
        foreach ($dir in @($trusted, $userCopy, (Join-Path $root 'Escape'))) {
            New-Item -ItemType Directory -Path $dir -Force | Out-Null
            [IO.File]::WriteAllText((Join-Path $dir 'winget.exe'), '')
        }
        $script:fixtureRoot = $root
        function script:Get-DevConfigProgramFilesRoots { , @($script:fixtureRoot) }
        function script:Get-AppxPackage { param($Name) $script:packages }
        $script:packages = @(
            [pscustomobject]@{ Version = '9.0.0.0'; InstallLocation = $userCopy }
            [pscustomobject]@{ Version = '8.0.0.0'; InstallLocation = (Join-Path $root 'WindowsApps\Microsoft.DesktopAppInstaller_x\..\..\Escape') }
            [pscustomobject]@{ Version = '1.25.0.0'; InstallLocation = $trusted }
        )
        $found = Get-DevConfigSystemToolPath -Name 'winget.exe'
        Assert ($found -eq (Join-Path $trusted 'winget.exe')) "Expected the App Installer copy, got $found"
        $script:packages = @($script:packages | Select-Object -First 2)
        Assert ($null -eq (Get-DevConfigSystemToolPath -Name 'winget.exe')) 'A copy outside Program Files\WindowsApps must be refused.'
        Remove-Item Function:\script:Get-AppxPackage
    }

    Check 'Per-user tools run as the signed-in user, and in this process for another account' {
        # Setup runs them in its user phase; only cleanup still reaches them elevated.
        $Script:DevConfigAction = 'Uninstall'
        $script:runs = @()
        function script:Test-DevConfigIsAdmin { $true }
        function script:Invoke-DevConfigUnelevatedCommand { param($FilePath, $Arguments, $TimeoutSeconds) $script:runs += "user:$FilePath"; [pscustomobject]@{ ExitCode = 0; Output = '' } }
        function script:Invoke-DevConfigNativeCommand { param($FilePath, $Arguments, $TimeoutSeconds) $script:runs += "here:$FilePath"; [pscustomobject]@{ ExitCode = 0; Output = '' } }
        function script:Test-DevConfigRunsForSignedInUser { $true }
        function script:Get-DevConfigSessionId { 1 }
        Invoke-DevConfigUserTool -Name 'copilot' | Out-Null
        Invoke-DevConfigCleanupCommand -FilePath 'no-such-tool-on-the-elevated-path' -Unelevated | Out-Null
        Assert ($script:runs -join '|') -eq 'user:copilot|user:no-such-tool-on-the-elevated-path' "Unexpected runs: $($script:runs -join '|')"

        # No desktop (SSH, WinRM): fail rather than run the user's tool as administrator.
        function script:Get-DevConfigSessionId { 0 }
        $threw = $false
        try { Invoke-DevConfigUserTool -Name 'copilot' | Out-Null } catch { $threw = $_.Exception.Message -like '*no desktop*' }
        Assert $threw 'A session without a desktop must refuse per-user tools.'
        Assert ($script:runs.Count -eq 2) 'Nothing may run in a session without a desktop.'

        # Another account: the tool resolves here, to an .exe or .cmd and never to a .ps1 shim.
        $shims = Join-Path $work 'shims'
        New-Item -ItemType Directory -Path $shims -Force | Out-Null
        [IO.File]::WriteAllText((Join-Path $shims 'devtool.ps1'), 'exit 9')
        [IO.File]::WriteAllText((Join-Path $shims 'devtool.cmd'), '@exit /b 0')
        $env:Path = "$shims;$originalPath"
        function script:Test-DevConfigRunsForSignedInUser { $false }
        $script:runs = @()
        Invoke-DevConfigUserTool -Name 'devtool' | Out-Null
        Assert ($script:runs[0] -eq "here:$(Join-Path $shims 'devtool.cmd')") "Expected the .cmd shim, got $($script:runs[0])"
        $env:Path = $originalPath
    }

    Check 'The user-side task script picks the .cmd shim under a Restricted execution policy' {
        $shims = Join-Path $work 'restricted'
        New-Item -ItemType Directory -Path $shims -Force | Out-Null
        [IO.File]::WriteAllText((Join-Path $shims 'devtool.ps1'), 'Write-Output ps1')
        [IO.File]::WriteAllText((Join-Path $shims 'devtool.cmd'), '@echo cmd-ran')
        $output = Join-Path $work 'restricted.txt'
        # The elevated side creates the file; the task only replaces its contents.
        [IO.File]::WriteAllText($output, '')
        $script = Get-DevConfigUnelevatedScript -FilePath 'devtool' -OutputPath $output -TimeoutSeconds 60
        $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($script))
        $env:Path = "$shims;$originalPath"
        $shell = Join-Path $system32 'WindowsPowerShell\v1.0\powershell.exe'
        & $shell -NoProfile -NonInteractive -ExecutionPolicy Restricted -EncodedCommand $encoded | Out-Null
        $exit = $LASTEXITCODE
        $env:Path = $originalPath
        if (Test-DevConfigIsAdmin) {
            # From an elevated test shell the script gets administrator rights, so its guard must refuse.
            Assert ($exit -eq 1 -and [IO.File]::ReadAllText($output) -match 'got administrator rights') "The guard did not refuse ($exit)."
        } else {
            Assert ($exit -eq 0) "The task script failed ($exit): $([IO.File]::ReadAllText($output))"
            Assert ([IO.File]::ReadAllText($output) -match 'cmd-ran') "Expected the .cmd output: $([IO.File]::ReadAllText($output))"
        }
    }

    Check 'The task never creates or replaces its output file, only rewrites it' {
        $missing = Join-Path $work 'not-created.txt'
        $script = Get-DevConfigUnelevatedScript -FilePath 'where.exe' -Arguments @('/q', 'cmd.exe') -OutputPath $missing -TimeoutSeconds 60
        Assert ($script -notmatch 'WriteAllText|FileMode\]::(Create|OpenOrCreate)') 'The task must not be able to create the output file.'
        $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($script))
        & (Join-Path $system32 'WindowsPowerShell\v1.0\powershell.exe') -NoProfile -NonInteractive -EncodedCommand $encoded | Out-Null
        Assert (-not (Test-Path -LiteralPath $missing)) 'A missing output file must stay missing.'
    }

    Check 'The elevated side reads only a regular file, without following reparse points' {
        $regular = Join-Path $work 'regular-output.txt'
        [IO.File]::WriteAllText($regular, "line one`r`nline two")
        Assert ((Read-DevConfigUserOutputFile -Path $regular) -eq "line one`r`nline two") 'A regular file must read back unchanged.'
        $refused = $null
        try { Read-DevConfigUserOutputFile -Path $work | Out-Null } catch { $refused = $_ }
        Assert ($null -ne $refused) 'A folder must be refused.'
        $linked = Join-Path $work 'hardlink-output.txt'
        New-Item -ItemType HardLink -Path $linked -Target $regular | Out-Null
        $refused = $null
        try { Read-DevConfigUserOutputFile -Path $linked | Out-Null } catch { $refused = $_.Exception.Message }
        Assert ($refused -like '*not a regular file*') "A file with a second name must be refused: $refused"
        Remove-Item -LiteralPath $linked -Force
        $symlink = Join-Path $work 'symlink-output.txt'
        $created = $false
        try { New-Item -ItemType SymbolicLink -Path $symlink -Target $regular -ErrorAction Stop | Out-Null; $created = $true } catch { }
        if ($created) {
            $refused = $null
            try { Read-DevConfigUserOutputFile -Path $symlink | Out-Null } catch { $refused = $_.Exception.Message }
            Assert ($refused -like '*not a regular file*') "A symbolic link must be refused, not followed: $refused"
        } else {
            Write-Host '  (symbolic links need Developer Mode or administrator rights here; that case was not run)' -ForegroundColor DarkGray
        }
    }

    Check 'Elevated, the output file sits in a new admin-only folder and the user may only write it' {
        if (-not (Test-DevConfigIsAdmin)) {
            Write-Host '  (needs an elevated test shell; not run)' -ForegroundColor DarkGray
            return
        }
        $created = New-DevConfigUserOutputFile
        try {
            $folderAcl = Get-Acl -LiteralPath $created.Folder
            Assert ($folderAcl.AreAccessRulesProtected) 'The folder must not inherit permissions.'
            $user = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
            $others = @($folderAcl.Access | Where-Object { $_.IdentityReference.Translate([Security.Principal.SecurityIdentifier]).Value -notin @('S-1-5-18', 'S-1-5-32-544') })
            # Traverse only, so the task can reach its file even without Bypass traverse checking.
            Assert ($others.Count -eq 1 -and $others[0].IdentityReference.Translate([Security.Principal.SecurityIdentifier]).Value -eq $user -and
                ([int]$others[0].FileSystemRights -band -bnot [int][Security.AccessControl.FileSystemRights]'Traverse, Synchronize') -eq 0) 'Besides administrators and SYSTEM, only the user may pass through the folder.'
            $userRules = @((Get-Acl -LiteralPath $created.Path).Access | Where-Object { $_.IdentityReference.Translate([Security.Principal.SecurityIdentifier]).Value -eq $user })
            $forbidden = [int][Security.AccessControl.FileSystemRights]'Delete, ChangePermissions, TakeOwnership, ReadData'
            Assert ($userRules.Count -eq 1 -and ([int]$userRules[0].FileSystemRights -band $forbidden) -eq 0) 'The user may only write the file.'
            Assert ((Read-DevConfigUserOutputFile -Path $created.Path) -eq '') 'A new output file is empty.'
            Assert (([int]$userRules[0].FileSystemRights -band [int][Security.AccessControl.FileSystemRights]'Write, ReadAttributes') -eq [int][Security.AccessControl.FileSystemRights]'Write, ReadAttributes') 'The task must be able to open the file for writing.'
        } finally {
            Remove-Item -LiteralPath $created.Folder -Recurse -Force
        }
    }

    Check 'A lookup that cannot run is an error, not a missing tool' {
        $script:lookup = $null
        function script:Invoke-DevConfigUserTool { param($Name, $Arguments, $TimeoutSeconds) if ($script:lookup -is [scriptblock]) { & $script:lookup } else { $script:lookup } }
        $script:lookup = [pscustomobject]@{ ExitCode = 0; Output = '' }
        Assert (Test-DevConfigUserTool -Name 'copilot') 'Exit 0 means found.'
        # Each per-user run is a new sign-in that waits out unreachable PATH shares again; a short deadline flagged real tools.
        $tokens = $null; $errors = $null
        $ast = [Management.Automation.Language.Parser]::ParseInput(${function:Test-DevConfigUserTool}.ToString(), [ref]$tokens, [ref]$errors)
        Assert (-not $ast.Find({ param($n) $n -is [Management.Automation.Language.CommandParameterAst] -and $n.ParameterName -eq 'TimeoutSeconds' }, $true)) 'The user-tool lookup must keep the default per-user deadline.'
        $script:lookups = 0
        function script:Invoke-DevConfigUserTool { param($Name, $Arguments, $TimeoutSeconds) $script:lookups++; if ($script:lookup -is [scriptblock]) { & $script:lookup } else { $script:lookup } }
        Assert (Test-DevConfigUserTool -Name 'copilot') 'A found tool stays found.'
        Assert ($script:lookups -eq 0) 'A tool found once must not be searched for again.'
        $script:lookup = [pscustomobject]@{ ExitCode = 1; Output = '' }
        Assert (-not (Test-DevConfigUserTool -Name 'rustup')) 'A silent exit 1 means not found.'
        Assert (-not (Test-DevConfigUserTool -Name 'rustup') -and $script:lookups -eq 2) 'A miss must be searched for again.'
        foreach ($lookup in @([pscustomobject]@{ ExitCode = 1; Output = 'Per-user task failed' }, [pscustomobject]@{ ExitCode = 2; Output = '' }, { throw 'Task Scheduler is unavailable' })) {
            $script:lookup = $lookup
            $threw = $false
            try { Test-DevConfigUserTool -Name 'npm' | Out-Null } catch { $threw = $true }
            Assert $threw "A failed lookup must throw: $lookup"
        }
    }

    Check 'Invoke-DevConfigProcess never runs a program from the current folder' {
        $planted = Join-Path $work 'planted'
        New-Item -ItemType Directory -Path $planted -Force | Out-Null
        Copy-Item -LiteralPath (Join-Path $system32 'whoami.exe') -Destination (Join-Path $planted 'devconfig-planted.exe')
        Set-Location -LiteralPath $planted
        [Environment]::CurrentDirectory = $planted
        $ran = $false
        try {
            Invoke-DevConfigProcess -FilePath 'devconfig-planted.exe' -TimeoutSeconds 30 -NoNewWindow | Out-Null
            $ran = $true
        } catch {
            $ran = $false
        } finally {
            Set-Location -LiteralPath $originalLocation
            [Environment]::CurrentDirectory = $originalLocation.ProviderPath
        }
        Assert (-not $ran) 'A program in the current folder ran.'
    }

    Check 'Step files never resolve or run a per-user tool in the elevated process' {
        $perUser = @('copilot', 'rustup', 'npm', 'npm.cmd', 'tsc', 'code', 'code.cmd', 'uv', 'uvx', 'uvw', 'pymanager', 'pymanager.exe')
        $problems = @()
        foreach ($file in Get-ChildItem -LiteralPath $stepsDir -Filter *.ps1) {
            $tokens = $null
            $errors = $null
            $ast = [Management.Automation.Language.Parser]::ParseFile($file.FullName, [ref]$tokens, [ref]$errors)
            foreach ($command in $ast.FindAll({ param($n) $n -is [Management.Automation.Language.CommandAst] }, $true)) {
                $name = $command.GetCommandName()
                $elements = @($command.CommandElements)
                $target = $null
                for ($i = 1; $i -lt $elements.Count; $i++) {
                    $element = $elements[$i]
                    if ($element -is [Management.Automation.Language.CommandParameterAst] -and $element.ParameterName -in @('FilePath', 'Name') -and ($i + 1) -lt $elements.Count) {
                        $target = $elements[$i + 1].Extent.Text.Trim("'", '"')
                    } elseif ($null -eq $target -and $i -eq 1 -and $element -isnot [Management.Automation.Language.CommandParameterAst]) {
                        $target = $element.Extent.Text.Trim("'", '"')
                    }
                }
                if ($target -notin $perUser -and $target -notmatch '^\$pymanager$') { continue }
                $unelevated = @($elements | Where-Object { $_ -is [Management.Automation.Language.CommandParameterAst] -and $_.ParameterName -eq 'Unelevated' }).Count -gt 0
                if ($name -in @('Get-Command', 'Invoke-DevConfigNativeCommand', 'Invoke-DevConfigProcess') -or
                    ($name -eq 'Invoke-DevConfigCleanupCommand' -and -not $unelevated)) {
                    $problems += "$($file.Name):$($command.Extent.StartLineNumber) $($command.Extent.Text)"
                }
            }
        }
        Assert ($problems.Count -eq 0) "Per-user tools run elevated:`n$($problems -join "`n")"
    }

    Check 'uv in user folders is listed and removed by the user-side script, not the administrator session' {
        . (Join-Path $stepsDir 'packages.ps1')
        # Fixture AppData roots, so the real uv folders of whoever runs the tests are never touched.
        $savedLocal = $env:LOCALAPPDATA
        $savedRoaming = $env:APPDATA
        $lockedFile = $locked = $stuck = $stuckDir = $null
        $env:LOCALAPPDATA = Join-Path $work 'local'
        $env:APPDATA = Join-Path $work 'roaming'
        try {
            New-Item -ItemType Directory -Path (Join-Path $env:LOCALAPPDATA 'uv'), $env:APPDATA -Force | Out-Null
            # Characters outside the console code page must survive the round trip.
            $userBin = Join-Path $work ('uvbin-' + [char]0xFC + [char]0x20AC)
            New-Item -ItemType Directory -Path $userBin -Force | Out-Null
            foreach ($name in 'uv.exe', 'uvx.exe', 'uv.cmd') { [IO.File]::WriteAllText((Join-Path $userBin $name), '') }
            # A read-only copy must still be removed, as Remove-Item -Force did before.
            [IO.File]::SetAttributes((Join-Path $userBin 'uvx.exe'), [IO.FileAttributes]::ReadOnly)
            # A copy the user may not delete (as in an admin-only folder) is skipped, and the sweep goes on.
            $locked = Join-Path $work 'uvlocked'
            New-Item -ItemType Directory -Path $locked -Force | Out-Null
            $lockedFile = Join-Path $locked 'uvw.exe'
            [IO.File]::WriteAllText($lockedFile, '')
            $me = [Security.Principal.WindowsIdentity]::GetCurrent().User
            $denyFile = [Security.AccessControl.FileSystemAccessRule]::new($me, 'Delete, WriteAttributes', 'Deny')
            $denyFolder = [Security.AccessControl.FileSystemAccessRule]::new($me, 'DeleteSubdirectoriesAndFiles', 'Deny')
            $acl = Get-Acl -LiteralPath $lockedFile; $acl.AddAccessRule($denyFile); Set-Acl -LiteralPath $lockedFile -AclObject $acl
            $acl = Get-Acl -LiteralPath $locked; $acl.AddAccessRule($denyFolder); Set-Acl -LiteralPath $locked -AclObject $acl
            $userPath = "`"$work\Quoted Folder`";$work\No\Such\Folder;relative\bin;\\uv-fixture-server\share;$locked;$userBin;$($userBin.Replace('\', '/'))"
            $shell = Join-Path $system32 'WindowsPowerShell\v1.0\powershell.exe'
            $script:userScript = Get-DevConfigUserUvScript -UserPath $userPath
            $script:calls = @()
            function Invoke-DevConfigUserTool {
                param($Name, $Arguments, $TimeoutSeconds)
                $script:calls += $Name
                $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($script:userScript))
                $output = & $Name -NoProfile -NonInteractive -EncodedCommand $encoded 2>&1 | Out-String
                [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = $output }
            }
            $expected = @($lockedFile, (Join-Path $userBin 'uv.exe'), (Join-Path $userBin 'uvx.exe'), (Join-Path $env:LOCALAPPDATA 'uv'))
            $listed = @(Invoke-DevConfigUserUvFile)
            Assert ($script:calls[0] -eq $shell) "The lookup must run System32 PowerShell as the user: $($script:calls[0])"
            Assert (($listed -join ';') -eq ($expected -join ';')) "Expected each uv program and the AppData folder once, names intact: $($listed -join ';')"
            Assert ([IO.File]::Exists($expected[1])) 'Listing must not delete.'

            $script:userScript = Get-DevConfigUserUvScript -UserPath $userPath -Remove
            Invoke-DevConfigUserUvFile -Remove | Out-Null
            Assert (-not (Test-Path -LiteralPath $expected[1]) -and -not (Test-Path -LiteralPath $expected[2]) -and -not (Test-Path -LiteralPath $expected[3])) 'Remove must delete uv.exe, uvx.exe and the AppData folder.'
            Assert ([IO.File]::Exists($lockedFile)) 'A copy the user may not delete must be left for the administrator sweep.'

            # In uv's own AppData folder, a file that can't be deleted is a failure, and the rest is still removed.
            $stuckDir = Join-Path $env:LOCALAPPDATA 'uv\python'
            New-Item -ItemType Directory -Path $stuckDir -Force | Out-Null
            $stuck = Join-Path $stuckDir 'a.exe'
            [IO.File]::WriteAllText($stuck, '')
            [IO.File]::WriteAllText((Join-Path $env:LOCALAPPDATA 'uv\b.txt'), '')
            $acl = Get-Acl -LiteralPath $stuck; $acl.AddAccessRule($denyFile); Set-Acl -LiteralPath $stuck -AclObject $acl
            $acl = Get-Acl -LiteralPath $stuckDir; $acl.AddAccessRule($denyFolder); Set-Acl -LiteralPath $stuckDir -AclObject $acl
            $message = ''
            try { Invoke-DevConfigUserUvFile -Remove | Out-Null } catch { $message = $_.Exception.Message }
            Assert ($message -like "*failed (2)*$(Join-Path $env:LOCALAPPDATA 'uv')*") "A stuck AppData file must be reported: $message"
            Assert (-not (Test-Path -LiteralPath (Join-Path $env:LOCALAPPDATA 'uv\b.txt'))) 'The rest of the AppData folder must still be removed.'
            Assert ([IO.File]::Exists((Join-Path $userBin 'uv.cmd'))) 'Only the uv programs and folders may be deleted.'

            # Every part of Remove-DevConfigUv runs, and every failure is reported together.
            $script:machineLookups = 0
            function Get-DevConfigUvMachinePath { $script:machineLookups++ }
            function Test-DevConfigUserTool { param($Name) throw 'uv lookup failed' }
            function Invoke-DevConfigPackageCleanup { param($Ids) throw 'package uninstall failed' }
            function Invoke-DevConfigUserTool { param($Name, $Arguments, $TimeoutSeconds) [pscustomobject]@{ ExitCode = 1; Output = 'The per-user task got administrator rights' } }
            $message = ''
            try { Remove-DevConfigUv -Id 'astral-sh.uv' } catch { $message = $_.Exception.Message }
            Assert ($message -like '*uv lookup failed*' -and $message -like '*package uninstall failed*' -and $message -like '*administrator rights*') "Every failure must be reported: $message"
            Assert ($script:machineLookups -eq 1) 'The administrator sweep must still run, through the stub.'
        } finally {
            $env:LOCALAPPDATA = $savedLocal
            $env:APPDATA = $savedRoaming
            foreach ($item in @($lockedFile, $locked, $stuck, $stuckDir)) {
                if ($item -and (Test-Path -LiteralPath $item)) {
                    $acl = Get-Acl -LiteralPath $item
                    foreach ($rule in @($acl.Access | Where-Object { $_.AccessControlType -eq 'Deny' })) { [void]$acl.RemoveAccessRule($rule) }
                    Set-Acl -LiteralPath $item -AclObject $acl
                }
            }
        }
    }
    Check 'dev-config.ps1 trims PATH right after elevating, before PowerShell 7 or any phase runs' {
        $tokens = $null
        $errors = $null
        $ast = [Management.Automation.Language.Parser]::ParseFile((Join-Path $sourceRoot 'dev-config.ps1'), [ref]$tokens, [ref]$errors)
        $statements = @($ast.EndBlock.Statements)
        $flag = [array]::FindIndex([object[]]$statements, [Predicate[object]]{ param($s) $s.Extent.Text -match '^\$Script:DevConfigMachinePathOnly\s*=\s*\$true$' })
        $elevate = [array]::FindIndex([object[]]$statements, [Predicate[object]]{ param($s) $s.Extent.Text -match '(?m)^\s*Invoke-DevConfigElevate ' })
        $refresh = [array]::FindIndex([object[]]$statements, [Predicate[object]]{ param($s) $s.Extent.Text -eq 'Update-DevConfigSessionPath' })
        $ensure = [array]::FindIndex([object[]]$statements, [Predicate[object]]{ param($s) $s.Extent.Text -match 'Invoke-DevConfigEnsurePwsh' })
        Assert ($flag -ge 0 -and $flag -lt $elevate) 'The machine-PATH flag must be set before elevating.'
        Assert ($refresh -eq $elevate + 1) 'PATH must be refreshed right after Invoke-DevConfigElevate.'
        Assert ($ensure -gt $refresh) 'PowerShell 7 setup must run after the PATH refresh.'
    }
} finally {
    $env:Path = $originalPath
    Set-Location -LiteralPath $originalLocation
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host "Results: $script:passed passed, $script:failed failed."
if ($script:failed -gt 0) { exit 1 }
exit 0
