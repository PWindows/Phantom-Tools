Describe 'Phantom node health' {
    BeforeAll {
        Import-Module (Join-Path $PSScriptRoot '../modules/NodeHealth.psm1') -Force
        # Pester can replace the commands even on a runner without the Hyper-V module.
        & (Get-Module NodeHealth) {
            if (!(Get-Command Get-VM -ErrorAction SilentlyContinue)) {
                function script:Get-VM { [CmdletBinding()] param([guid]$Id) throw 'Unmocked Get-VM' }
            }
            if (!(Get-Command Get-VMFirmware -ErrorAction SilentlyContinue)) {
                function script:Get-VMFirmware { [CmdletBinding()] param($VM) throw 'Unmocked Get-VMFirmware' }
            }
            if (!(Get-Command Get-VHD -ErrorAction SilentlyContinue)) {
                function script:Get-VHD { [CmdletBinding()] param([string]$Path) throw 'Unmocked Get-VHD' }
            }
        }
        function Write-TestNodeRecord($Record) {
            $Record | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath (Join-Path $TestDrive 'node.json')
        }
    }

    BeforeEach {
        Mock Get-WingsConnection -ModuleName NodeHealth { @{ Target = 'mock' } }
        Mock Invoke-WingsSSH -ModuleName NodeHealth { throw 'SECRET-SSH-ERROR' }
        Mock Get-VM -ModuleName NodeHealth { throw 'SECRET-HYPERV-ERROR' }
        Mock Get-VMFirmware -ModuleName NodeHealth -RemoveParameterType VM { throw 'SECRET-FIRMWARE-ERROR' }
        Mock Get-VHD -ModuleName NodeHealth { throw 'SECRET-VHD-ERROR' }
    }

    It 'reports no provisioned VM without starting any probe' {
        Get-PhantomNodeHealth $TestDrive | Select-Object -ExpandProperty Status | Should -Be 'NotProvisioned'
        Should -Invoke Get-WingsConnection -ModuleName NodeHealth -Times 0 -Exactly
        Should -Invoke Get-VM -ModuleName NodeHealth -Times 0 -Exactly
    }

    It 'reports Trixie metadata and independent guest and Hyper-V measurements' {
        $vmId = '31b78000-145f-43dc-b289-959e265a90ca'
        $uuid = '61b78000-145f-43dc-b289-959e265a90ca'
        $diskId = 'a1b78000-145f-43dc-b289-959e265a90ca'
        $directory = Join-Path $TestDrive 'disks'
        $null = New-Item -ItemType Directory -Path $directory
        [IO.File]::WriteAllBytes((Join-Path $directory 'Membrane.vhdx'), (New-Object byte[] 512))
        Write-TestNodeRecord @{
            Ready = $true; VmId = $vmId; Directory = $directory; System = $diskId
            MemoryProfile = 'Dynamic'; VolumeUuid = $uuid
            Image = @{ Version = 'trixie-1.0'; ManifestSha256 = 'a' * 64 }
            LastSuccessfulRestoreTestUtc = '2026-12-31T10:00:00+08:00'
            Credential = 'SECRET-STATE'
        }
        Mock Invoke-WingsSSH -ModuleName NodeHealth {
            @{
                Code = 0
                Text = @'
kernel=6.12.63+deb13-amd64
secureBoot=On
updates=3
cpu=0.50
memory=1.25
io=0.00
docker=4096
containerd=8192
mount=Mounted
mountOptions=Expected
uuid=61b78000-145f-43dc-b289-959e265a90ca
credentials=SECRET-OUTPUT
'@
                Error = 'SECRET-STDERR'
            }
        }
        Mock Get-VM -ModuleName NodeHealth {
            [pscustomobject]@{ State = 'Running'; MemoryAssigned = 4GB; MemoryDemand = 3GB; DynamicMemoryEnabled = $true }
        }
        Mock Get-VMFirmware -ModuleName NodeHealth -RemoveParameterType VM {
            [pscustomobject]@{ SecureBoot = 'Off'; SecureBootTemplate = 'MicrosoftUEFICertificateAuthority' }
        }
        Mock Get-VHD -ModuleName NodeHealth {
            [pscustomobject]@{ Size = 40GB; DiskIdentifier = 'b1b78000-145f-43dc-b289-959e265a90ca' }
        }

        $result = Get-PhantomNodeHealth $TestDrive
        $result.Status | Should -Be 'Reachable'
        $result.VmState | Should -Be 'Running'
        $result.Image.Version | Should -Be 'trixie-1.0'
        $result.Image.ManifestSha256 | Should -Be ('a' * 64)
        $result.SecureBoot.Expected | Should -Be 'On'
        $result.SecureBoot.Observed | Should -Be 'Off'
        $result.SecureBoot.GuestObserved | Should -Be 'On'
        $result.Kernel | Should -Be '6.12.63+deb13-amd64'
        $result.PendingUpdates | Should -Be 3
        $result.GameSliceSomeAvg10Percent.Memory | Should -Be 1.25
        $result.Disk.DockerUsedBytes | Should -Be 4096
        $result.Disk.ContainerdUsedBytes | Should -Be 8192
        $result.Disk.System.ExpectedId | Should -Be $diskId
        $result.Disk.System.FileStatus | Should -Be 'IdentityMismatch'
        $result.Disk.System.FileBytes | Should -Be 512
        $result.Disk.System.CapacityBytes | Should -Be 40GB
        $result.Disk.Servers.FileStatus | Should -Be 'Missing'
        $result.Memory.ObservedProfile | Should -Be 'Dynamic'
        $result.Memory.MinimumMiB | Should -Be 2048
        $result.Memory.StartupMiB | Should -Be 4096
        $result.Memory.MaximumMiB | Should -Be 8192
        $result.Memory.GameBudgetMiB | Should -Be 2048
        $result.Memory.AssignedBytes | Should -Be 4GB
        $result.Memory.DemandBytes | Should -Be 3GB
        $result.GameMount.Status | Should -Be 'Healthy'
        $result.GameMount.ExpectedUuid | Should -Be $uuid
        $result.GameMount.ExpectedUuidSource | Should -Be 'HostRecord'
        $result.LastSuccessfulRestoreTestUtc | Should -Be '2026-12-31T02:00:00.0000000Z'
        $result | ConvertTo-Json -Depth 8 | Should -Not -Match 'SECRET-'
        Should -Invoke Invoke-WingsSSH -ModuleName NodeHealth -Times 1 -Exactly -ParameterFilter {
            $Command -eq 'sh -s' -and $Payload -like '*apt *list --upgradable*' -and $Payload -notmatch '\r' -and $Timeout -eq 30
        }
    }

    It 'keeps static expectations for a legacy record when SSH and Hyper-V are unavailable' {
        Write-TestNodeRecord @{ Ready = $true; VmId = '31b78000-145f-43dc-b289-959e265a90ca' }
        $result = Get-PhantomNodeHealth $TestDrive
        $result.Status | Should -Be 'Unavailable'
        $result.Image.Version | Should -BeNullOrEmpty
        $result.SecureBoot.Observed | Should -BeNullOrEmpty
        $result.Memory.Profile | Should -Be 'Static'
        $result.Memory.GameBudgetMiB | Should -Be 6144
        $result.Memory.AssignedBytes | Should -BeNullOrEmpty
        $result.Memory.DemandBytes | Should -BeNullOrEmpty
        $result.GameMount.Status | Should -Be 'Unknown'
        $result.PSObject.Properties['LastSuccessfulRestoreTestUtc'] | Should -BeNullOrEmpty
        $result | ConvertTo-Json -Depth 8 | Should -Not -Match 'SECRET-'
        Should -Invoke Get-VMFirmware -ModuleName NodeHealth -Times 0 -Exactly
    }

    It 'reports a substituted mount and ignores malformed guest values' {
        Write-TestNodeRecord @{ Ready = $true; VolumeUuid = '61b78000-145f-43dc-b289-959e265a90ca' }
        Mock Invoke-WingsSSH -ModuleName NodeHealth {
            @{
                Code = 0
                Text = @'
kernel=SECRET-KERNEL
updates=SECRET-UPDATES
memory=999.00
docker=-1
containerd=0
mount=Mounted
mountOptions=Expected
uuid=51b78000-145f-43dc-b289-959e265a90ca
'@
            }
        }
        $result = Get-PhantomNodeHealth $TestDrive
        $result.GameMount.Status | Should -Be 'UuidMismatch'
        $result.Kernel | Should -BeNullOrEmpty
        $result.PendingUpdates | Should -BeNullOrEmpty
        $result.GameSliceSomeAvg10Percent.Memory | Should -BeNullOrEmpty
        $result.Disk.DockerUsedBytes | Should -BeNullOrEmpty
        $result.Disk.ContainerdUsedBytes | Should -Be 0
        $result | ConvertTo-Json -Depth 8 | Should -Not -Match 'SECRET-'
    }

    It 'uses the independent guest volume record for legacy nodes' {
        Write-TestNodeRecord @{ Ready = $true }
        Mock Invoke-WingsSSH -ModuleName NodeHealth {
            @{ Code = 0; Text = "mount=Missing`nlegacyUuid=61b78000-145f-43dc-b289-959e265a90ca" }
        }
        $result = Get-PhantomNodeHealth $TestDrive
        $result.GameMount.Status | Should -Be 'Missing'
        $result.GameMount.ExpectedUuidSource | Should -Be 'LegacyGuestRecord'
        $result.GameMount.ObservedUuid | Should -BeNullOrEmpty
    }
}
