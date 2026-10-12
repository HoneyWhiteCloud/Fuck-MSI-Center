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

$writeContract = try {
    & $module {
        function script:Assert-MsiDirectHardwareIdentity { param($Capability) [pscustomobject]@{ Manufacturer = 'MSI'; Model = 'Sword 16 HX B14VGKG' } }
        function script:Test-MsiDirectAdministrator { $script:fanTestAdmin }
        function script:Enter-MsiDirectAcpiMutex { $script:fanLockEntries++; [pscustomobject]@{ TestLock = $true } }
        function script:Exit-MsiDirectAcpiMutex { param($Mutex) $script:fanLockExits++ }
        function script:New-MsiDirectAcpiContext { [pscustomobject]@{ TestContext = $true } }
        function script:New-FanReadResult {
            param([byte[]]$Bytes, [string]$Method)
            [pscustomobject]@{ Method = $Method; Response = $Bytes; Flag = $Bytes[0]; ReturnValue = $true; ResponseHex = Format-MsiDirectBytes $Bytes -Maximum 9 }
        }
        function script:Invoke-MsiDirectAcpiGetFan {
            param($Context, [byte]$Selector)
            $script:fanReadCalls++
            [byte[]]$bytes = [byte[]]::new(32)
            $bytes[0] = 1
            switch ($Selector) {
                0 { $bytes[1] = 0; $bytes[2] = 175; $bytes[3] = 0; $bytes[4] = 175 }
                1 {
                    $bytes[1] = 45
                    for ($i = 0; $i -lt 6; $i++) { $bytes[$i + 2] = [byte]$script:fanCpu[$i] }
                    $bytes[8] = 99
                }
                2 {
                    $bytes[1] = 0
                    for ($i = 0; $i -lt 6; $i++) { $bytes[$i + 2] = [byte]$script:fanGpu[$i] }
                    $bytes[8] = 77
                }
                default { throw "Unexpected fan selector $Selector" }
            }
            New-FanReadResult -Bytes $bytes -Method 'Get_Fan'
        }
        function script:Invoke-MsiDirectAcpiGet {
            param($Context, [string]$Method, [byte]$Selector)
            if ($Method -ne 'Get_Data' -or $Selector -ne 0xD4) { throw 'Unexpected non-fan read.' }
            $script:fanReadCalls++
            New-FanReadResult -Bytes ([byte[]](1, $script:fanD4, 0, 0, 0, 0, 0, 0, 0)) -Method 'Get_Data'
        }
        function script:Invoke-MsiDirectAcpiMethod {
            param($Context, [string]$Method, [byte[]]$Request)
            if ($Method -eq 'Set_Fan') {
                $script:fanSetCalls++
                if ($script:fanRejectNextSet) { $script:fanRejectNextSet = $false; return [pscustomobject]@{ Flag = 0; ReturnValue = $true; ResponseHex = '00' } }
                $selector = [int]$Request[0]
                if ($selector -eq 1 -and ($Request[1] -ne 45 -or $Request[8] -ne 99)) { throw 'CPU reserved bytes were not preserved.' }
                if ($selector -eq 2 -and ($Request[1] -ne 0 -or $Request[8] -ne 77)) { throw 'GPU reserved bytes were not preserved.' }
                [int[]]$curve = @($Request[2..7] | ForEach-Object { [int]$_ })
                if ($selector -eq 1) { $script:fanCpu = $curve }
                elseif ($selector -eq 2) { $script:fanGpu = $curve }
                else { throw 'Unexpected Set_Fan selector.' }
                return [pscustomobject]@{ Flag = 1; ReturnValue = $true; ResponseHex = '01' }
            }
            if ($Method -eq 'Set_Data') {
                if ($Request[0] -ne 0xD4) { throw 'Unexpected Set_Data address.' }
                $script:fanDataCalls++
                $script:fanD4 = [byte]$Request[1]
                return [pscustomobject]@{ Flag = 1; ReturnValue = $true; ResponseHex = '01' }
            }
            throw "Unexpected raw WMI method $Method"
        }
        function Reset-FanFixture {
            $script:fanCpu = [int[]](35, 40, 45, 50, 60, 70)
            $script:fanGpu = [int[]](0, 40, 45, 50, 60, 70)
            $script:fanD4 = [byte]0x0D
            $script:fanTestAdmin = $true
            $script:fanRejectNextSet = $false
            $script:fanReadCalls = 0
            $script:fanSetCalls = 0
            $script:fanDataCalls = 0
            $script:fanLockEntries = 0
            $script:fanLockExits = 0
        }
        function Assert-FanTest { param([bool]$Condition, [string]$Message) if (-not $Condition) { throw $Message } }

        [int[]]$targetCpu = 40, 45, 50, 60, 75, 90
        [int[]]$targetGpu = 0, 45, 50, 60, 75, 90
        Reset-FanFixture
        $plan = Get-MsiDirectFanPlan -Mode Advanced -CpuCurvePercent $targetCpu -GpuCurvePercent $targetGpu
        Assert-FanTest ($plan.Success -and $plan.PlannedSetFanCalls -eq 2 -and $plan.PlannedSetDataCalls -eq 1) 'Advanced plan call counts were wrong.'
        Assert-FanTest ($plan.WritesOnPlan -eq $false -and $script:fanSetCalls -eq 0 -and $script:fanDataCalls -eq 0) 'FanPlan performed a write.'
        Assert-FanTest ($plan.PreservesGetFanData0AndData7 -and $plan.PreservesD4LowSevenBits) 'FanPlan lost preservation guarantees.'

        Reset-FanFixture
        $set = Set-MsiDirectFanControl -Mode Advanced -CpuCurvePercent $targetCpu -GpuCurvePercent $targetGpu -ConfirmFanChange
        Assert-FanTest ($set.Success -and $set.Verified -and $set.Mode -eq 'Advanced') 'Advanced FanSet did not verify.'
        Assert-FanTest ($script:fanSetCalls -eq 2 -and $script:fanDataCalls -eq 1) 'Advanced FanSet exceeded its write budget.'
        Assert-FanTest (($script:fanD4 -band 0x7F) -eq 0x0D -and ($script:fanD4 -band 0x80)) 'FanSet did not preserve D4 low bits.'
        Assert-FanTest ($script:fanLockEntries -eq 1 -and $script:fanLockExits -eq 1) 'FanSet did not hold one complete-transaction mutex.'

        $repeat = Set-MsiDirectFanControl -Mode Advanced -CpuCurvePercent $targetCpu -GpuCurvePercent $targetGpu -ConfirmFanChange
        Assert-FanTest ($repeat.Success -and $repeat.AlreadyApplied -and $script:fanSetCalls -eq 2 -and $script:fanDataCalls -eq 1) 'Already-applied FanSet wrote again.'

        $auto = Set-MsiDirectFanControl -Mode Automatic -ConfirmFanChange
        Assert-FanTest ($auto.Success -and $auto.Verified -and $auto.Mode -eq 'Automatic') 'Automatic mode restore failed.'
        Assert-FanTest ($script:fanSetCalls -eq 2 -and $script:fanDataCalls -eq 2 -and $script:fanD4 -eq 0x0D) 'Automatic mode did more than one D4 write.'

        foreach ($guard in 'Confirmation', 'Administrator', 'Count', 'Range', 'Order') {
            Reset-FanFixture
            $blocked = $false
            try {
                switch ($guard) {
                    Confirmation { Set-MsiDirectFanControl -Mode Advanced -CpuCurvePercent $targetCpu -GpuCurvePercent $targetGpu -ConfirmFanChange:$false }
                    Administrator { $script:fanTestAdmin = $false; Set-MsiDirectFanControl -Mode Advanced -CpuCurvePercent $targetCpu -GpuCurvePercent $targetGpu -ConfirmFanChange }
                    Count { Set-MsiDirectFanControl -Mode Advanced -CpuCurvePercent ([int[]](40, 50)) -GpuCurvePercent $targetGpu -ConfirmFanChange }
                    Range { Set-MsiDirectFanControl -Mode Advanced -CpuCurvePercent ([int[]](40, 45, 50, 60, 75, 101)) -GpuCurvePercent $targetGpu -ConfirmFanChange }
                    Order { Set-MsiDirectFanControl -Mode Advanced -CpuCurvePercent ([int[]](40, 45, 30, 60, 75, 90)) -GpuCurvePercent $targetGpu -ConfirmFanChange }
                }
            }
            catch { $blocked = $true }
            Assert-FanTest ($blocked -and $script:fanReadCalls -eq 0 -and $script:fanSetCalls -eq 0 -and $script:fanDataCalls -eq 0) "$guard guard did not block before hardware access."
        }

        Reset-FanFixture
        $script:fanRejectNextSet = $true
        $failed = Set-MsiDirectFanControl -Mode Advanced -CpuCurvePercent $targetCpu -GpuCurvePercent $targetGpu -ConfirmFanChange
        Assert-FanTest (-not $failed.Success -and -not $failed.Verified -and $failed.DoNotRetryAutomatically) 'Rejected Set_Fan was not reported as partial-risk failure.'
        Assert-FanTest ($script:fanSetCalls -eq 1 -and $script:fanDataCalls -eq 0) 'Rejected Set_Fan caused a retry or later write.'

        [pscustomobject]@{
            Success = $true
            AdvancedPlanPassed = $true
            AdvancedSetReadBackPassed = $true
            AutomaticRestorePassed = $true
            ReservedBytesPreserved = $true
            ConfirmationAdminAndCurveGuardsPassed = $true
            FailureNeverRetries = $true
            HardwareAccessMocked = $true
        }
    }
}
finally {
    Import-Module $modulePath -Force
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
    WriteContract = $writeContract
    SetFanCalls = 0
    SetDataCalls = 0
    FirmwareWriteCalls = 0
    LiveReadOnlyIncluded = [bool]$IncludeLiveReadOnly
    LiveReadOnlyPassed = ($null -ne $live)
}
