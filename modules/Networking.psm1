$ErrorActionPreference = 'Stop'

function Get-IPv4Range([string]$Prefix) {
    if ($Prefix -notmatch '^([0-9.]+)/([0-9]{1,2})$' -or [int]$Matches[2] -gt 32) {
        throw "Invalid IPv4 prefix $Prefix"
    }
    $bytes = [ipaddress]::Parse($Matches[1]).GetAddressBytes()
    [array]::Reverse($bytes)
    $size = [math]::Pow(2, 32 - [int]$Matches[2])
    $first = [math]::Floor([BitConverter]::ToUInt32($bytes,0) / $size) * $size
    @($first, ($first + $size - 1))
}

function Select-PhantomSubnet {
    param([string[]]$Occupied, [string]$Recorded)
    $ranges = @(foreach ($item in $Occupied) {
        if ($item -and $item -ne '0.0.0.0/0' -and !$item.Contains(':')) {
            ,(Get-IPv4Range $item)
        }
    })
    $options = if ($Recorded) { $Recorded } else {
        foreach ($i in 247..200) { "192.168.$i.0/28" }
        foreach ($i in 31..16) { "172.$i.247.0/28" }
        '10.247.247.0/28'
    }
    :candidate foreach ($prefix in $options) {
        $range = Get-IPv4Range $prefix
        foreach ($used in $ranges) {
            if ($range[0] -le $used[1] -and $range[1] -ge $used[0]) { continue candidate }
        }
        return $prefix
    }
    throw 'No compatible /28 subnet. Check VPN, WSL, Docker and host routes. Recorded networks cannot be renumbered automatically.'
}

function Save-PhantomRecord($Record, [string]$Path) {
    $tmp = "$Path.$([guid]::NewGuid()).tmp"
    [IO.File]::WriteAllText($tmp, ($Record | ConvertTo-Json -Depth 8))
    if ([IO.File]::Exists($Path)) { [IO.File]::Replace($tmp,$Path,"$Path.bak") }
    else { [IO.File]::Move($tmp,$Path) }
}

function Get-PhantomNatKey($Nat) {
    # WinNAT on some Windows builds uses Name as the only CIM key.
    foreach ($key in 'NatID','InstanceID','Name') {
        if ($Nat.$key) { return [string]$Nat.$key }
    }
    throw 'Cannot identify WinNAT network.'
}

function Initialize-PhantomNetwork {
    param([string]$StateRoot, [switch]$CheckOnly)
    $path = Join-Path $StateRoot network.json
    $state = if (Test-Path -LiteralPath $path) { Get-Content -LiteralPath $path -Raw | ConvertFrom-Json }
    $switch = Get-VMSwitch | Where-Object Name -eq 'Phantom-Internal'
    if ($switch -or $state.SwitchId) {
        if (!$switch -or "$($switch.Id)" -ne $state.SwitchId -or $switch.SwitchType -ne 'Internal') {
            throw 'Missing or unowned Phantom-Internal switch.'
        }
    }
    $nats = @(Get-NetNat)
    if ($nats.Count) {
        if ($nats.Count -ne 1 -or !$state.NatId -or $nats[0].Name -ne 'Phantom-NAT' -or
            (Get-PhantomNatKey $nats[0]) -ne $state.NatId -or $nats[0].InternalIPInterfaceAddressPrefix -ne $state.Prefix) {
            throw "Incompatible WinNAT network(s): $($nats.Name -join ', '). Preserving existing networks."
        }
        if (Get-NetNatStaticMapping | Where-Object NatName -eq 'Phantom-NAT') { throw 'Unexpected NAT forwarding rules.' }
    } elseif ($state.NatId -or $CheckOnly) { throw 'Managed NAT is missing.' }

    $nic = if ($switch) { Get-NetAdapter | Where-Object Name -eq 'vEthernet (Phantom-Internal)' }
    $occupied = @(Get-NetRoute -AddressFamily IPv4 | Where-Object {
        $_.InterfaceIndex -ne $nic.ifIndex
    } | Select-Object -ExpandProperty DestinationPrefix)
    # Includes HNS networks for WSL and Windows containers, even when no route exists.
    if (Get-Command Get-HnsNetwork -ErrorAction SilentlyContinue) {
        foreach ($net in Get-HnsNetwork) {
            if ($net.Name -ne 'Phantom-Internal') { $occupied += @($net.Subnets.AddressPrefix) }
        }
    }
    if (Test-Path -LiteralPath '\\.\pipe\docker_engine') {
        $ids = & docker.exe --host npipe:////./pipe/docker_engine network ls -q
        if ($LASTEXITCODE) { throw 'Could not inspect local Docker networks.' }
        foreach ($id in $ids) {
            $json = & docker.exe --host npipe:////./pipe/docker_engine network inspect $id
            if ($LASTEXITCODE) { throw 'Could not inspect local Docker subnet.' }
            $occupied += @(($json | Out-String | ConvertFrom-Json).IPAM.Config.Subnet)
        }
    }
    $prefix = Select-PhantomSubnet -Occupied $occupied -Recorded $state.Prefix
    if (!$state) {
        $base = $prefix -replace '0/28$',''
        $state = [pscustomobject]@{ Prefix=$prefix; Gateway=$base+'1'; Guest=$base+'2'; SwitchId=''; NatId=''; AddressSet=$false }
        Save-PhantomRecord $state $path
    }
    if (!$switch) {
        $switch = New-VMSwitch -Name Phantom-Internal -SwitchType Internal
        $state.SwitchId = "$($switch.Id)"
        Save-PhantomRecord $state $path
        for ($i=0; $i -lt 15 -and !$nic; $i++) {
            Start-Sleep 1
            $nic = Get-NetAdapter | Where-Object Name -eq 'vEthernet (Phantom-Internal)'
        }
    }
    if (!$nic -or $nic.InterfaceDescription -notlike '*Hyper-V*') { throw 'Cannot identify internal virtual adapter.' }
    $ip = @(Get-NetIPAddress -AddressFamily IPv4 | Where-Object {
        $_.InterfaceIndex -eq $nic.ifIndex -and $_.IPAddress -notlike '169.254.*'
    })
    if ($ip.Count -or $state.AddressSet -or $CheckOnly) {
        if (!$state.AddressSet -or $ip.Count -ne 1 -or $ip[0].IPAddress -ne $state.Gateway -or $ip[0].PrefixLength -ne 28) {
            throw 'Unexpected internal switch IPv4 configuration.'
        }
    } else {
        New-NetIPAddress -InterfaceIndex $nic.ifIndex -IPAddress $state.Gateway -PrefixLength 28 | Out-Null
        $state.AddressSet = $true
        Save-PhantomRecord $state $path
    }
    if (!$nats.Count) {
        $nat = New-NetNat -Name Phantom-NAT -InternalIPInterfaceAddressPrefix $prefix
        $state.NatId = Get-PhantomNatKey $nat
        Save-PhantomRecord $state $path
    }
    $state
}

Export-ModuleMember -Function Initialize-PhantomNetwork,Save-PhantomRecord,Select-PhantomSubnet
