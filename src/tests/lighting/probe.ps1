$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

# On Lenovo hardware the lights must be handed to Windows Dynamic Lighting.
$computer = Get-CimInstance Win32_ComputerSystem
if ($computer.Manufacturer -match 'LENOVO') {
    $interface = Get-CimInstance -Namespace root\WMI -ClassName LENOVO_GAMEZONE_DATA -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($interface) {
        $supported = Invoke-CimMethod -InputObject $interface -MethodName IsSupportDynamicLighting
        if ([int]$supported.Data) {
            $state = Invoke-CimMethod -InputObject $interface -MethodName GetDynamicLighting
            if ([int]$state.Data -ne 1) {
                throw 'Windows Dynamic Lighting is not enabled for the Lenovo lighting panels.'
            }
        }
    }
}

Write-Output 'Lighting ready'
