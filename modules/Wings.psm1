Import-Module (Join-Path $PSScriptRoot 'Common.psm1')
$ErrorActionPreference = 'Stop'
Import-Module "$PSScriptRoot\Membrane.psm1"

# ProcessStartInfo.Arguments on .NET Framework requires Windows argv quoting.
function ConvertTo-WingsArgument([string]$Value) {
    '"' + (($Value -replace '(\\*)"', '$1$1\"') -replace '(\\+)$', '$1$1') + '"'
}

function Invoke-PhantomHost {
    param([ValidateSet('Enable','Provision','Start','Stop','Firewall','Verify','Replace','DetachSeed','Compact','Retire')][string]$Action,[string]$StateRoot)
    if ([IO.Path]::GetFullPath($StateRoot).TrimEnd('\') -ne "$env:ProgramData\Phantom-Tools") {
        throw 'Host.ps1 requires the protected ProgramData state root.'
    }
    $script = Join-Path (Split-Path $PSScriptRoot) 'Host.ps1'
    $exe = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"
    $options = @{
        FilePath = $exe
        ArgumentList = "-NoProfile -NonInteractive -File $(ConvertTo-WingsArgument $script) -Action $Action"
        WindowStyle = 'Hidden'
        Wait = $true
        PassThru = $true
    }
    if (!(Test-PhantomAdmin)) { $options.Verb = 'RunAs' }
    $process = Start-Process @options
    if ($process.ExitCode) {
        $log = Join-Path $StateRoot 'logs\host.log'
        $detail = if (Test-Path -LiteralPath $log) { Get-Content -LiteralPath $log -Tail 1 }
        throw "Hyper-V $Action failed (exit $($process.ExitCode)). $detail"
    }
}

function Get-WingsConnection([string]$StateRoot) {
    $node = Read-PhantomJson (Join-Path $StateRoot 'node.json')
    if (!$node.Ready -or !$node.VmId -or $node.DiskIdentifier -ne 'hyperv-scsi0-lun1') {
        throw 'Guest identity has not been provisioned.'
    }
    foreach ($ip in @($node.Guest,$node.Gateway)) {
        if (([ipaddress]$ip).AddressFamily -ne 'InterNetwork' -or ([ipaddress]$ip).ToString() -cne $ip) {
            throw 'Invalid recorded IPv4 address.'
        }
    }
    $StateRoot=Get-PhantomIdentityRoot $StateRoot $node
    $pin = (Join-Path $StateRoot 'known_hosts').Replace('\','/')
    $identity = Join-Path $StateRoot 'id_ed25519'
    $hostPublic = [IO.File]::ReadAllText((Join-Path $StateRoot 'guest_ed25519.pub')).Trim()
    if ((Get-FileHash -LiteralPath $pin).Hash -ne $node.HostPin) { throw 'Recorded guest host-key pin changed.' }
    if ([IO.File]::ReadAllText($pin).Trim() -cne "$($node.Guest) $hostPublic" -or !(Test-Path -LiteralPath $identity -PathType Leaf)) {
        throw 'SSH pinned host identity or client key is missing or inconsistent.'
    }
    [pscustomobject]@{
        Node = $node
        Target = if ($node.Image) {"phantom@$($node.Guest)"} else {"ubuntu@$($node.Guest)"}
        Options = @('-F','NUL','-i',$identity,'-o','IdentitiesOnly=yes','-o','BatchMode=yes',
                    '-o','StrictHostKeyChecking=yes','-o','GlobalKnownHostsFile=NUL',
                    '-o',('UserKnownHostsFile="' + $pin + '"'),'-o','HostKeyAlgorithms=ssh-ed25519',
                    '-o','ConnectTimeout=5','-o','ServerAliveInterval=10','-o','ServerAliveCountMax=3')
    }
}

function Invoke-WingsNative {
    param([string]$Tool,[string[]]$Arguments,[string]$Payload,[int]$Timeout=60,[string]$Directory)
    $info = New-Object Diagnostics.ProcessStartInfo
    $info.FileName = (Get-Command "$Tool.exe" -CommandType Application | Select-Object -First 1).Source
    $info.Arguments = ($Arguments | ForEach-Object { ConvertTo-WingsArgument $_ }) -join ' '
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true
    $info.RedirectStandardInput = $true
    $info.RedirectStandardOutput = $true
    $info.RedirectStandardError = $true
    if ($Directory) { $info.WorkingDirectory = $Directory }
    $process = [Diagnostics.Process]::Start($info)
    try {
        $outputTask = $process.StandardOutput.ReadToEndAsync()
        $errorTask = $process.StandardError.ReadToEndAsync()
        if ($Payload) {
            $bytes = [Text.Encoding]::UTF8.GetBytes($Payload)
            $process.StandardInput.BaseStream.Write($bytes,0,$bytes.Length)
        }
        $process.StandardInput.Close()
        if (!$process.WaitForExit($Timeout * 1000)) { $process.Kill(); throw "$Tool timed out." }
        $result = [pscustomobject]@{Code=$process.ExitCode; Text=$outputTask.Result.Trim(); Error=$errorTask.Result.Trim()}
        return $result
    } finally { $process.Dispose() }
}

function Invoke-WingsSSH($Connection,[string]$Command,[string]$Payload,[int]$Timeout=60) {
    Invoke-WingsNative -Tool ssh -Arguments ($Connection.Options + @('-T',$Connection.Target,$Command)) -Payload $Payload -Timeout $Timeout
}

function Assert-WingsCommand($Result,[string]$Operation) {
    if ($Result.Code) {
        throw "$Operation failed (exit $($Result.Code)). $($Result.Error)"
    }
}

function Wait-PhantomSSH([string]$StateRoot) {
    $connection = Get-WingsConnection $StateRoot
    $deadline = [DateTime]::UtcNow.AddMinutes(5)
    do {
        $result = Invoke-WingsSSH $connection 'true'
        if (!$result.Code) { return }
        if ($result.Error -match 'HOST IDENTIFICATION HAS CHANGED|Host key verification failed') { throw 'Guest SSH identity verification failed.' }
        Start-Sleep -Seconds 3
    } while ([DateTime]::UtcNow -lt $deadline)
    throw "Pinned SSH connection was unavailable. $($result.Error)"
}

function Wait-PhantomCloudInit($connection) {
    $ready = Invoke-WingsSSH $connection 'sudo -n cloud-init status --wait --format json' -Timeout 900
    if ($ready.Code -eq 2) {
        # The original NoCloud seed supplied a valid pinned host key alongside an
        # empty ssh_genkeytypes list. Noble reports this one schema warning.
        $info = $ready.Text | ConvertFrom-Json
        $warnings = @($info.recoverable_errors.WARNING)
        if ($info.status -ne 'done' -or $info.datasource -ne 'nocloud' -or $info.errors.Count -or
            @($info.recoverable_errors.PSObject.Properties).Count -ne 1 -or $warnings.Count -ne 1 -or
            $warnings[0] -notlike 'cloud-config failed schema validation!*') {
            throw 'Unexpected cloud-init warnings. Inspect cloud-init status --long.'
        }
        # Validate a private temporary copy without that one obsolete setting.
        # SSH has already verified the actual host key against the local pin.
        $check = Invoke-WingsSSH $connection 'sudo -n bash -ec ''umask 077; tmp=$(mktemp); trap "rm -f -- $tmp" EXIT; src=/var/lib/cloud/instance/cloud-config.txt; grep -Fxq "ssh_genkeytypes: []" "$src"; sed "/^ssh_genkeytypes: \[\]$/d" "$src" > "$tmp"; cloud-init schema --config-file "$tmp" >/dev/null 2>&1'''
        if ($check.Code) { throw 'Unrecognized cloud-init schema failure. Inspect the guest before retrying.' }
        Write-Warning 'Verified the legacy seed with its obsolete empty SSH key list omitted.'
    } else {
        Assert-WingsCommand $ready 'Guest cloud-init'
    }
}

function Install-PhantomGuest([string]$StateRoot) {
    Invoke-PhantomHost Verify $StateRoot
    Wait-PhantomSSH $StateRoot
    $connection = Get-WingsConnection $StateRoot
    $node=$connection.Node
    if ($node.Image) {
        $manifest=Get-MembraneRelease $StateRoot $node.Image
        $profile=Get-PhantomMemoryProfile $node.MemoryProfile
        if (!$node.SeedDetached) {Wait-PhantomCloudInit $connection}
        if ($node.VolumeUuid -and $node.VolumeUuid -cnotmatch '^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$') {throw 'Invalid saved volume UUID.'}
        $cmd="sudo -n bash /usr/local/lib/phantom-tools/guest/activate.sh $($node.Gateway) $($node.Guest) hyperv-scsi0-lun1 $($manifest.version) $($profile.GameMiB) $($manifest.wingsSha256) $($node.VolumeUuid)"
        $setup=Invoke-WingsSSH $connection $cmd -Timeout 900
        Assert-WingsCommand $setup 'Membrane activation'
        $uuid=Invoke-WingsSSH $connection 'sudo -n cat /etc/phantom-tools/volume-uuid'
        Assert-WingsCommand $uuid 'Read volume identity'
        if ($uuid.Text -cnotmatch '^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$' -or ($node.VolumeUuid -and $node.VolumeUuid -ne $uuid.Text)) {throw 'Wrong game volume.'}
        if (!$node.SeedDetached) {
            $node | Add-Member NoteProperty VolumeUuid $uuid.Text -Force
            Write-PhantomJson "$StateRoot\node.json" $node
            $prepare=Invoke-WingsSSH $connection 'sudo -n bash -ec ''test -s /etc/netplan/50-cloud-init.yaml; test -z "$(docker ps -q)"; touch /etc/cloud/cloud-init.disabled; sync'''
            Assert-WingsCommand $prepare 'Seed retirement preflight'
            Invoke-PhantomHost DetachSeed $StateRoot
            Wait-PhantomSSH $StateRoot
            $connection=Get-WingsConnection $StateRoot
        }
        $deadline=[datetime]::UtcNow.AddMinutes(2)
        do {
            $check=Invoke-WingsSSH $connection 'sudo -n python3 -IB /usr/local/lib/phantom-tools/guest/membrane.py check && systemctl is-active --quiet docker'
            if (!$check.Code) {break}
            Start-Sleep -Seconds 3
        } while ([datetime]::UtcNow -lt $deadline)
        Assert-WingsCommand $check 'Seedless boot and runtime check'
        return
    }
    Wait-PhantomCloudInit $connection
    $temp = Invoke-WingsSSH $connection 'mktemp -d /tmp/phantom-guest.XXXXXXXX'
    Assert-WingsCommand $temp 'Create guest staging directory'
    if ($temp.Text -cnotmatch '^/tmp/phantom-guest\.[A-Za-z0-9]{8}$') { throw 'Unexpected guest staging path.' }
    $staged = $temp.Text
    try {
        $dir = Join-Path (Split-Path $PSScriptRoot) provision
        $copy = Invoke-WingsNative -Tool scp -Directory $dir -Arguments ($connection.Options + @('-r','guest',"$($connection.Target):$staged/"))
        Assert-WingsCommand $copy 'Copy guest bootstrap'
        $cmd = "sudo -n bash $staged/guest/bootstrap.sh $($connection.Node.Gateway) $($connection.Node.Guest) hyperv-scsi0-lun1"
        $setup = Invoke-WingsSSH $connection $cmd -Timeout 3600
        Assert-WingsCommand $setup 'Guest provisioning'
    } finally {
        $null = Invoke-WingsSSH $connection "rm -rf -- $staged"
    }
}

function Stop-PhantomGames([string]$StateRoot) {
    $connection = Get-WingsConnection $StateRoot
    $result = Invoke-WingsSSH $connection 'sudo -n /usr/local/sbin/phantom-drain' -Timeout 240
    Assert-WingsCommand $result 'Graceful game drain'
}

function Get-WingsStatus([string]$StateRoot) {
    if (!(Test-Path -LiteralPath (Join-Path $StateRoot node.json))) { return 'VM not provisioned' }
    try { $connection = Get-WingsConnection $StateRoot }
    catch { return 'Guest identity incomplete or inconsistent. Check install and host logs.' }
    $result = Invoke-WingsSSH $connection 'systemctl is-active wings'
    if ($result.Code -eq 255) { return "Guest SSH unavailable: $($result.Error)" }
    if (!(Test-PhantomPanel)) { return "Guest online. Wings $($result.Text). Waiting for Panel" }
    if (!$result.Code) { return 'Guest online. Wings active' }
    return "Guest online. Wings $($result.Text)"
}

function Send-PhantomConfig([string]$StateRoot,[guid]$Uuid,[string]$ConfigJson) {
    $connection = Get-WingsConnection $StateRoot
    if (!$ConfigJson -or ($ConfigJson | ConvertFrom-Json).uuid -ne $Uuid.ToString()) { throw 'Node configuration identity mismatch.' }
    $result = Invoke-WingsSSH $connection "sudo -n /usr/local/sbin/phantom-import-config $Uuid" -Payload $ConfigJson
    if ($result.Code) { throw "Guest node configuration import failed (exit $($result.Code))." }
}

Export-ModuleMember -Function Invoke-PhantomHost,Install-PhantomGuest,Stop-PhantomGames,Get-WingsStatus,Wait-PhantomSSH,Send-PhantomConfig,Get-WingsConnection,Invoke-WingsSSH
