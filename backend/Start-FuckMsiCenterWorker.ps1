# Persistent warm JSON-RPC worker for Fuck-MSI-Center.
# Eliminates repeated PowerShell 5.1 cold starts, module re-imports, Add-Type
# C# compilations, and WMI scope reconnections across GUI requests.
#
# Protocol: UTF-8 newline-delimited JSON (NDJSON) over stdin/stdout.
# Request : {"id": 1, "script": "Invoke-FuckMsiCenter.ps1", "args": ["-Command", "FanStatus", "-Json"]}
# Response: {"id": 1, "exitCode": 0, "output": "{...}"}
#
# Never elevates itself, never shuts down Windows, and never auto-retries writes.

#requires -Version 5.1

[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$utf8NoBom = [System.Text.UTF8Encoding]::new($false)
[Console]::InputEncoding = $utf8NoBom
[Console]::OutputEncoding = $utf8NoBom
$OutputEncoding = $utf8NoBom

$script:LoadedModules = @{}

function Import-RequiredMsiModule {
    param([Parameter(Mandatory = $true)][string]$ManifestName)

    if (-not $script:LoadedModules.ContainsKey($ManifestName)) {
        Import-Module (Join-Path $PSScriptRoot $ManifestName) -ErrorAction Stop
        $script:LoadedModules[$ManifestName] = $true
    }
}

function ConvertTo-FanCurve {
    param(
        [Parameter(Mandatory = $true)][string]$Value,
        [Parameter(Mandatory = $true)][string]$Name
    )

    $parts = @($Value.Split(',') | ForEach-Object { $_.Trim() })
    if ($parts.Count -ne 6) {
        throw "$Name must contain exactly six comma-separated integers."
    }
    [int[]]$curve = foreach ($part in $parts) {
        [int]$parsed = 0
        if (-not [int]::TryParse($part, [ref]$parsed)) {
            throw "$Name contains a non-integer value: $part"
        }
        $parsed
    }
    return ,$curve
}

function Parse-CliArgs {
    param([string[]]$ArgList)

    $parsed = @{}
    $switches = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($name in @(
        'Json',
        'ConfirmRegistryAndFirmwareWrite',
        'ConfirmSystemChange',
        'ConfirmDirectFirmwareWrite',
        'ConfirmBatteryChange',
        'ConfirmFanChange',
        'ConfirmRegistryWrite',
        'ConfirmHardwareRisk'
    )) {
        [void]$switches.Add($name)
    }

    $index = 0
    while ($index -lt $ArgList.Count) {
        $token = [string]$ArgList[$index]
        if ($token.StartsWith('-')) {
            $rawName = $token.Substring(1)
            $colonIndex = $rawName.IndexOf(':')
            if ($colonIndex -gt 0) {
                $name = $rawName.Substring(0, $colonIndex)
                $val = $rawName.Substring($colonIndex + 1)
                if ($switches.Contains($name)) {
                    $parsed[$name] = ($val -match '^(?i:true|\$true|1)$')
                }
                else {
                    $parsed[$name] = $val
                }
                $index++
                continue
            }
            if ($switches.Contains($rawName)) {
                $parsed[$rawName] = $true
                $index++
                continue
            }
            if ($index + 1 -lt $ArgList.Count) {
                $parsed[$rawName] = [string]$ArgList[$index + 1]
                $index += 2
                continue
            }
            $parsed[$rawName] = ''
            $index++
        }
        else {
            $index++
        }
    }
    return $parsed
}

function Invoke-ApiCommandInProcess {
    param([hashtable]$Params)

    $command = if ($Params.ContainsKey('Command')) { [string]$Params['Command'] } else { '' }
    if ([string]::IsNullOrWhiteSpace($command)) {
        throw '-Command is required.'
    }

    $asJson = $Params.ContainsKey('Json') -and [bool]$Params['Json']
    $target = if ($Params.ContainsKey('Target')) { [string]$Params['Target'] } else { '' }
    $feature = if ($Params.ContainsKey('Feature')) { [string]$Params['Feature'] } else { '' }
    $fanMode = if ($Params.ContainsKey('FanMode')) { [string]$Params['FanMode'] } else { '' }
    $cpuCurve = if ($Params.ContainsKey('CpuCurve')) { [string]$Params['CpuCurve'] } else { '' }
    $gpuCurve = if ($Params.ContainsKey('GpuCurve')) { [string]$Params['GpuCurve'] } else { '' }
    $expectedModel = if ($Params.ContainsKey('ExpectedModel')) { [string]$Params['ExpectedModel'] } else { '' }
    $expectedGpuName = if ($Params.ContainsKey('ExpectedGpuName')) { [string]$Params['ExpectedGpuName'] } else { '' }

    $confirmRegFw = $Params.ContainsKey('ConfirmRegistryAndFirmwareWrite') -and [bool]$Params['ConfirmRegistryAndFirmwareWrite']
    $confirmSys = $Params.ContainsKey('ConfirmSystemChange') -and [bool]$Params['ConfirmSystemChange']
    $confirmDirectFw = $Params.ContainsKey('ConfirmDirectFirmwareWrite') -and [bool]$Params['ConfirmDirectFirmwareWrite']
    $confirmBattery = $Params.ContainsKey('ConfirmBatteryChange') -and [bool]$Params['ConfirmBatteryChange']
    $confirmFan = $Params.ContainsKey('ConfirmFanChange') -and [bool]$Params['ConfirmFanChange']
    $confirmRegWrite = $Params.ContainsKey('ConfirmRegistryWrite') -and [bool]$Params['ConfirmRegistryWrite']
    $confirmHwRisk = $Params.ContainsKey('ConfirmHardwareRisk') -and [bool]$Params['ConfirmHardwareRisk']

    switch ($command) {
        { $_ -in 'Status', 'Plan', 'Request' } {
            Import-RequiredMsiModule 'MsiGpuModeApi.psd1'
        }
        { $_ -in 'OCStatus', 'OCPlan', 'OCProbe', 'OCSave', 'OCApply' } {
            Import-RequiredMsiModule 'MsiGpuOcApi.psd1'
        }
        { $_ -in 'SystemStatus', 'SystemPlan', 'SystemSet' } {
            Import-RequiredMsiModule 'MsiSystemControlApi.psd1'
        }
        { $_ -in 'BatteryStatus', 'BatteryPlan', 'BatterySet', 'FanStatus', 'FanPlan', 'FanSet', 'DirectProbe', 'DirectGpuPlan', 'DirectGpuRequest' } {
            Import-RequiredMsiModule 'MsiDirectHardwareApi.psd1'
        }
        default {
            throw "Unsupported command: $command"
        }
    }

    try {
        $result = switch ($command) {
            'Status' { Get-MsiGpuModeStatus }
            'Plan' {
                if ([string]::IsNullOrWhiteSpace($target)) { throw '-Target is required for Plan.' }
                Get-MsiGpuModePlan -Target $target
            }
            'Request' {
                if ([string]::IsNullOrWhiteSpace($target)) { throw '-Target is required for Request.' }
                Request-MsiGpuModeSwitch -Target $target -ConfirmRegistryAndFirmwareWrite:$confirmRegFw
            }
            'OCStatus' { Get-MsiGpuOcState }
            'OCPlan' {
                if ([string]::IsNullOrWhiteSpace($target)) { throw '-Target is required for OCPlan.' }
                $p = @{ Target = $target }
                if ($Params.ContainsKey('CoreOffsetMHz')) { $p.CoreOffsetMHz = [int]$Params['CoreOffsetMHz'] }
                if ($Params.ContainsKey('MemoryOffsetMHz')) { $p.MemoryOffsetMHz = [int]$Params['MemoryOffsetMHz'] }
                Get-MsiGpuOcPlan @p
            }
            'OCProbe' { Get-MsiGpuOcNativeInfo }
            'OCSave' {
                if ([string]::IsNullOrWhiteSpace($target)) { throw '-Target is required for OCSave.' }
                if (-not $Params.ContainsKey('CoreOffsetMHz') -or -not $Params.ContainsKey('MemoryOffsetMHz')) {
                    throw 'OCSave requires -CoreOffsetMHz and -MemoryOffsetMHz.'
                }
                Set-MsiGpuOcProfile -Target $target -CoreOffsetMHz ([int]$Params['CoreOffsetMHz']) `
                    -MemoryOffsetMHz ([int]$Params['MemoryOffsetMHz']) -Save `
                    -ConfirmRegistryWrite:$confirmRegWrite `
                    -ExpectedModel $expectedModel -ExpectedGpuName $expectedGpuName
            }
            'OCApply' {
                if (-not $Params.ContainsKey('CoreOffsetMHz') -or -not $Params.ContainsKey('MemoryOffsetMHz')) {
                    throw 'OCApply requires -CoreOffsetMHz and -MemoryOffsetMHz.'
                }
                Invoke-MsiGpuOcOffset -CoreOffsetMHz ([int]$Params['CoreOffsetMHz']) `
                    -MemoryOffsetMHz ([int]$Params['MemoryOffsetMHz']) -Apply `
                    -ConfirmHardwareRisk:$confirmHwRisk `
                    -ExpectedModel $expectedModel -ExpectedGpuName $expectedGpuName
            }
            'SystemStatus' { Get-MsiSystemControlStatus }
            'SystemPlan' {
                if ([string]::IsNullOrWhiteSpace($feature)) { throw '-Feature is required for SystemPlan.' }
                if (-not $Params.ContainsKey('Enabled') -or ([int]$Params['Enabled']) -notin 0, 1) {
                    throw 'SystemPlan requires -Enabled 0 or 1.'
                }
                Get-MsiSystemControlPlan -Feature $feature -Enabled ([bool][int]$Params['Enabled'])
            }
            'SystemSet' {
                if ([string]::IsNullOrWhiteSpace($feature)) { throw '-Feature is required for SystemSet.' }
                if (-not $Params.ContainsKey('Enabled') -or ([int]$Params['Enabled']) -notin 0, 1) {
                    throw 'SystemSet requires -Enabled 0 or 1.'
                }
                Set-MsiSystemControl -Feature $feature -Enabled ([bool][int]$Params['Enabled']) `
                    -ConfirmSystemChange:$confirmSys
            }
            'BatteryStatus' { Get-MsiDirectBatteryState }
            'BatteryPlan' {
                if (-not $Params.ContainsKey('ChargeLimitPercent')) {
                    throw 'BatteryPlan requires -ChargeLimitPercent 60, 80, or 100.'
                }
                Get-MsiDirectBatteryPlan -ChargeLimitPercent ([int]$Params['ChargeLimitPercent'])
            }
            'BatterySet' {
                if (-not $Params.ContainsKey('ChargeLimitPercent')) {
                    throw 'BatterySet requires -ChargeLimitPercent 60, 80, or 100.'
                }
                Set-MsiDirectBatteryLimit -ChargeLimitPercent ([int]$Params['ChargeLimitPercent']) `
                    -ConfirmBatteryChange:$confirmBattery
            }
            'FanStatus' { Get-MsiDirectFanState }
            'FanPlan' {
                if ([string]::IsNullOrWhiteSpace($fanMode)) { throw 'FanPlan requires -FanMode Advanced or Automatic.' }
                $p = @{ Mode = $fanMode }
                if ($fanMode -eq 'Advanced') {
                    if ([string]::IsNullOrWhiteSpace($cpuCurve) -or [string]::IsNullOrWhiteSpace($gpuCurve)) {
                        throw 'Advanced FanPlan requires -CpuCurve and -GpuCurve.'
                    }
                    $p.CpuCurvePercent = ConvertTo-FanCurve -Value $cpuCurve -Name 'CpuCurve'
                    $p.GpuCurvePercent = ConvertTo-FanCurve -Value $gpuCurve -Name 'GpuCurve'
                }
                Get-MsiDirectFanPlan @p
            }
            'FanSet' {
                if ([string]::IsNullOrWhiteSpace($fanMode)) { throw 'FanSet requires -FanMode Advanced or Automatic.' }
                $p = @{ Mode = $fanMode; ConfirmFanChange = $confirmFan }
                if ($fanMode -eq 'Advanced') {
                    if ([string]::IsNullOrWhiteSpace($cpuCurve) -or [string]::IsNullOrWhiteSpace($gpuCurve)) {
                        throw 'Advanced FanSet requires -CpuCurve and -GpuCurve.'
                    }
                    $p.CpuCurvePercent = ConvertTo-FanCurve -Value $cpuCurve -Name 'CpuCurve'
                    $p.GpuCurvePercent = ConvertTo-FanCurve -Value $gpuCurve -Name 'GpuCurve'
                }
                Set-MsiDirectFanControl @p
            }
            'DirectProbe' { Get-MsiDirectHardwareProbe }
            'DirectGpuPlan' {
                if ([string]::IsNullOrWhiteSpace($target)) { throw '-Target is required for DirectGpuPlan.' }
                Get-MsiDirectGpuModePlan -Target $target
            }
            'DirectGpuRequest' {
                if ([string]::IsNullOrWhiteSpace($target)) { throw '-Target is required for DirectGpuRequest.' }
                Request-MsiDirectGpuModeSwitch -Target $target -ConfirmDirectFirmwareWrite:$confirmDirectFw
            }
        }

        $outputText = if ($asJson) {
            $result | ConvertTo-Json -Depth 8 -Compress
        }
        else {
            ($result | Format-List * | Out-String).Trim()
        }

        $exitCode = 0
        if ($null -ne $result.PSObject.Properties['Success'] -and -not [bool]$result.Success) {
            $exitCode = if ($null -ne $result.PSObject.Properties['ExitCode']) {
                [int]$result.ExitCode
            }
            else {
                1
            }
        }
        return [pscustomobject]@{ ExitCode = $exitCode; Output = $outputText }
    }
    catch {
        $failure = [pscustomobject]@{
            ApiVersion = '0.6.0'
            Success    = $false
            Operation  = $command
            ExitCode   = 1
            Error      = $_.Exception.Message
        }
        $outputText = if ($asJson) {
            $failure | ConvertTo-Json -Depth 4 -Compress
        }
        else {
            ($failure | Format-List * | Out-String).Trim()
        }
        return [pscustomobject]@{ ExitCode = 1; Output = $outputText }
    }
}

function Invoke-ReadApStateInProcess {
    Import-RequiredMsiModule 'MsiDirectHardwareApi.psd1'
    $module = Get-Module MsiDirectHardwareApi
    try {
        $probeResult = & $module {
            $mutex = Enter-MsiDirectAcpiMutex
            try {
                $context = New-MsiDirectAcpiContext
                Invoke-MsiDirectAcpiGet -Context $context -Method 'Get_AP' -Selector 0x00
            }
            finally {
                Exit-MsiDirectAcpiMutex -Mutex $mutex
            }
        }
        [byte[]]$response = $probeResult.Response
        if ($null -eq $response -or $response.Length -lt 3) {
            throw "Get_AP returned an invalid byte array."
        }
        $previewLength = [Math]::Min(7, $response.Length)
        $preview = [BitConverter]::ToString($response, 0, $previewLength).Replace('-', ' ')
        [byte]$flag = $response[0]
        [byte]$data1 = $response[2]
        [byte]$msiPayload = (($data1 -band 0xFC) -bor 0x01)
        $lines = @(
            'WMI method          : root/WMI:MSI_ACPI.Get_AP'
            'Request selector    : 0x00'
            ('Response[0..{0}]     : {1}' -f ($previewLength - 1), $preview)
            ('Flag                : 0x{0:X2}' -f $flag)
            ('Data[1]             : 0x{0:X2}' -f $data1)
            ('MSI-derived payload : 0x{0:X2} (calculated only; NOT WRITTEN)' -f $msiPayload)
        )
        if ($flag -eq 0) {
            $lines += 'Firmware returned Flag=0. State is unknown.'
            return [pscustomobject]@{ ExitCode = 4; Output = ($lines -join "`n") }
        }
        return [pscustomobject]@{ ExitCode = 0; Output = ($lines -join "`n") }
    }
    catch {
        return [pscustomobject]@{
            ExitCode = 1
            Output   = ('Read-only MSI_ACPI.Get_AP query failed: ' + $_.Exception.Message)
        }
    }
}

function Write-WorkerResponse {
    param([Parameter(Mandatory = $true)][object]$Payload)

    $json = $Payload | ConvertTo-Json -Depth 4 -Compress
    [Console]::Out.WriteLine($json)
    [Console]::Out.Flush()
}

# Handshake line: signals the Python client that the warm PowerShell runtime is ready.
Write-WorkerResponse ([pscustomobject]@{ ready = $true; pid = $PID })

while ($true) {
    $line = [Console]::In.ReadLine()
    if ($null -eq $line) {
        break
    }
    if ([string]::IsNullOrWhiteSpace($line)) {
        continue
    }

    $reqId = 0
    try {
        $req = $line | ConvertFrom-Json
        if ($null -ne $req.PSObject.Properties['id']) {
            $reqId = [int]$req.id
        }
        if ($null -ne $req.PSObject.Properties['shutdown'] -and [bool]$req.shutdown) {
            Write-WorkerResponse ([pscustomobject]@{ id = $reqId; exitCode = 0; output = 'bye' })
            break
        }
        if ($null -ne $req.PSObject.Properties['ping'] -and [bool]$req.ping) {
            Write-WorkerResponse ([pscustomobject]@{ id = $reqId; exitCode = 0; output = 'pong' })
            continue
        }

        $scriptName = if ($null -ne $req.PSObject.Properties['script']) { [string]$req.script } else { '' }
        [string[]]$argArray = @()
        if ($null -ne $req.PSObject.Properties['args'] -and $null -ne $req.args) {
            $argArray = @($req.args | ForEach-Object { [string]$_ })
        }

        if ($scriptName -ieq 'Invoke-FuckMsiCenter.ps1') {
            $params = Parse-CliArgs -ArgList $argArray
            $res = Invoke-ApiCommandInProcess -Params $params
            Write-WorkerResponse ([pscustomobject]@{
                id       = $reqId
                exitCode = [int]$res.ExitCode
                output   = [string]$res.Output
            })
        }
        elseif ($scriptName -ieq 'Read-MsiGpuSwitchRequestState.ps1') {
            $res = Invoke-ReadApStateInProcess
            Write-WorkerResponse ([pscustomobject]@{
                id       = $reqId
                exitCode = [int]$res.ExitCode
                output   = [string]$res.Output
            })
        }
        else {
            Write-WorkerResponse ([pscustomobject]@{
                id       = $reqId
                exitCode = 1
                output   = "Unsupported worker script target: $scriptName"
            })
        }
    }
    catch {
        Write-WorkerResponse ([pscustomobject]@{
            id       = $reqId
            exitCode = 1
            output   = $_.Exception.Message
        })
    }
}
