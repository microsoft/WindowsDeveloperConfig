<#
.SYNOPSIS
  Handles elevation, relaunch arguments, and the single-run guard.
#>

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$Script:DevConfigRunMutex = $null

# The mutex prevents concurrent machine-wide WinGet and registry changes from overlapping. The user phase changes only
# its own account, so each signed-in user has their own lock for it.
function Enter-DevConfigSingleInstance {
    $name = if ($Script:DevConfigScope -eq 'User') { 'Local\WindowsDevConfigSetup-User' } else { 'Global\WindowsDevConfigSetup' }
    try {
        $mutex = [System.Threading.Mutex]::new($false, $name)
    } catch [System.UnauthorizedAccessException] {
        # Another account's run holds a lock this account can't open.
        return $false
    }
    try {
        $acquired = $mutex.WaitOne(0)
    } catch [System.Threading.AbandonedMutexException] {
        # An abandoned mutex grants ownership to this process.
        $acquired = $true
    }

    if (-not $acquired) {
        $mutex.Dispose()
        return $false
    }

    $Script:DevConfigRunMutex = $mutex
    return $true
}

# Release the mutex before the final pause so a completed run does not block the next start.
function Exit-DevConfigSingleInstance {
    if (-not $Script:DevConfigRunMutex) {
        return
    }
    try {
        $Script:DevConfigRunMutex.ReleaseMutex()
    } catch {
        Write-Verbose "The run lock was already released: $($_.Exception.Message)"
    }
    $Script:DevConfigRunMutex.Dispose()
    $Script:DevConfigRunMutex = $null
}

