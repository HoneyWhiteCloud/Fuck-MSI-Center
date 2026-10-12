# Non-destructive contract tests for the direct read-only fan API.
# Hardware responses are mocked by default; no WMI method is invoked.

#requires -Version 5.1

[CmdletBinding()]
param(
    [switch]$IncludeLiveReadOnly
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$modulePath = Join-Path $PSScriptRoot 'MsiDirectHardwareApi.psd1'
Import-Module $modulePath -Force
$module = Get-Module MsiDirectHardwareApi

$mockState = & $module {
    function New-MockFanResult {
        param([byte[]]$Response)
        [pscustomobject]@{
            Method = 'Get_Fan'
            Response = $Response
            Flag = $Response[0]
            ReturnValue = $true
            ResponseHex = (($Response[0..6] | ForEach-Object { '{0:X2}' -f $_ }) -join ' ')
        }
    }
    function Invoke-MsiDirectAcpiGetFan {
        param($Context, [byte]$Selector)
        switch ($Selector) {
            0 { return New-MockFanResult ([byte[]](1, 0, 175, 0, 175, 0, 0, 0)) }
            1 { return New-MockFanResult ([byte[]](1, 45, 35, 40, 45, 50, 60, 70)) }
            2 { return New-MockFanResult ([byte[]](1, 0, 0, 40, 45, 50, 60, 70)) }
            default { throw "Unexpected fan selector $Selector" }
        }
    }
    function Invoke-MsiDirectAcpiGet {
        param($Context, [string]$Method, [byte]$Selector)
        if ($Method -ne 'Get_Data' -or $Selector -ne 0xD4) {
            throw "Unexpected ACPI read $Method/$Selector"
        }
        [pscustomobject]@{
            Method = 'Get_Data'
            Response = [byte[]](1, 0x0D, 0, 0, 0, 0, 0, 0)
            Flag = [byte]1
            ReturnValue = $true
            ResponseHex = '01 0D 00 00 00 00 00'
        }
    }
    Get-MsiDirectFanStateInternal -Context ([pscustomobject]@{})
}

if ($mockState.CpuRpm -ne 2743 -or $mockState.GpuRpm -ne 2743) {
    throw "Fan RPM conversion failed: CPU=$($mockState.CpuRpm), GPU=$($mockState.GpuRpm)"
}
if (($mockState.CpuCurvePercent -join ',') -ne '35,40,45,50,60,70' -or
    ($mockState.GpuCurvePercent -join ',') -ne '0,40,45,50,60,70') {
    throw 'Fan curve parsing failed.'
}
if ($mockState.AdvancedMode -or $mockState.FanMode -ne 'Automatic') {
    throw 'D4 bit7 automatic/advanced decoding failed.'
}
if (-not $mockState.ReadOnly -or $mockState.SetFanCalls -ne 0 -or
    $mockState.SetDataCalls -ne 0 -or $mockState.FirmwareWriteCalls -ne 0) {
    throw 'FanStatus violated its zero-write contract.'
}

$live = $null
if ($IncludeLiveReadOnly) {
    $live = Get-MsiDirectFanState
    if (-not $live.Success -or -not $live.Supported -or -not $live.ReadOnly) {
        throw 'The live read-only FanStatus result was invalid.'
    }
}

[pscustomobject]@{
    Success = $true
    MockFanStatusPassed = $true
    MockCpuRpm = $mockState.CpuRpm
    MockGpuRpm = $mockState.GpuRpm
    SetFanCalls = 0
    SetDataCalls = 0
    FirmwareWriteCalls = 0
    LiveReadOnlyIncluded = [bool]$IncludeLiveReadOnly
    LiveReadOnlyPassed = ($null -ne $live)
}
