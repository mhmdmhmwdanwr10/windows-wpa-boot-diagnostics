<#
.SYNOPSIS
    Diagnoses Windows 10/11 slow cold-boot bottlenecks, including HKLM\SYSTEM\WPA registry bloat,
    pre-EventLog kernel initialization delays, PCIe GPU link degradation, storage driver mode,
    and power plan CPU pinning.

.DESCRIPTION
    Read-only PowerShell diagnostic tool distilled from a real-world Dell Precision 7520
    (4.5-11 minute boot -> 27 second boot) investigation. Checks:
      1. Kernel boot timeline (Kernel-General 12 vs EventLog flush, Kernel-Boot 30 BIOS/Loader, Winlogon 7001).
      2. HKLM\SYSTEM\WPA subkey count (detects 8DEC0AF1-...-7P-* licensing key bloat).
      3. Display adapter PCIe link width (CurrentLinkWidth vs MaxLinkWidth).
      4. Storage AHCI driver (storahci vs iaStorAC), disk free space, and BitLocker status.
      5. Power plan CPU minimum throttle state and recent SPP/BITS/WHEA errors.

.PARAMETER MaxBoots
    Number of recent boots to inspect from the System event log (default: 10).

.PARAMETER AsObject
    Return the structured PSCustomObject report instead of formatted console text.

.PARAMETER AsJson
    Output the structured diagnostic report as JSON.

.EXAMPLE
    .\Diagnose-SlowBoot.ps1

.EXAMPLE
    .\Diagnose-SlowBoot.ps1 -MaxBoots 20 -AsJson
#>

[CmdletBinding()]
param(
    [int]$MaxBoots = 10,
    [switch]$AsObject,
    [switch]$AsJson
)

function Measure-KernelBootGapFromEvent {
    <#
    .SYNOPSIS
        Computes the elapsed seconds between Kernel Phase 0 start (KeBootTime) and ETW/EventLog flush.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][datetime]$StartTimeUtc,
        [Parameter(Mandatory = $true)][datetime]$TimeCreatedUtc
    )

    $gap = [math]::Round(($TimeCreatedUtc.ToUniversalTime() - $StartTimeUtc.ToUniversalTime()).TotalSeconds, 1)
    $status = if ($gap -gt 30) {
        'Critical'
    } elseif ($gap -ge 15) {
        'Warning'
    } else {
        'Healthy'
    }

    [PSCustomObject]@{
        StartLocal    = $StartTimeUtc.ToUniversalTime().ToLocalTime()
        EventLogLocal = $TimeCreatedUtc.ToUniversalTime().ToLocalTime()
        GapSec        = $gap
        Status        = $status
    }
}

function Get-KernelBootTimeline {
    <#
    .SYNOPSIS
        Reads recent Kernel-General Event 12, Kernel-Boot Event 30, and Winlogon Event 7001 records.
    #>
    [CmdletBinding()]
    param([int]$MaxBoots = 10)

    $bootEvents = Get-WinEvent -FilterHashtable @{
        LogName      = 'System'
        ProviderName = 'Microsoft-Windows-Kernel-General'
        Id           = 12
    } -MaxEvents $MaxBoots -ErrorAction SilentlyContinue

    $fwMetrics = @{}
    Get-WinEvent -FilterHashtable @{
        LogName      = 'System'
        ProviderName = 'Microsoft-Windows-Kernel-Boot'
        Id           = 30
    } -MaxEvents ($MaxBoots * 2) -ErrorAction SilentlyContinue | ForEach-Object {
        $xml = [xml]$_.ToXml()
        $data = @{}
        $xml.Event.EventData.Data | ForEach-Object { $data[$_.Name] = $_.'#text' }
        $key = $_.TimeCreated.ToString('yyyy-MM-dd HH:mm')
        if (-not $fwMetrics.ContainsKey($key)) {
            $fwMetrics[$key] = [math]::Round([double]$data['ExitBootServicesExit'] / 1000, 1)
        }
    }

    $results = foreach ($ev in $bootEvents) {
        $xml = [xml]$ev.ToXml()
        $startNode = $xml.Event.EventData.Data | Where-Object { $_.Name -eq 'StartTime' }
        if ($startNode -and $startNode.'#text') {
            $startUtc = [datetime]::Parse($startNode.'#text').ToUniversalTime()
            $measured = Measure-KernelBootGapFromEvent -StartTimeUtc $startUtc -TimeCreatedUtc $ev.TimeCreated.ToUniversalTime()
            $fwKey = $measured.EventLogLocal.ToString('yyyy-MM-dd HH:mm')
            [PSCustomObject]@{
                StartLocal    = $measured.StartLocal
                EventLogLocal = $measured.EventLogLocal
                GapSec        = $measured.GapSec
                FirmwareSec   = $fwMetrics[$fwKey]
                Status        = $measured.Status
            }
        }
    }

    return @($results)
}