function Test-DevConfigIsAdmin {
    $id = [System.Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = [System.Security.Principal.WindowsPrincipal]::new($id)
    return $principal.IsInRole([System.Security.Principal.WindowsBuiltInRole]::Administrator)
}

# The script the limited task runs. It carries every helper Invoke-DevConfigNativeCommand calls, since the task's
# PowerShell loads none of setup's files.
function Get-DevConfigUnelevatedScript {
    param(
        [Parameter(Mandatory)] [string] $FilePath,
        [string[]] $Arguments = @(),
        [Parameter(Mandatory)] [string] $OutputPath,
        [Parameter(Mandatory)] [int] $TimeoutSeconds
    )
    $fileLiteral = [Management.Automation.Language.CodeGeneration]::EscapeSingleQuotedStringContent($FilePath)
    $outputLiteral = [Management.Automation.Language.CodeGeneration]::EscapeSingleQuotedStringContent($OutputPath)
    $argumentLiterals = @($Arguments | ForEach-Object {
        "'" + [Management.Automation.Language.CodeGeneration]::EscapeSingleQuotedStringContent($_) + "'"
    })
    $resetHelper = ${function:Reset-DevConfigModulePath}.ToString()
    $nativeHelper = ${function:Invoke-DevConfigNativeCommand}.ToString()
    return @"
function Reset-DevConfigModulePath { $resetHelper }
function Invoke-DevConfigNativeCommand { $nativeHelper }
# The file already exists and only its contents may change: the user can't create, delete or replace it.
function Write-DevConfigTaskOutput([string] `$Text) {
    `$stream = [IO.FileStream]::new('$outputLiteral', [IO.FileMode]::Truncate, [IO.FileAccess]::Write)
    try {
        `$bytes = [Text.UTF8Encoding]::new(`$false).GetBytes(`$Text)
        `$stream.Write(`$bytes, 0, `$bytes.Length)
    } finally {
        `$stream.Dispose()
    }
}
try {
    # Task Scheduler ignores the limited run level in some setups; never run the user's tools as administrator.
    `$principal = [Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent())
    if (`$principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        throw 'The per-user task got administrator rights, so it did not run the tool.'
    }
    # An .exe or .cmd, never a .ps1 shim the task's execution policy may block.
    `$command = Get-Command -Name '$fileLiteral' -CommandType Application -ErrorAction Stop | Select-Object -First 1
    `$result = Invoke-DevConfigNativeCommand -FilePath `$command.Source -Arguments @($($argumentLiterals -join ', ')) -TimeoutSeconds $TimeoutSeconds
    Write-DevConfigTaskOutput `$result.Output
    if (`$null -eq `$result.ExitCode) { exit 1 }
    exit `$result.ExitCode
} catch {
    Write-DevConfigTaskOutput `$_.Exception.Message
    if (`$_.Exception -is [TimeoutException]) { exit 258 }
    exit 1
}
"@
}

# The limited task returns its output in a file. Reading a file the user could choose, by name, as administrator would
# let the user point that read at a file only administrators can see. So the elevated side makes a new folder that only
# administrators and SYSTEM can change, creates the file in it, and lets the user write that one file's contents; it
# reads the result through a handle that doesn't follow reparse points and refuses anything but a regular file.
# A new folder under %ProgramData% that only administrators and SYSTEM can change. TraverseUser lets that account pass
# through it to a file it was given, even where policy takes away Bypass traverse checking; it can't list the folder or
# create, rename or delete anything in it.
function New-DevConfigAdminOnlyFolder {
    param(
        [Parameter(Mandatory)] [string] $Prefix,
        [Security.Principal.SecurityIdentifier] $TraverseUser
    )
    $parent = [Environment]::GetFolderPath('CommonApplicationData')
    if ($parent -notmatch '^[A-Za-z]:\\[^:]+$' -or ([IO.DirectoryInfo]::new($parent).Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        throw "ProgramData isn't a local folder: '$parent'."
    }
    $folder = [IO.Path]::Combine($parent, $Prefix + [guid]::NewGuid().ToString('N'))
    $owners = @('S-1-5-18', 'S-1-5-32-544')
    $acl = [Security.AccessControl.DirectorySecurity]::new()
    $acl.SetOwner([Security.Principal.SecurityIdentifier]::new('S-1-5-32-544'))
    $acl.SetAccessRuleProtection($true, $false)
    foreach ($sid in $owners) {
        $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new(
            [Security.Principal.SecurityIdentifier]::new($sid), 'FullControl', 'ContainerInherit, ObjectInherit', 'None', 'Allow'))
    }
    if ($TraverseUser) {
        $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new($TraverseUser, 'Traverse, Synchronize', 'None', 'None', 'Allow'))
    }
    if ($PSVersionTable.PSEdition -eq 'Core') {
        [IO.FileSystemAclExtensions]::Create([IO.DirectoryInfo]::new($folder), $acl)
    } else {
        [IO.Directory]::CreateDirectory($folder, $acl) | Out-Null
    }
    # CreateDirectory also succeeds on a folder that someone else made first under the same name.
    if (([IO.DirectoryInfo]::new($folder).Attributes -band [IO.FileAttributes]::ReparsePoint) -or
        (Get-Acl -LiteralPath $folder).GetOwner([Security.Principal.SecurityIdentifier]).Value -notin $owners) {
        throw "A folder setup just created isn't owned by administrators: $folder"
    }
    return $folder
}

# The limited task returns its output in a file. Reading a file the user could choose, by name, as administrator would
# let the user point that read at a file only administrators can see. So the elevated side makes a new folder that only
# administrators and SYSTEM can change, creates the file in it, and lets the user write that one file's contents; it
# reads the result through a handle that doesn't follow reparse points and refuses anything but a regular file.
function New-DevConfigUserOutputFile {
    $user = [Security.Principal.WindowsIdentity]::GetCurrent().User
    $folder = New-DevConfigAdminOnlyFolder -Prefix 'CalmOS-user-command-' -TraverseUser $user
    try {
        $path = [IO.Path]::Combine($folder, 'output.txt')
        $acl = [Security.AccessControl.FileSecurity]::new()
        $acl.SetOwner([Security.Principal.SecurityIdentifier]::new('S-1-5-32-544'))
        $acl.SetAccessRuleProtection($true, $false)
        foreach ($sid in @('S-1-5-18', 'S-1-5-32-544')) {
            $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new(
                [Security.Principal.SecurityIdentifier]::new($sid), 'FullControl', 'Allow'))
        }
        # The task runs as this account with a limited token and opens the file for writing, which Windows also asks
        # attribute and permission reads for. No read of the contents, delete, rename or permission change.
        $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new(
            $user, 'Write, ReadAttributes, ReadPermissions, Synchronize', 'Allow'))
        # CreateNew fails rather than open a file that is already there.
        if ($PSVersionTable.PSEdition -eq 'Core') {
            $stream = [IO.FileSystemAclExtensions]::Create([IO.FileInfo]::new($path), [IO.FileMode]::CreateNew,
                [Security.AccessControl.FileSystemRights]::Write, [IO.FileShare]::None, 4096, [IO.FileOptions]::None, $acl)
        } else {
            $stream = [IO.FileStream]::new($path, [IO.FileMode]::CreateNew, [Security.AccessControl.FileSystemRights]::Write,
                [IO.FileShare]::None, 4096, [IO.FileOptions]::None, $acl)
        }
        $stream.Dispose()
    } catch {
        Remove-Item -LiteralPath $folder -Recurse -Force -ErrorAction SilentlyContinue
        throw
    }
    return [pscustomobject]@{ Folder = $folder; Path = $path }
}
function Read-DevConfigUserOutputFile {
    param(
        [Parameter(Mandatory)] [string] $Path
    )
    if (-not ('DevConfigUserOutputFile' -as [type])) {
        # Windows PowerShell compiles through files in the temp folder, which is the user's own under admin approval; an
        # admin-only folder keeps the user from swapping the compiled helper before it loads.
        $compileFolder = if ($PSVersionTable.PSEdition -ne 'Core' -and (Test-DevConfigIsAdmin)) { New-DevConfigAdminOnlyFolder -Prefix 'CalmOS-compile-' }
        $savedTemp = $env:TEMP
        $savedTmp = $env:TMP
        if ($compileFolder) { $env:TEMP = $compileFolder; $env:TMP = $compileFolder }
        try {
        Add-Type -TypeDefinition @'
using System;
using System.ComponentModel;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using Microsoft.Win32.SafeHandles;

public static class DevConfigUserOutputFile
{
    [StructLayout(LayoutKind.Sequential)]
    private struct FileInformation
    {
        public uint Attributes;
        public System.Runtime.InteropServices.ComTypes.FILETIME CreationTime;
        public System.Runtime.InteropServices.ComTypes.FILETIME LastAccessTime;
        public System.Runtime.InteropServices.ComTypes.FILETIME LastWriteTime;
        public uint VolumeSerialNumber;
        public uint SizeHigh;
        public uint SizeLow;
        public uint NumberOfLinks;
        public uint IndexHigh;
        public uint IndexLow;
    }

    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    private static extern SafeFileHandle CreateFileW(string name, uint access, uint share, IntPtr security, uint disposition, uint flags, IntPtr template);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool GetFileInformationByHandle(SafeFileHandle handle, out FileInformation information);

    public static string Read(string path)
    {
        // GENERIC_READ, FILE_SHARE_READ, OPEN_EXISTING, FILE_FLAG_OPEN_REPARSE_POINT. Without backup semantics a folder
        // can't be opened at all.
        using (SafeFileHandle handle = CreateFileW(path, 0x80000000, 1, IntPtr.Zero, 3, 0x00200000, IntPtr.Zero))
        {
            if (handle.IsInvalid)
            {
                throw new Win32Exception(Marshal.GetLastWin32Error());
            }
            FileInformation information;
            if (!GetFileInformationByHandle(handle, out information))
            {
                throw new Win32Exception(Marshal.GetLastWin32Error());
            }
            // FILE_ATTRIBUTE_DIRECTORY or FILE_ATTRIBUTE_REPARSE_POINT, or a second name for the same file.
            if ((information.Attributes & 0x410) != 0 || information.NumberOfLinks != 1)
            {
                throw new IOException("The per-user output is not a regular file: " + path);
            }
            using (FileStream stream = new FileStream(handle, FileAccess.Read))
            using (StreamReader reader = new StreamReader(stream, new UTF8Encoding(false), true))
            {
                return reader.ReadToEnd();
            }
        }
    }
}
'@
        } finally {
            $env:TEMP = $savedTemp
            $env:TMP = $savedTmp
            if ($compileFolder) { Remove-Item -LiteralPath $compileFolder -Recurse -Force -ErrorAction SilentlyContinue }
        }
    }
    return [DevConfigUserOutputFile]::Read($Path)
}

