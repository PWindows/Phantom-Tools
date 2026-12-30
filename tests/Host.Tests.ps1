BeforeAll {
    Import-Module "$PSScriptRoot\..\modules\HyperV.psm1" -Force
    Import-Module "$PSScriptRoot\..\modules\Networking.psm1" -Force
}
Describe 'Internal switch selection' {
    It 'ignores default and IPv6 routes' {
        Select-PhantomSubnet -Occupied '0.0.0.0/0','::/0','172.18.16.0/20' | Should -Be '192.168.247.0/28'
    }
    It 'handles an occupied host route and a covering VPN route' {
        Select-PhantomSubnet -Occupied '192.168.247.12/32' | Should -Be '192.168.246.0/28'
        Select-PhantomSubnet -Occupied '192.168.247.12/32','192.168.246.0/24' | Should -Be '192.168.245.0/28'
        Select-PhantomSubnet -Occupied '192.168.0.0/16' | Should -Be '172.31.247.0/28'
    }
    It 'keeps an existing prefix and refuses to renumber it' {
        Select-PhantomSubnet -Recorded '172.31.247.0/28' | Should -Be '172.31.247.0/28'
        { Select-PhantomSubnet -Recorded '192.168.247.0/28' -Occupied '192.168.247.0/29' } | Should -Throw
    }
    It 'stops when there is no safe prefix' {
        { Select-PhantomSubnet -Occupied '192.168.0.0/16','172.16.0.0/12','10.0.0.0/8' } | Should -Throw
    }
}
Describe 'VM state guardrails' {
    It 'leaves an absent VM alone and refuses to start one' {
        Get-PhantomVM -StateRoot $TestDrive | Should -BeNullOrEmpty
        Stop-PhantomVM -StateRoot $TestDrive | Should -BeNullOrEmpty
        { Start-PhantomVM -StateRoot $TestDrive } | Should -Throw
    }
    It 'persists repeated checkpoints and blocks an incomplete VM before invoking Hyper-V' {
        $path = Join-Path $TestDrive node.json
        Save-PhantomRecord @{Ready=$false; Directory='first'} $path
        Save-PhantomRecord @{Ready=$false; Directory='second'} $path
        (Get-Content $path -Raw | ConvertFrom-Json).Directory | Should -Be 'second'
        { Get-PhantomVM -StateRoot $TestDrive } | Should -Throw '*incomplete*'
        { Install-PhantomVM -StateRoot $TestDrive -InstallRoot $TestDrive } | Should -Throw '*recorded VM directory*'
    }
}
