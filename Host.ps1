param([Parameter(Mandatory)][ValidateSet('Enable','Provision','Start','Stop','Firewall','Verify','Replace','DetachSeed','Compact','Retire')][string]$Action)
$ErrorActionPreference='Stop'
$state = "$env:ProgramData\Phantom-Tools"
Import-Module "$PSScriptRoot\modules\Common.psm1"
Initialize-PhantomState $state
if (!(Test-PhantomAdmin)) { throw 'Host operations require elevation.' }
try {
    Import-Module "$PSScriptRoot\modules\HyperV.psm1"
    $plan=Get-PhantomLayout $state
    switch ($Action) {
        Replace { Switch-MembraneDisk $state }
        DetachSeed { Disconnect-MembraneSeed $state }
        Compact { Optimize-PhantomDisks $state }
        Retire { Remove-PreviousSystemDisk $state }
        Enable { Enable-PhantomHyperV -StateRoot $state }
        Provision { Install-PhantomVM -StateRoot $state -InstallRoot $plan.InstallRoot }
        Verify { $null=Get-PhantomVM -StateRoot $state }
        Start { Start-PhantomVM -StateRoot $state }
        Stop {
            $vm=Get-PhantomVM -StateRoot $state
            if ($vm -and $vm.State -eq 'Running') {
                Import-Module "$PSScriptRoot\modules\Wings.psm1"
                Stop-PhantomGames $state
            }
            Stop-PhantomVM -StateRoot $state
        }
        Firewall {
            $null=Get-PhantomVM -StateRoot $state
            $node=Read-PhantomJson "$state\node.json"
            $name="Phantom-Remote-$($node.VmId)"
            $rule=Get-NetFirewallRule -Name $name -ErrorAction SilentlyContinue
            if ($rule) {
                $addr=$rule | Get-NetFirewallAddressFilter
                $port=$rule | Get-NetFirewallPortFilter
                if ($addr.LocalAddress -ne $node.Gateway -or $addr.RemoteAddress -ne $node.Guest -or
                    $port.LocalPort -ne '18080' -or $port.Protocol -ne 'TCP' -or $rule.Action -ne 'Allow' -or
                    $rule.Direction -ne 'Inbound' -or $rule.Enabled -ne 'True') { throw 'Firewall rule differs from the expected scope.' }
            } else {
                New-NetFirewallRule -Name $name -DisplayName $name -Action Allow -Direction Inbound -Protocol TCP -LocalPort 18080 -LocalAddress $node.Gateway -RemoteAddress $node.Guest -InterfaceAlias 'vEthernet (Phantom-Internal)' | Out-Null
            }
        }
    }
} catch { [IO.File]::WriteAllText("$state\logs\host.log","$(Get-Date -Format o) $Action failed. $($_.Exception.Message)"); exit 1 }