function Invoke-DevConfigUnelevatedCommand {
    param(
        [Parameter(Mandatory)] [string] $FilePath,
        [string[]] $Arguments = @(),
        [ValidateRange(1, 86400)] [int] $TimeoutSeconds = 900
    )
    if (-not (Test-DevConfigIsAdmin)) {
        return Invoke-DevConfigNativeCommand -FilePath $FilePath -Arguments $Arguments -TimeoutSeconds $TimeoutSeconds
    }

    $taskName = 'WindowsDevConfigUserCommand-' + [guid]::NewGuid().ToString('N')
    $registered = $false
    $output = $null
    try {
        $output = New-DevConfigUserOutputFile
        $command = Get-DevConfigUnelevatedScript -FilePath $FilePath -Arguments $Arguments -OutputPath $output.Path -TimeoutSeconds $TimeoutSeconds
        $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($command))
        $shell = Join-Path ([Environment]::GetFolderPath('Windows')) 'System32\WindowsPowerShell\v1.0\powershell.exe'
        $action = New-ScheduledTaskAction -Execute $shell -Argument "-NoProfile -NonInteractive -WindowStyle Hidden -EncodedCommand $encoded"
        $user = [Security.Principal.WindowsIdentity]::GetCurrent().Name
        $principal = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive -RunLevel Limited
        $settings = New-ScheduledTaskSettingsSet -ExecutionTimeLimit (New-TimeSpan -Seconds ($TimeoutSeconds + 60)) `
            -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
        Register-ScheduledTask -TaskName $taskName -Action $action -Principal $principal -Settings $settings -Force | Out-Null
        $registered = $true
        $timer = [Diagnostics.Stopwatch]::StartNew()
        $nextProgress = 60
        $hasStarted = $false
        Start-ScheduledTask -TaskName $taskName
        do {
            Start-Sleep -Milliseconds 500
            $task = Get-ScheduledTask -TaskName $taskName
            $info = Get-ScheduledTaskInfo -TaskName $taskName
            # A new task reports 0x41303 until its first run.
            $hasStarted = $hasStarted -or $task.State -eq 'Running' -or $info.LastTaskResult -ne 0x41303
            if (-not $hasStarted -and $timer.Elapsed.TotalSeconds -ge 30) {
                throw 'Per-user cleanup could not start. Sign in with the account running this script and retry.'
            }
            if ($timer.Elapsed.TotalSeconds -ge ($TimeoutSeconds + 30)) {
                throw "The per-user command timed out: $FilePath $($Arguments -join ' ')."
            }
            if ($timer.Elapsed.TotalSeconds -ge $nextProgress) {
                Write-Host "  still working -- $([int]$timer.Elapsed.TotalMinutes)m so far" -ForegroundColor DarkGray
                $nextProgress += 60
            }
        } while (-not $hasStarted -or $task.State -in @('Running', 'Queued'))

        $exitCode = [BitConverter]::ToInt32([BitConverter]::GetBytes([uint32]$info.LastTaskResult), 0)
        if ($exitCode -eq 258) {
            throw "The per-user command timed out: $FilePath $($Arguments -join ' ')."
        }
        return [pscustomobject]@{ ExitCode = $exitCode; Output = Read-DevConfigUserOutputFile -Path $output.Path }
    } finally {
        if ($registered) {
            if ((Get-ScheduledTask -TaskName $taskName).State -in @('Running', 'Queued')) {
                Stop-ScheduledTask -TaskName $taskName
            }
            Unregister-ScheduledTask -TaskName $taskName -Confirm:$false | Out-Null
        }
        if ($output) { Remove-Item -LiteralPath $output.Folder -Recurse -Force }
    }
}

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
# Admin-owned copies of tools elevated setup needs, found without PATH, which can hold folders the user can write.
# WinGet comes from the App Installer package under Program Files\WindowsApps. $null when missing.
function Get-DevConfigSystemToolPath {
    param(
        [Parameter(Mandatory)] [ValidateSet('winget.exe', 'where.exe')] [string] $Name
    )
    if ($Name -ne 'winget.exe') {
        $path = [IO.Path]::Combine([Environment]::GetFolderPath('System'), $Name)
        if (Test-Path -LiteralPath $path -PathType Leaf) { return $path }
        return $null
    }
    $roots = @(Get-DevConfigProgramFilesRoots)
    if (Get-Command 'Get-AppxPackage' -ErrorAction SilentlyContinue) {
        foreach ($package in @(Get-AppxPackage -Name Microsoft.DesktopAppInstaller -ErrorAction SilentlyContinue |
            Sort-Object { [version]$_.Version } -Descending)) {
            if (-not $package.InstallLocation) { continue }
            $candidate = [IO.Path]::GetFullPath((Join-Path $package.InstallLocation 'winget.exe'))
            foreach ($root in $roots) {
                if ($candidate.StartsWith("$root\WindowsApps\Microsoft.DesktopAppInstaller_", [StringComparison]::OrdinalIgnoreCase) -and
                    (Test-Path -LiteralPath $candidate -PathType Leaf)) {
                    return $candidate
                }
            }
        }
    }
    return $null
}

# Whether a folder and every folder above it can be changed only by administrators, SYSTEM or TrustedInstaller.
# Missing folders, links and network paths fail, since a user could create or redirect them. .NET only, so no
# command lookup runs while PATH may still hold user folders.
function Test-DevConfigAdminOnlyDirectory {
    param(
        [Parameter(Mandatory)] [string] $Path
    )
    $trusted = @('S-1-5-18', 'S-1-5-32-544', 'S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464')
    try {
        $expanded = [Environment]::ExpandEnvironmentVariables($Path.Trim())
        # Only full local paths; "C:" alone means the current folder on that drive.
        if ($expanded -notmatch '^[A-Za-z]:[\\/]') { return $false }
        $full = [IO.Path]::GetFullPath($expanded)
        $writeRights = 0x2 -bor 0x4 -bor 0x10 -bor 0x100 -bor 0x40000000
        $replaceRights = 0x10000 -bor 0x40 -bor 0x40000 -bor 0x80000 -bor 0x10000000
        $directory = [IO.DirectoryInfo]::new($full)
        $isTarget = $true
        while ($null -ne $directory) {
            if (-not $directory.Exists) { return $false }
            if ($directory.Attributes -band [IO.FileAttributes]::ReparsePoint) { return $false }
            $acl = if ($PSVersionTable.PSEdition -eq 'Core') {
                [IO.FileSystemAclExtensions]::GetAccessControl($directory)
            } else {
                $directory.GetAccessControl()
            }
            if ($acl.GetOwner([Security.Principal.SecurityIdentifier]).Value -notin $trusted) { return $false }
            # A missing DACL lets everyone in.
            $descriptor = [Security.AccessControl.RawSecurityDescriptor]::new($acl.GetSecurityDescriptorBinaryForm(), 0)
            if ($null -eq $descriptor.DiscretionaryAcl) { return $false }
            $unsafe = if ($isTarget) { $writeRights -bor $replaceRights } else { $replaceRights }
            foreach ($rule in $acl.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier])) {
                if ($rule.AccessControlType -ne 'Allow' -or $rule.IdentityReference.Value -in $trusted) { continue }
                # An inherit-only rule on the folder itself still applies to the programs in it; above it, it doesn't.
                # CREATOR OWNER (S-1-3-0) resolves to whoever creates the file, here an administrator.
                if (($rule.PropagationFlags -band [Security.AccessControl.PropagationFlags]::InheritOnly) -and
                    (-not $isTarget -or $rule.IdentityReference.Value -eq 'S-1-3-0')) { continue }
                if ([int]$rule.FileSystemRights -band $unsafe) { return $false }
            }
            $directory = $directory.Parent
            $isTarget = $false
        }
        return $true
    } catch {
        return $false
    }
}

# Under UAC admin approval the elevated process belongs to an account that also runs unelevated and can change its
# own PATH and profile; then per-user tools need the user's limited token and the user PATH stays out. False when
# there is no such lower-rights user: SYSTEM, UAC off, the local built-in Administrator without admin approval, or a
# standard user who elevated with another administrator account. Tools then run in this process. A run without a
# desktop (SSH, WinRM) counts as true: the same account may run unelevated elsewhere.
function Test-DevConfigRunsForSignedInUser {
    if (Test-Path Variable:Script:DevConfigRunsForSignedInUser) { return $Script:DevConfigRunsForSignedInUser }
    $Script:DevConfigRunsForSignedInUser = Get-DevConfigRunsForSignedInUser
    return $Script:DevConfigRunsForSignedInUser
}

# A domain Administrator signing in to a member machine also ends in -500 but gets admin approval; only the machine's
# own built-in Administrator, found by its full SID, can skip it. If Windows can't say, the account keeps the
# protected path: at worst its per-user tools are refused, never run as administrator.
function Test-DevConfigIsLocalBuiltInAdministrator {
    param(
        [Parameter(Mandatory)] [Security.Principal.WindowsIdentity] $Identity
    )
    if ($Identity.User.Value -notmatch '-500$') { return $false }
    try {
        $local = @(Get-CimInstance -ClassName Win32_UserAccount -Filter "LocalAccount = TRUE AND SID LIKE 'S-1-5-21-%-500'" -ErrorAction Stop)
        return @($local | Where-Object { $_.SID -eq $Identity.User.Value }).Count -gt 0
    } catch {
        return $false
    }
}

function Get-DevConfigSessionId {
    return [Diagnostics.Process]::GetCurrentProcess().SessionId
}

function Get-DevConfigRunsForSignedInUser {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    if ($identity.IsSystem) { return $false }
    $policy = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine, [Microsoft.Win32.RegistryView]::Registry64).
        OpenSubKey('SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System')
    $enableLua = if ($policy) { $policy.GetValue('EnableLUA', 1) } else { 1 }
    $filterBuiltIn = if ($policy) { $policy.GetValue('FilterAdministratorToken', 0) } else { 0 }
    if ($enableLua -eq 0) { return $false }
    if ($filterBuiltIn -ne 1 -and (Test-DevConfigIsLocalBuiltInAdministrator -Identity $identity)) { return $false }
    $session = Get-DevConfigSessionId
    # Session 0 has no desktop, and other accounts' services and remote sessions run processes there.
    if ($session -eq 0) { return $true }
    # If any desktop owner can't be read, the run counts as the signed-in user's, the safer answer: the user can
    # deny queries on their own explorer.exe, but can't start one as another account.
    try {
        $results = @(Get-CimInstance -ClassName Win32_Process -Filter "Name = 'explorer.exe' AND SessionId = $session" -ErrorAction Stop |
            ForEach-Object { Invoke-CimMethod -InputObject $_ -MethodName GetOwnerSid -ErrorAction Stop })
    } catch {
        Write-Verbose "Could not read the desktop owner: $($_.Exception.Message)"
        return $true
    }
    if ($results.Count -eq 0) { return $true }
    $owners = @($results | Where-Object { $_.ReturnValue -eq 0 -and $_.Sid } | ForEach-Object { [string]$_.Sid })
    if ($owners.Count -ne $results.Count) { return $true }
    return $owners -contains $identity.User.Value
}

# Per-user tools (copilot, rustup, npm, VS Code, pymanager, uv) live in folders the user can write, so elevated
# setup runs them as the signed-in user without administrator rights, the way the user would run them. When the
# elevated account isn't the signed-in user (SYSTEM, or another administrator), its own PATH holds no folders the
# signed-in user can write, so it runs them itself. Names resolve to an .exe or .cmd, never a .ps1 shim.
function Invoke-DevConfigUserTool {
    param(
        [Parameter(Mandatory)] [string] $Name,
        [string[]] $Arguments = @(),
        [ValidateRange(1, 86400)] [int] $TimeoutSeconds = 900
    )
    if ((Test-DevConfigIsAdmin) -and (Test-DevConfigRunsForSignedInUser)) {
        # Setup runs every per-user tool in its user phase, as the user; only cleanup still reaches them from here.
        if ((Test-Path Variable:Script:DevConfigAction) -and $Script:DevConfigAction -ne 'Uninstall') {
            throw "$Name runs in setup's user phase, as the signed-in user, never with administrator rights."
        }
        if ((Get-DevConfigSessionId) -eq 0) {
            throw "$Name runs as the signed-in user, and this session has no desktop to run it in. Run setup from a desktop sign-in."
        }
        return Invoke-DevConfigUnelevatedCommand -FilePath $Name -Arguments $Arguments -TimeoutSeconds $TimeoutSeconds
    }
    $command = Get-Command -Name $Name -CommandType Application -ErrorAction Stop | Select-Object -First 1
    return Invoke-DevConfigNativeCommand -FilePath $command.Source -Arguments $Arguments -TimeoutSeconds $TimeoutSeconds
}

# Whether the user's own PATH finds a tool, checked the same way the tool would run. A lookup that can't run throws
# rather than reporting the tool missing, so cleanup can't count it as already done.
function Test-DevConfigUserTool {
    param(
        [Parameter(Mandatory)] [string] $Name
    )
    # A tool found once stays found for the run, so a slow PATH is searched once per tool rather than once per step.
    # A miss isn't kept: a later step may install the tool.
    if (-not (Test-Path Variable:Script:DevConfigUserToolFound)) { $Script:DevConfigUserToolFound = @{} }
    if ($Script:DevConfigUserToolFound.ContainsKey($Name)) { return $true }
    $where = Get-DevConfigSystemToolPath -Name 'where.exe'
    # No short deadline: each per-user run is a new sign-in, so it waits out every PATH folder that doesn't answer (such as a
    # share that's gone) again, which can take minutes; the user's own shell would wait the same.
    $result = Invoke-DevConfigUserTool -Name $where -Arguments @('/q', $Name)
    # where.exe /q prints nothing and exits 1 when nothing matches; the user-side runner prints its error.
    if ($result.ExitCode -eq 0) {
        $Script:DevConfigUserToolFound[$Name] = $true
        return $true
    }
    if ($result.ExitCode -eq 1 -and [string]::IsNullOrWhiteSpace([string]$result.Output)) { return $false }
    throw "Could not look up $Name for the signed-in user ($($result.ExitCode)): $(([string]$result.Output).Trim())"
}

function Get-DevConfigShellExe {
    $pwsh = Get-DevConfigPwshExe
    if ($pwsh) { $pwsh } else { [IO.Path]::Combine([Environment]::GetFolderPath('System'), 'WindowsPowerShell', 'v1.0', 'powershell.exe') }
}

function Get-DevConfigTaskShellExe {
    # Scheduled tasks cannot launch the WindowsApps execution alias that a Store-installed
    # PowerShell 7 leaves on PATH, so resolve to a real file under a machine-wide path.
    foreach ($root in @(Get-DevConfigProgramFilesRoots)) {
        $candidate = Join-Path $root 'PowerShell\7\pwsh.exe'
        if (Test-Path -LiteralPath $candidate) { return $candidate }
    }

    # Windows PowerShell always exists at this fixed path, and these steps run on 5.1.
    return [IO.Path]::Combine([Environment]::GetFolderPath('System'), 'WindowsPowerShell', 'v1.0', 'powershell.exe')
}

# Quote the script path because Start-Process joins arguments with spaces without adding quotes.
function Get-DevConfigRelaunchArguments {
    param(
        [Parameter(Mandatory)] [string] $ScriptPath,
        [switch] $Resumed,
        [switch] $AllowUnsigned,
        [switch] $RequestElevation,
        [switch] $ApplyTerminalFont,
        [switch] $Progress,
        [switch] $NoWait,
        [ValidateSet('Full', 'Partial', 'Uninstall')] [string] $Action = 'Full',
        [ValidatePattern('^[a-z0-9]+(-[a-z0-9]+)*$')] [string] $Workload = 'devconfig',
        [string[]] $Skip = @(),
        [switch] $RestartWhenNeeded,
        [switch] $NoRestart,
        [ValidateSet('All', 'Machine', 'User')] [string] $Scope = 'All',
        [string] $RunId,
        [switch] $RelayMachineProgress
    )
    $arguments = @('-NoProfile')
    if (-not $AllowUnsigned) {
        $arguments += '-ExecutionPolicy', 'RemoteSigned'
    } elseif ($ApplyTerminalFont) {
        # The font update runs from RunOnce at the next sign-in, where no process policy is inherited; under the
        # default Restricted policy powershell.exe wouldn't run the unsigned script at all.
        $arguments += '-ExecutionPolicy', 'Bypass'
    }
    $arguments += '-File', "`"$ScriptPath`""
    if ($ApplyTerminalFont) {
        $arguments += '-ApplyTerminalFont'
    } else {
        $arguments += '-Action', $Action
        # The default workload is omitted so these command lines match releases that predate workloads.
        if ($Workload -ne 'devconfig') {
            $arguments += '-Workload', $Workload
        }
        # -File passes this as one string; dev-config.ps1 splits it at the commas.
        $skipIds = @($Skip | Where-Object { $_ })
        if ($skipIds.Count -gt 0) {
            $arguments += '-Skip', ($skipIds -join ',')
        }
        if (-not $RequestElevation) {
            $arguments += '-NoElevate'
        }
        if ($Resumed) {
            $arguments += '-Resumed'
        }
        if ($RestartWhenNeeded) {
            $arguments += '-RestartWhenNeeded'
        }
        if ($NoRestart) {
            $arguments += '-NoRestart'
        }
        if ($Progress) {
            $arguments += '-Progress'
        }
        if ($NoWait) {
            $arguments += '-NoWait'
        }
        # The default scope is omitted so these command lines match releases that predate the split.
        if ($Scope -ne 'All') {
            $arguments += '-Scope', $Scope
        }
        if ($RunId) {
            $arguments += '-RunId', $RunId
        }
        if ($RelayMachineProgress) {
            $arguments += '-RelayMachineProgress'
        }
    }
    if ($AllowUnsigned) {
        $arguments += '-AllowUnsigned'
    }
    return $arguments
}

