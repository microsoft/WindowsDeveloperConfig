<#
.SYNOPSIS
  Inventories devices, applies Windows Update driver updates in dependency order, and verifies the result.
#>

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$Script:DevConfigDriverUpdates = $null

# Lower runs first: firmware and chipset before graphics, networking, and peripherals.
function Get-DevConfigDriverClassPriority {
    param([string] $Class = '')
    $priorities = @{
        'Firmware'           = 0
        'System'             = 1
        'Chipset'            = 2
        'SCSIAdapter'        = 3
        'HDC'                = 4
        'Display'            = 5
        'ComputeAccelerator' = 6
        'Net'                = 7
        'Bluetooth'          = 8
        'MEDIA'              = 9
        'USB'                = 10
        'HIDClass'           = 11
        'Mouse'              = 12
        'Keyboard'           = 13
    }
    if ([string]::IsNullOrWhiteSpace($Class)) {
        return 50
    }
    if ($priorities.ContainsKey($Class)) {
        return $priorities[$Class]
    }
    return 50
}

# Windows Update driver objects are COM; read properties defensively for strict mode and test doubles.
function Get-DevConfigDriverUpdateProperty {
    param(
        [Parameter(Mandatory)] $Update,
        [Parameter(Mandatory)] [string] $Name
    )
    $property = $Update.PSObject.Properties[$Name]
    if ($property -and $null -ne $property.Value) {
        return [string]$property.Value
    }
    return ''
}

function Get-DevConfigSortedDriverUpdates {
    param([AllowEmptyCollection()] [object[]] $Updates = @())
    $sorted = @($Updates | Sort-Object -Property `
        @{ Expression = { Get-DevConfigDriverClassPriority -Class (Get-DevConfigDriverUpdateProperty -Update $_ -Name 'DriverClass') } }, `
        @{ Expression = { Get-DevConfigDriverUpdateProperty -Update $_ -Name 'Title' } })
    return $sorted
}

function Get-DevConfigWindowsUpdateDriverUpdates {
    $session = New-Object -ComObject Microsoft.Update.Session
    $searcher = $session.CreateUpdateSearcher()
    $result = $searcher.Search("IsInstalled=0 and Type='Driver' and IsHidden=0")
    $updates = @()
    for ($index = 0; $index -lt $result.Updates.Count; $index++) {
        $updates += $result.Updates.Item($index)
    }
    return (Get-DevConfigSortedDriverUpdates -Updates $updates)
}

function Get-DevConfigPendingDriverUpdates {
    if ($null -eq $Script:DevConfigDriverUpdates) {
        $Script:DevConfigDriverUpdates = @(Get-DevConfigWindowsUpdateDriverUpdates)
    }
    return @($Script:DevConfigDriverUpdates)
}

function Get-DevConfigDriverInventory {
    return @(Get-CimInstance Win32_PnPSignedDriver -ErrorAction Stop |
        Where-Object { $_.DeviceName -and $_.DriverVersion } |
        ForEach-Object {
            [pscustomobject]@{
                Class   = [string]$_.DeviceClass
                Name    = [string]$_.DeviceName
                Version = [string]$_.DriverVersion
                Date    = $_.DriverDate
            }
        })
}

# Phantom devices are stale entries for hardware that is no longer attached, so they are not problems.
function Get-DevConfigProblemDevices {
    return @(Get-PnpDevice -ErrorAction Stop | Where-Object { $_.Status -in @('Error', 'Degraded') })
}

function Install-DevConfigWindowsUpdateDrivers {
    param([AllowEmptyCollection()] [object[]] $Updates = @())

    $session = New-Object -ComObject Microsoft.Update.Session
    $installed = @()
    $failed = @()
    foreach ($update in $Updates) {
        $title = Get-DevConfigDriverUpdateProperty -Update $update -Name 'Title'
        Write-Host "  Installing: $title" -ForegroundColor DarkCyan
        try {
            if (-not $update.EulaAccepted) {
                $update.AcceptEula()
            }
            $collection = New-Object -ComObject Microsoft.Update.UpdateColl
            [void]$collection.Add($update)

            $downloader = $session.CreateUpdateDownloader()
            $downloader.Updates = $collection
            $download = $downloader.Download()
            if ($download.ResultCode -notin @(2, 3)) {
                throw "download result code $($download.ResultCode)"
            }

            $installer = $session.CreateUpdateInstaller()
            $installer.Updates = $collection
            $result = $installer.Install()
            $updateResult = $result.GetUpdateResult(0)
            if ($updateResult.ResultCode -notin @(2, 3)) {
                throw "install result code $($updateResult.ResultCode)"
            }
            $installed += [pscustomobject]@{ Title = $title; RebootRequired = [bool]$result.RebootRequired }
            if ($result.RebootRequired) {
                Add-DevConfigNote -Message "A restart is required to finish installing '$title'." -Warning
            }
        } catch {
            $failed += "$title ($($_.Exception.Message))"
        }
    }

    if ($failed.Count) {
        throw "Some driver updates did not install: $($failed -join '; ')"
    }
    return $installed
}

function Invoke-DriverInventoryPhase {
    Show-DevConfigPhaseHeader
    $inventory = @(Get-DevConfigDriverInventory)
    $classCount = @($inventory | Group-Object Class).Count
    Write-Host "  $($inventory.Count) signed drivers across $classCount device classes."
    $problems = @(Get-DevConfigProblemDevices)
    if ($problems.Count) {
        foreach ($device in $problems) {
            Write-Host "  ! $($device.Class): $($device.FriendlyName) (problem $($device.Problem))" -ForegroundColor Yellow
        }
    } else {
        Write-Host '  No devices report a problem.'
    }
}

function Invoke-DriverUpdatePhase {
    Show-DevConfigPhaseHeader
    $steps = @(
        New-DevConfigStep -Name 'WindowsUpdateDrivers' -Description 'Install Windows Update driver updates in dependency order' `
            -Check { @(Get-DevConfigPendingDriverUpdates).Count -eq 0 } `
            -Apply {
                $updates = @(Get-DevConfigPendingDriverUpdates)
                $installed = @(Install-DevConfigWindowsUpdateDrivers -Updates $updates)
                # The cached offer is stale once something installed.
                $Script:DevConfigDriverUpdates = $null
                $remaining = @(Get-DevConfigPendingDriverUpdates)
                if ($remaining.Count) {
                    throw "$($remaining.Count) driver update(s) are still offered after installation."
                }
                Write-Host "  Installed $($installed.Count) driver update(s)."
            }
    )
    Invoke-DevConfigSteps -Steps $steps
}

function Invoke-DriverVerifyPhase {
    Show-DevConfigPhaseHeader
    $pending = @(Get-DevConfigPendingDriverUpdates)
    if ($pending.Count) {
        foreach ($update in $pending) {
            Write-Host "  Still offered: $(Get-DevConfigDriverUpdateProperty -Update $update -Name 'Title')" -ForegroundColor Yellow
        }
    } else {
        Write-Host '  Windows Update offers no driver updates.'
    }
    $rebootPending = (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending') -or
        (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired')
    if ($rebootPending) {
        Write-Host '  A restart is pending; driver changes finish after it.' -ForegroundColor Yellow
    }
    $problems = @(Get-DevConfigProblemDevices)
    if ($problems.Count) {
        Write-Host "  $($problems.Count) device(s) still report a problem." -ForegroundColor Yellow
    } else {
        Write-Host '  All devices report healthy.'
    }
}
