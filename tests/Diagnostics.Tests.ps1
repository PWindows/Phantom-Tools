Describe 'Phantom Doctor' {
    BeforeAll {
        Import-Module (Join-Path $PSScriptRoot '../modules/Diagnostics.psm1') -Force
        $script:panelRoot = Join-Path $TestDrive 'panel'
        $script:localRoot = Join-Path $TestDrive 'local'
        $script:stateRoot = Join-Path $TestDrive 'state'
        $null = New-Item -ItemType Directory -Path (Join-Path $panelRoot 'vendor/composer') -Force
        $null = New-Item -ItemType Directory -Path $localRoot
        Set-Content -LiteralPath (Join-Path $panelRoot '.env') -Value 'APP_KEY=SECRET-DOCTOR-TEST'
        Set-Content -LiteralPath (Join-Path $panelRoot 'composer.lock') -Value '{"packages":[{"name":"laravel/framework","version":"v13.49.0"},{"name":"test/missing","version":"1.0.0"}]}'
        Set-Content -LiteralPath (Join-Path $panelRoot 'vendor/composer/installed.json') -Value '{"packages":[{"name":"laravel/framework","version":"v13.48.0"}]}'
    }

    BeforeEach {
        Mock Get-CimInstance -ModuleName Diagnostics { throw 'CIM unavailable' }
        Mock Get-Service -ModuleName Diagnostics { throw 'Service query unavailable' }
        Mock Get-NetTCPConnection -ModuleName Diagnostics {
            [pscustomobject]@{ LocalPort = 18080; LocalAddress = '127.0.0.1'; OwningProcess = $PID }
        }
        Mock Get-NetRoute -ModuleName Diagnostics {
            [pscustomobject]@{ DestinationPrefix = '0.0.0.0/0'; InterfaceAlias = 'Default' }
            [pscustomobject]@{ DestinationPrefix = '192.168.0.0/16'; InterfaceAlias = 'VPN' }
            [pscustomobject]@{ DestinationPrefix = '192.168.247.16/28'; InterfaceAlias = 'Adjacent' }
        }
        Mock Get-NetNat -ModuleName Diagnostics {
            [pscustomobject]@{ InternalIPInterfaceAddressPrefix = '172.28.0.0/16'; Name = 'Existing' }
        }
    }

    It 'reports missing paths, dependency drift, and listener ownership without disclosing secrets' {
        $result = Get-PhantomDiagnostics -PanelRoot $panelRoot -LocalRoot $localRoot -StateRoot $stateRoot
        $result.Paths.State.Status | Should -Be 'Missing'
        Test-Path -LiteralPath $stateRoot | Should -BeFalse
        $result.Paths.PanelEnvironment.Status | Should -Be 'Present'
        $result.Paths.Php.Status | Should -Be 'Missing'
        $result.Composer.Status | Should -Be 'Checked'
        $result.Composer.Differences.Count | Should -Be 2
        ($result.Composer.Differences | Where-Object Name -eq 'laravel/framework').Installed | Should -Be 'v13.48.0'
        ($result.Ports | Where-Object Port -eq 18080).Listeners[0].Pid | Should -Be $PID
        ($result.Ports | Where-Object Port -eq 18081).Status | Should -Be 'NotListening'
        $result | ConvertTo-Json -Depth 8 | Should -Not -Match 'SECRET-DOCTOR-TEST'
    }

    It 'reports true IPv4 overlap and lists unrelated NAT networks' {
        $result = Get-PhantomDiagnostics -PanelRoot $panelRoot -LocalRoot $localRoot -StateRoot $stateRoot
        $result.Network.Overlaps.Count | Should -Be 1
        $result.Network.Overlaps[0].Name | Should -Be 'VPN'
        $result.Network.ExistingNat[0].Name | Should -Be 'Existing'
    }

    It 'marks unavailable queries and inventories with unknown results' {
        Mock Get-NetTCPConnection -ModuleName Diagnostics { throw 'Query unavailable' }
        Mock Get-NetRoute -ModuleName Diagnostics { throw 'Query unavailable' }
        $result = Get-PhantomDiagnostics -PanelRoot $localRoot -LocalRoot $localRoot -StateRoot $stateRoot
        $result.Ports[0].Status | Should -Be 'Unavailable'
        $result.Network.Sources.Routes | Should -Be 'Unavailable'
        $result.Network.Sources.Nat | Should -Be 'Checked'
        $result.Composer.Status | Should -Be 'Unavailable'
    }
}