function Invoke-DevConfigElevate {
    param(
        [Parameter(Mandatory)] [string] $ScriptPath,
        [switch] $NoElevate,
        [switch] $Resumed,
        [switch] $AllowUnsigned,
        [switch] $Progress,
        [switch] $NoWait,
        [ValidateSet('Full', 'Partial', 'Uninstall')] [string] $Action = 'Full',
        [ValidatePattern('^[a-z0-9]+(-[a-z0-9]+)*$')] [string] $Workload = 'devconfig',
        [string[]] $Skip = @(),
        [switch] $RestartWhenNeeded,
        [switch] $NoRestart,
        [ValidateSet('All', 'Machine')] [string] $Scope = 'All',
        [string] $RunId
    )

    if (Test-DevConfigIsAdmin) {
        return
    }

    if ($NoElevate) {
        throw 'Not running as Administrator and -NoElevate was passed; re-launch from an elevated shell.'
    }

    Write-Host 'This needs to run elevated once (a UAC prompt will appear)...' -ForegroundColor Yellow

    $shell = if ($Action -eq 'Uninstall') {
        Join-Path ([Environment]::GetFolderPath('Windows')) 'System32\WindowsPowerShell\v1.0\powershell.exe'
    } else {
        Get-DevConfigShellExe
    }
    # Preserve -Resumed so the elevated process continues after the WSL reboot.
    $relaunchArgs = Get-DevConfigRelaunchArguments -ScriptPath $ScriptPath -Resumed:$Resumed -AllowUnsigned:$AllowUnsigned -Progress:$Progress -NoWait:$NoWait -Action $Action -Workload $Workload -Skip $Skip -RestartWhenNeeded:$RestartWhenNeeded -NoRestart:$NoRestart -Scope $Scope -RunId $RunId
    try {
        $proc = Start-Process -FilePath $shell -ArgumentList $relaunchArgs -Verb RunAs -Wait -PassThru
    } catch {
        # A declined UAC prompt returns here; pause so Explorer-launched users can read the reason.
        Write-Host ''
        Write-Host 'Setup needs Administrator rights to continue, so nothing was changed.' -ForegroundColor Yellow
        Write-Host 'Run it again and accept the prompt, or start it from an elevated terminal.' -ForegroundColor Yellow
        Wait-DevConfigKeyPress
        exit 1
    }

    # The elevated relaunch did the work, so this process reports its exit code.
    exit $proc.ExitCode
}
