$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

# A healthy device tree is the fast smoke signal for the drivers flow.
$problems = @(Get-PnpDevice -ErrorAction Stop | Where-Object { $_.Status -in @('Error', 'Degraded') })
if ($problems.Count) {
    throw "Devices report problems: $((($problems | ForEach-Object { "$($_.Class): $($_.FriendlyName)" }) -join ', '))"
}

Write-Output 'Drivers ready'
