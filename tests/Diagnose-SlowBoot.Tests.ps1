$scriptPath = Join-Path (Split-Path $PSScriptRoot -Parent) 'Diagnose-SlowBoot.ps1'

Describe 'Diagnose-SlowBoot Unit Tests' {
    BeforeAll {
        if (Test-Path $scriptPath) {
            . $scriptPath
        }
    }

    Context 'Measure-KernelBootGapFromEvent' {
        It 'marks normal sub-second gap as Healthy' {
            $start = [datetime]'2026-12-25T03:47:56.500Z'
            $logged = [datetime]'2026-12-25T03:47:57.200Z'
            $res = Measure-KernelBootGapFromEvent -StartTimeUtc $start -TimeCreatedUtc $logged
            $res.GapSec | Should Be 0.7
            $res.Status | Should Be 'Healthy'
        }

        It 'marks 20-second gap as Warning' {
            $start = [datetime]'2026-12-25T03:00:00.000Z'
            $logged = [datetime]'2026-12-25T03:00:20.000Z'
            $res = Measure-KernelBootGapFromEvent -StartTimeUtc $start -TimeCreatedUtc $logged
            $res.GapSec | Should Be 20.0
            $res.Status | Should Be 'Warning'
        }

        It 'marks 250-second gap as Critical' {
            $start = [datetime]'2026-12-25T03:08:13.500Z'
            $logged = [datetime]'2026-12-25T03:12:24.000Z'
            $res = Measure-KernelBootGapFromEvent -StartTimeUtc $start -TimeCreatedUtc $logged
            $res.GapSec | Should Be 250.5
            $res.Status | Should Be 'Critical'
        }
    }

    Context 'Evaluate-WpaSubkeys' {
        It 'reports Healthy when only 1 normal subkey exists' {
            $keys = @('8DEC0AF1-0341-4b93-85CD-72606C2DF94C-7P-1')
            $res = Evaluate-WpaSubkeys -SubKeyNames $keys
            $res.TotalSubkeys | Should Be 1
            $res.Bloated7PCount | Should Be 1
            $res.Status | Should Be 'Healthy'
        }

        It 'reports Warning when between 21 and 100 subkeys exist' {
            $keys = 1..30 | ForEach-Object { "8DEC0AF1-0341-4b93-85CD-72606C2DF94C-7P-$_" }
            $res = Evaluate-WpaSubkeys -SubKeyNames $keys
            $res.TotalSubkeys | Should Be 30
            $res.Status | Should Be 'Warning'
        }

        It 'reports Critical when over 100 7P subkeys exist' {
            $keys = 1..250 | ForEach-Object { "8DEC0AF1-0341-4b93-85CD-72606C2DF94C-7P-$_" }
            $res = Evaluate-WpaSubkeys -SubKeyNames $keys
            $res.TotalSubkeys | Should Be 250
            $res.Bloated7PCount | Should Be 250
            $res.Status | Should Be 'Critical'
        }

        It 'reports Missing when WPA key is null or absent' {
            $res = Evaluate-WpaSubkeys -SubKeyNames $null -KeyExists $false
            $res.Status | Should Be 'Missing'
            $res.TotalSubkeys | Should Be 0
        }
    }

    Context 'Evaluate-PcieLinkWidth' {
        It 'reports Healthy when CurrentWidth equals MaxWidth (x16)' {
            $res = Evaluate-PcieLinkWidth -DeviceName 'NVIDIA Quadro M2200' -CurrentWidth 16 -MaxWidth 16
            $res.Status | Should Be 'Healthy'
        }

        It 'reports Degraded when CurrentWidth is less than MaxWidth (x1 vs x16)' {
            $res = Evaluate-PcieLinkWidth -DeviceName 'NVIDIA Quadro M2200' -CurrentWidth 1 -MaxWidth 16
            $res.Status | Should Be 'Degraded'
        }

        It 'reports Unknown when widths are not available' {
            $res = Evaluate-PcieLinkWidth -DeviceName 'Intel Iris Pro' -CurrentWidth $null -MaxWidth $null
            $res.Status | Should Be 'Unknown'
        }
    }

    Context 'Evaluate-PowerPlanState' {
        It 'warns when High performance pins minimum CPU state to 100%' {
            $res = Evaluate-PowerPlanState -SchemeName 'High performance' -MinProcessorPercent 100
            $res.Status | Should Be 'Warning'
        }

        It 'reports Healthy for Balanced plan with low min processor state' {
            $res = Evaluate-PowerPlanState -SchemeName 'Balanced' -MinProcessorPercent 5
            $res.Status | Should Be 'Healthy'
        }
    }

    Context 'Invoke-SlowBootDiagnostics Integration' {
        It 'returns a complete diagnostic report object when invoked with -AsObject' {
            $report = Invoke-SlowBootDiagnostics -MaxBoots 3 -AsObject
            $report | Should Not BeNullOrEmpty
            $report.BootTimeline | Should Not BeNullOrEmpty
            $report.WpaHealth | Should Not BeNullOrEmpty
            $report.PowerHealth | Should Not BeNullOrEmpty
            $report.StorageDrivers | Should Not BeNullOrEmpty
        }
    }
}