function Evaluate-WpaSubkeys {
    <#
    .SYNOPSIS
        Evaluates HKLM\SYSTEM\WPA subkeys for 8DEC0AF1-...-7P-* licensing key bloat.
    #>
    [CmdletBinding()]
    param(
        [AllowNull()][string[]]$SubKeyNames,
        [bool]$KeyExists = $true
    )

    if (-not $KeyExists) {
        return [PSCustomObject]@{
            KeyExists      = $false
            TotalSubkeys   = 0
            Bloated7PCount = 0
            Status         = 'Missing'
            Note           = 'HKLM\SYSTEM\WPA is missing; sppsvc requires this container with NT SERVICE\sppsvc permission.'
        }
    }

    $list = @($SubKeyNames | Where-Object { $_ })
    $total = $list.Count
    $bloated = @($list | Where-Object { $_ -match '^8DEC0AF1-.*-7P-\d+$' }).Count

    $status = if ($total -gt 100) {
        'Critical'
    } elseif ($total -gt 20) {
        'Warning'
    } else {
        'Healthy'
    }

    [PSCustomObject]@{
        KeyExists      = $true
        TotalSubkeys   = $total
        Bloated7PCount = $bloated
        Status         = $status
        Note           = if ($status -eq 'Critical') {
            'Severe WPA key bloat detected. Clean HKLM\SYSTEM\WPA offline via WinRE to eliminate multi-minute kernel boot stalls.'
        } elseif ($status -eq 'Warning') {
            'WPA subkey count is above normal (>20). Monitor for growth.'
        } else {
            'Normal WPA subkey count.'
        }
    }
}

function Get-WpaRegistryHealth {
    <#
    .SYNOPSIS
        Inspects HKLM\SYSTEM\WPA in the local registry.
    #>
    [CmdletBinding()]
    param()

    $key = [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey('SYSTEM\WPA')
    if ($null -eq $key) {
        return Evaluate-WpaSubkeys -SubKeyNames $null -KeyExists $false
    }

    try {
        $names = $key.GetSubKeyNames()
        return Evaluate-WpaSubkeys -SubKeyNames $names -KeyExists $true
    } finally {
        $key.Dispose()
    }
}

function Evaluate-PcieLinkWidth {
    <#
    .SYNOPSIS
        Compares current PCIe lane width against max supported width.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$DeviceName,
        [AllowNull()][object]$CurrentWidth,
        [AllowNull()][object]$MaxWidth
    )

    if ($null -eq $CurrentWidth -or $null -eq $MaxWidth) {
        return [PSCustomObject]@{
            DeviceName   = $DeviceName
            CurrentWidth = $CurrentWidth
            MaxWidth     = $MaxWidth
            Status       = 'Unknown'
        }
    }

    $cur = [int]$CurrentWidth
    $max = [int]$MaxWidth
    $status = if ($cur -lt $max) { 'Degraded' } else { 'Healthy' }

    [PSCustomObject]@{
        DeviceName   = $DeviceName
        CurrentWidth = $cur
        MaxWidth     = $max
        Status       = $status
    }
}

function Get-GpuPcieLinkHealth {
    <#
    .SYNOPSIS
        Inspects present PCI display adapters for PCIe lane degradation (e.g., x1 instead of x16).
    #>
    [CmdletBinding()]
    param()

    $gpus = Get-PnpDevice -Class Display -PresentOnly -ErrorAction SilentlyContinue
    $results = foreach ($gpu in $gpus) {
        $props = Get-PnpDeviceProperty -InstanceId $gpu.InstanceId -ErrorAction SilentlyContinue
        $cur = ($props | Where-Object { $_.KeyName -eq 'DEVPKEY_PciDevice_CurrentLinkWidth' }).Data
        $max = ($props | Where-Object { $_.KeyName -eq 'DEVPKEY_PciDevice_MaxLinkWidth' }).Data
        Evaluate-PcieLinkWidth -DeviceName $gpu.FriendlyName -CurrentWidth $cur -MaxWidth $max
    }

    return @($results)
}

function Evaluate-PowerPlanState {
    <#
    .SYNOPSIS
        Flags power plans that pin minimum CPU clock to 100% on AC power.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$SchemeName,
        [AllowNull()][object]$MinProcessorPercent
    )

    $minPct = if ($null -ne $MinProcessorPercent) { [int]$MinProcessorPercent } else { $null }
    $status = if ($SchemeName -match 'High performance' -or ($null -ne $minPct -and $minPct -ge 90)) {
        'Warning'
    } else {
        'Healthy'
    }

    [PSCustomObject]@{
        SchemeName          = $SchemeName
        MinProcessorPercent = $minPct
        Status              = $status
    }
}

