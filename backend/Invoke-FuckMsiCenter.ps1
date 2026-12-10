# Fuck-MSI-Center CLI and JSON bridge for GPU, fan, system and battery APIs.
# This script never elevates itself and never shuts down or restarts Windows.

#requires -Version 5.1

[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [ValidateSet(
        'Status', 'Plan', 'Request',
        'OCStatus', 'OCPlan', 'OCProbe', 'OCSave', 'OCApply',
        'SystemStatus', 'SystemPlan', 'SystemSet',
        'BatteryStatus', 'BatteryPlan', 'BatterySet',
        'FanStatus', 'FanPlan', 'FanSet',
        'DirectProbe', 'DirectGpuPlan', 'DirectGpuRequest'
    )]
    [string]$Command,

    [string]$Target,

    [string]$Feature,

    [Nullable[int]]$Enabled,

    [switch]$ConfirmRegistryAndFirmwareWrite,

    [switch]$ConfirmSystemChange,

    [switch]$ConfirmDirectFirmwareWrite,

    [Nullable[int]]$ChargeLimitPercent,
    [switch]$ConfirmBatteryChange,

    [ValidateSet('Advanced', 'Automatic')]
    [string]$FanMode,
    [string]$CpuCurve,
    [string]$GpuCurve,
    [switch]$ConfirmFanChange,

    [Nullable[int]]$CoreOffsetMHz,
    [Nullable[int]]$MemoryOffsetMHz,
    [switch]$ConfirmRegistryWrite,
    [switch]$ConfirmHardwareRisk,
    [string]$ExpectedModel,
    [string]$ExpectedGpuName,

    [switch]$Json
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function ConvertTo-FanCurve {
    param([Parameter(Mandatory = $true)][string]$Value, [Parameter(Mandatory = $true)][string]$Name)

    $parts = @($Value.Split(',') | ForEach-Object { $_.Trim() })
    if ($parts.Count -ne 6) { throw "$Name must contain exactly six comma-separated integers." }
    [int[]]$curve = foreach ($part in $parts) {
        [int]$parsed = 0
        if (-not [int]::TryParse($part, [ref]$parsed)) { throw "$Name contains a non-integer value: $part" }
        $parsed
    }
    return ,$curve
}

try {
    # Lazy-load only the module required by the requested command (avoiding 4x -Force reloads).
    switch ($Command) {
        { $_ -in 'Status', 'Plan', 'Request' } {
            Import-Module (Join-Path $PSScriptRoot 'MsiGpuModeApi.psd1') -ErrorAction Stop
        }
        { $_ -in 'OCStatus', 'OCPlan', 'OCProbe', 'OCSave', 'OCApply' } {
            Import-Module (Join-Path $PSScriptRoot 'MsiGpuOcApi.psd1') -ErrorAction Stop
        }
        { $_ -in 'SystemStatus', 'SystemPlan', 'SystemSet' } {
            Import-Module (Join-Path $PSScriptRoot 'MsiSystemControlApi.psd1') -ErrorAction Stop
        }
        default {
            Import-Module (Join-Path $PSScriptRoot 'MsiDirectHardwareApi.psd1') -ErrorAction Stop
        }
    }

    $result = switch ($Command) {
        'Status' {
            Get-MsiGpuModeStatus
        }
        'Plan' {
            if ([string]::IsNullOrWhiteSpace($Target)) {
                throw '-Target is required for Plan.'
            }
            Get-MsiGpuModePlan -Target $Target
        }
        'Request' {
            if ([string]::IsNullOrWhiteSpace($Target)) {
                throw '-Target is required for Request.'
            }
            Request-MsiGpuModeSwitch -Target $Target -ConfirmRegistryAndFirmwareWrite:$ConfirmRegistryAndFirmwareWrite
        }
        'OCStatus' {
            Get-MsiGpuOcState
        }
        'OCPlan' {
            if ([string]::IsNullOrWhiteSpace($Target)) {
                throw '-Target is required for OCPlan.'
            }
            $parameters = @{ Target = $Target }
            if ($PSBoundParameters.ContainsKey('CoreOffsetMHz')) { $parameters.CoreOffsetMHz = [int]$CoreOffsetMHz }
            if ($PSBoundParameters.ContainsKey('MemoryOffsetMHz')) { $parameters.MemoryOffsetMHz = [int]$MemoryOffsetMHz }
            Get-MsiGpuOcPlan @parameters
        }
        'OCProbe' {
            Get-MsiGpuOcNativeInfo
        }
        'OCSave' {
            if ([string]::IsNullOrWhiteSpace($Target)) {
                throw '-Target is required for OCSave.'
            }
            if (-not $PSBoundParameters.ContainsKey('CoreOffsetMHz') -or -not $PSBoundParameters.ContainsKey('MemoryOffsetMHz')) {
                throw 'OCSave requires -CoreOffsetMHz and -MemoryOffsetMHz.'
            }
            Set-MsiGpuOcProfile -Target $Target -CoreOffsetMHz ([int]$CoreOffsetMHz) `
                -MemoryOffsetMHz ([int]$MemoryOffsetMHz) -Save `
                -ConfirmRegistryWrite:$ConfirmRegistryWrite `
                -ExpectedModel $ExpectedModel -ExpectedGpuName $ExpectedGpuName
        }
        'OCApply' {
            if (-not $PSBoundParameters.ContainsKey('CoreOffsetMHz') -or -not $PSBoundParameters.ContainsKey('MemoryOffsetMHz')) {
                throw 'OCApply requires -CoreOffsetMHz and -MemoryOffsetMHz.'
            }
            Invoke-MsiGpuOcOffset -CoreOffsetMHz ([int]$CoreOffsetMHz) `
                -MemoryOffsetMHz ([int]$MemoryOffsetMHz) -Apply `
                -ConfirmHardwareRisk:$ConfirmHardwareRisk `
                -ExpectedModel $ExpectedModel -ExpectedGpuName $ExpectedGpuName
        }
        'SystemStatus' {
            Get-MsiSystemControlStatus
        }
        'SystemPlan' {
            if ([string]::IsNullOrWhiteSpace($Feature)) {
                throw '-Feature is required for SystemPlan.'
            }
            if (-not $PSBoundParameters.ContainsKey('Enabled') -or [int]$Enabled -notin 0, 1) {
                throw 'SystemPlan requires -Enabled 0 or 1.'
            }
            Get-MsiSystemControlPlan -Feature $Feature -Enabled ([bool][int]$Enabled)
        }
        'SystemSet' {
            if ([string]::IsNullOrWhiteSpace($Feature)) {
                throw '-Feature is required for SystemSet.'
            }
            if (-not $PSBoundParameters.ContainsKey('Enabled') -or [int]$Enabled -notin 0, 1) {
                throw 'SystemSet requires -Enabled 0 or 1.'
            }
            Set-MsiSystemControl -Feature $Feature -Enabled ([bool][int]$Enabled) `
                -ConfirmSystemChange:$ConfirmSystemChange
        }
        'BatteryStatus' {
            Get-MsiDirectBatteryState
        }
        'BatteryPlan' {
            if (-not $PSBoundParameters.ContainsKey('ChargeLimitPercent')) {
                throw 'BatteryPlan requires -ChargeLimitPercent 60, 80, or 100.'
            }
            Get-MsiDirectBatteryPlan -ChargeLimitPercent ([int]$ChargeLimitPercent)
        }
        'BatterySet' {
            if (-not $PSBoundParameters.ContainsKey('ChargeLimitPercent')) {
                throw 'BatterySet requires -ChargeLimitPercent 60, 80, or 100.'
            }
            Set-MsiDirectBatteryLimit -ChargeLimitPercent ([int]$ChargeLimitPercent) `
                -ConfirmBatteryChange:$ConfirmBatteryChange
        }
        'FanStatus' {
            Get-MsiDirectFanState
        }
        'FanPlan' {
            if ([string]::IsNullOrWhiteSpace($FanMode)) { throw 'FanPlan requires -FanMode Advanced or Automatic.' }
            $parameters = @{ Mode = $FanMode }
            if ($FanMode -eq 'Advanced') {
                if ([string]::IsNullOrWhiteSpace($CpuCurve) -or [string]::IsNullOrWhiteSpace($GpuCurve)) {
                    throw 'Advanced FanPlan requires -CpuCurve and -GpuCurve.'
                }
                $parameters.CpuCurvePercent = ConvertTo-FanCurve -Value $CpuCurve -Name 'CpuCurve'
                $parameters.GpuCurvePercent = ConvertTo-FanCurve -Value $GpuCurve -Name 'GpuCurve'
            }
            Get-MsiDirectFanPlan @parameters
        }
        'FanSet' {
            if ([string]::IsNullOrWhiteSpace($FanMode)) { throw 'FanSet requires -FanMode Advanced or Automatic.' }
            $parameters = @{ Mode = $FanMode; ConfirmFanChange = $ConfirmFanChange }
            if ($FanMode -eq 'Advanced') {
                if ([string]::IsNullOrWhiteSpace($CpuCurve) -or [string]::IsNullOrWhiteSpace($GpuCurve)) {
                    throw 'Advanced FanSet requires -CpuCurve and -GpuCurve.'
                }
                $parameters.CpuCurvePercent = ConvertTo-FanCurve -Value $CpuCurve -Name 'CpuCurve'
                $parameters.GpuCurvePercent = ConvertTo-FanCurve -Value $GpuCurve -Name 'GpuCurve'
            }
            Set-MsiDirectFanControl @parameters
        }
        'DirectProbe' {
            Get-MsiDirectHardwareProbe
        }
        'DirectGpuPlan' {
            if ([string]::IsNullOrWhiteSpace($Target)) {
                throw '-Target is required for DirectGpuPlan.'
            }
            Get-MsiDirectGpuModePlan -Target $Target
        }
        'DirectGpuRequest' {
            if ([string]::IsNullOrWhiteSpace($Target)) {
                throw '-Target is required for DirectGpuRequest.'
            }
            Request-MsiDirectGpuModeSwitch -Target $Target `
                -ConfirmDirectFirmwareWrite:$ConfirmDirectFirmwareWrite
        }
    }

    if ($Json) {
        $result | ConvertTo-Json -Depth 8 -Compress
    }
    else {
        $result | Format-List *
    }

    if ($null -ne $result.PSObject.Properties['Success'] -and -not [bool]$result.Success) {
        if ($null -ne $result.PSObject.Properties['ExitCode']) {
            exit [int]$result.ExitCode
        }
        exit 1
    }
    exit 0
}
catch {
    $failure = [pscustomobject]@{
        ApiVersion = '0.6.0'
        Success    = $false
        Operation  = $Command
        ExitCode   = 1
        Error      = $_.Exception.Message
    }

    if ($Json) {
        $failure | ConvertTo-Json -Depth 4 -Compress
    }
    else {
        $failure | Format-List *
    }
    exit 1
}