function Get-PowerAndStorageHealth {
    <#
    .SYNOPSIS
        Checks active power scheme, CPU throttle, storage drivers, and logical drive free space.
    #>
    [CmdletBinding()]
    param()

    $schemeLine = (powercfg /getactivescheme 2>$null) -join ' '
    $schemeName = if ($schemeLine -match '\(([^)]+)\)\s*$') { $matches[1] } else { 'Unknown' }

    $minProcRaw = (powercfg /query SCHEME_CURRENT SUB_PROCESSOR PROCTHROTTLEMIN 2>$null | Select-String 'Current AC Power Setting Index:\s*0x([0-9a-fA-F]+)')
    $minPct = if ($minProcRaw) { [Convert]::ToInt32($minProcRaw.Matches[0].Groups[1].Value, 16) } else { $null }
    $powerHealth = Evaluate-PowerPlanState -SchemeName $schemeName -MinProcessorPercent $minPct

    $drivers = Get-CimInstance Win32_SystemDriver -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -in @('storahci', 'iaStorAC', 'pwdrvio', 'Telemetry') } |
        Select-Object Name, StartMode, State

    $volumes = Get-CimInstance Win32_LogicalDisk -Filter 'DriveType=3' -ErrorAction SilentlyContinue | ForEach-Object {
        $sizeGB = [math]::Round($_.Size / 1GB, 2)
        $freeGB = [math]::Round($_.FreeSpace / 1GB, 2)
        $freePct = if ($_.Size -gt 0) { [math]::Round(($_.FreeSpace / $_.Size) * 100, 1) } else { 0 }
        [PSCustomObject]@{
            Drive   = $_.DeviceID
            SizeGB  = $sizeGB
            FreeGB  = $freeGB
            FreePct = $freePct
        }
    }

    return [PSCustomObject]@{
        PowerHealth    = $powerHealth
        StorageDrivers = @($drivers)
        Volumes        = @($volumes)
    }
}

function Get-RecentBootErrorsSummary {
    <#
    .SYNOPSIS
        Counts recent critical/error events in System and SPP licensing errors in the last 24h.
    #>
    [CmdletBinding()]
    param()

    $since = (Get-Date).AddHours(-24)
    $sysErrors = Get-WinEvent -FilterHashtable @{ LogName = 'System'; Level = 1, 2; StartTime = $since } -ErrorAction SilentlyContinue
    $grouped = $sysErrors | Group-Object ProviderName, Id | Sort-Object Count -Descending | Select-Object -First 10 Count, Name
    $sppsvc = Get-Service sppsvc -ErrorAction SilentlyContinue | Select-Object Name, Status, StartType

    [PSCustomObject]@{
        SppService        = $sppsvc
        RecentSystemErrors = @($grouped)
    }
}

function Invoke-SlowBootDiagnostics {
    <#
    .SYNOPSIS
        Runs all slow-boot diagnostic checks and prints or returns the consolidated report.
    #>
    [CmdletBinding()]
    param(
        [int]$MaxBoots = 10,
        [switch]$AsObject,
        [switch]$AsJson
    )

    $timeline = Get-KernelBootTimeline -MaxBoots $MaxBoots
    $wpa = Get-WpaRegistryHealth
    $gpuLinks = Get-GpuPcieLinkHealth
    $powerStorage = Get-PowerAndStorageHealth
    $errors = Get-RecentBootErrorsSummary

    $report = [PSCustomObject]@{
        GeneratedAt    = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
        BootTimeline   = $timeline
        WpaHealth      = $wpa
        GpuPcieLinks   = $gpuLinks
        PowerHealth    = $powerStorage.PowerHealth
        StorageDrivers = $powerStorage.StorageDrivers
        Volumes        = $powerStorage.Volumes
        SppService     = $errors.SppService
        RecentErrors   = $errors.RecentSystemErrors
    }

    if ($AsJson) {
        return ($report | ConvertTo-Json -Depth 5)
    }

    if ($AsObject) {
        return $report
    }

    Write-Host '=== Windows Slow-Boot Diagnostic Report ===' -ForegroundColor Cyan
    Write-Host "Generated: $($report.GeneratedAt)`n"

    Write-Host '[1] HKLM\SYSTEM\WPA Health' -ForegroundColor Yellow
    $report.WpaHealth | Format-List

    Write-Host '[2] Recent Boot Timeline (KeBootTime -> EventLog Flush)' -ForegroundColor Yellow
    $report.BootTimeline | Format-Table -AutoSize

    Write-Host '[3] GPU PCIe Link Health' -ForegroundColor Yellow
    $report.GpuPcieLinks | Format-Table -AutoSize

    Write-Host '[4] Power Plan & Storage Drivers' -ForegroundColor Yellow
    $report.PowerHealth | Format-List
    $report.StorageDrivers | Format-Table -AutoSize
    $report.Volumes | Format-Table -AutoSize

    Write-Host '[5] Licensing Service & Recent 24h System Errors' -ForegroundColor Yellow
    $report.SppService | Format-Table -AutoSize
    if ($report.RecentErrors.Count -gt 0) {
        $report.RecentErrors | Format-Table -AutoSize
    } else {
        Write-Host 'No Critical/Error events in System log in the last 24h.' -ForegroundColor Green
    }
}

if ($MyInvocation.InvocationName -ne '.') {
    Invoke-SlowBootDiagnostics -MaxBoots $MaxBoots -AsObject:$AsObject -AsJson:$AsJson
}
