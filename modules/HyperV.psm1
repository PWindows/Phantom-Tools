$ErrorActionPreference = 'Stop'
Import-Module "$PSScriptRoot\Networking.psm1"
. "$PSScriptRoot\..\provision\seed.ps1"
$script:Name = 'Phantom-Node-01'
Import-Module "$PSScriptRoot\Membrane.psm1"
. "$PSScriptRoot\..\provision\membrane-host.ps1"

function Enable-PhantomHyperV([string]$StateRoot) {
    $path = Join-Path $StateRoot hyperv.json
    $boot = (Get-CimInstance Win32_OperatingSystem).LastBootUpTime.ToUniversalTime().Ticks
    if (Test-Path -LiteralPath $path) {
        $old = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json
        if ($old.Reboot -and $old.Boot -eq $boot) { throw 'Restart Windows, then run Install-Phantom.ps1 -Resume.' }
    }
    $reboot = $false
    foreach ($feature in 'Microsoft-Hyper-V-All','Microsoft-Hyper-V-Management-PowerShell','Microsoft-Hyper-V-Management-Clients') {
        $status = Get-WindowsOptionalFeature -Online -FeatureName $feature
        if ($status.State -eq 'EnablePending') { $reboot = $true; break }
        if ($status.State -ne 'Enabled') {
            $result = Enable-WindowsOptionalFeature -Online -FeatureName $feature -All -NoRestart
            if ($result.RestartNeeded) { $reboot = $true; break }
        }
    }
    Save-PhantomRecord @{Boot=$boot;Reboot=$reboot} $path
    if ($reboot) { throw 'Restart Windows, then run Install-Phantom.ps1 -Resume.' }
    if ((Get-Service vmms).Status -ne 'Running') { throw 'Hyper-V VM management service is unavailable.' }
}

function Get-VerifiedFile($Uri,$Path,$Digest) {
    $ProgressPreference = 'SilentlyContinue'
    if ($Digest -notmatch '^[0-9a-f]{64}$') { throw 'Invalid SHA256 digest.' }
    if (!(Test-Path -LiteralPath $Path)) {
        $tmp = "$Path.$([guid]::NewGuid()).part"
        Invoke-WebRequest -UseBasicParsing -Uri $Uri -OutFile $tmp
        if ((Get-FileHash -LiteralPath $tmp).Hash -ne $Digest) { throw "Download hash mismatch: $Uri" }
        [IO.File]::Move($tmp,$Path)
    }
    if ((Get-FileHash -LiteralPath $Path).Hash -ne $Digest) { throw "Cached artifact mismatch: $Path" }
}

function New-PhantomSystemDisk($StateRoot,$Path) {
    $ProgressPreference = 'SilentlyContinue'
    $base = 'https://cloud-images.ubuntu.com/noble/current'
    $file = 'noble-server-cloudimg-amd64.img'
    $manifest = Join-Path $StateRoot artifacts-vm.json
    if (!(Test-Path -LiteralPath $manifest)) {
        $gpg = (Get-Command gpg.exe -CommandType Application -ErrorAction SilentlyContinue).Source
        if (!$gpg) { $gpg = "$env:ProgramFiles\Git\usr\bin\gpg.exe" }
        if (!(Test-Path -LiteralPath $gpg)) { throw 'Install GnuPG or Git for Windows for Ubuntu image verification.' }
        $fingerprint = 'D2EB44626FDDC30B513D5BB71A5D6C4C7DB87C81'
        $dir = Join-Path $StateRoot ("gpg-"+[guid]::NewGuid())
        New-Item -ItemType Directory -Path $dir | Out-Null
        Invoke-WebRequest -UseBasicParsing "https://keyserver.ubuntu.com/pks/lookup?op=get&search=0x$fingerprint" -OutFile "$dir\key.asc"
        foreach ($f in 'SHA256SUMS','SHA256SUMS.gpg') {
            Invoke-WebRequest -UseBasicParsing "$base/$f" -OutFile "$dir\$f"
        }
        & $gpg --no-options --batch --homedir $dir --import "$dir\key.asc"
        if ($LASTEXITCODE) { throw 'Ubuntu key import failed.' }
        $status = & $gpg --no-options --batch --homedir $dir --status-fd 1 --verify "$dir\SHA256SUMS.gpg" "$dir\SHA256SUMS"
        if ($LASTEXITCODE -or !($status -match "^\[GNUPG:\] VALIDSIG $fingerprint ")) { throw 'Invalid Ubuntu image manifest signature.' }
        $lines = @(Get-Content "$dir\SHA256SUMS" | Where-Object { $_ -match "^([a-f0-9]{64})\s+\*?$([regex]::Escape($file))$" })
        if ($lines.Count -ne 1) { throw 'Missing unique Ubuntu image checksum.' }
        $release = Invoke-RestMethod 'https://api.github.com/repos/fdcastel/qemu-img-windows-x64/releases/latest'
        $assets = @($release.assets | Where-Object name -like '*.zip')
        if ($assets.Count -ne 1 -or $assets[0].digest -notmatch '^sha256:[a-f0-9]{64}$' -or
            $assets[0].browser_download_url -notlike 'https://github.com/fdcastel/qemu-img-windows-x64/releases/download/*') {
            throw 'No unique qemu-img release with a GitHub SHA256 digest.'
        }
        $version = @{ Image=$lines[0].Substring(0,64); Qemu=$assets[0].digest.Substring(7); Url=$assets[0].browser_download_url; Tag=$release.tag_name }
        # Pin the version only after downloading from the moving current/ directory.
        Get-VerifiedFile "$base/$file" "$StateRoot\$($version.Image).img" $version.Image
        Save-PhantomRecord $version $manifest
    }
    $version = Get-Content -LiteralPath $manifest -Raw | ConvertFrom-Json
    $image = "$StateRoot\$($version.Image).img"
    Get-VerifiedFile "$base/$file" $image $version.Image
    $zip = "$StateRoot\$($version.Qemu).zip"
    Get-VerifiedFile $version.Url $zip $version.Qemu
    $tools = Join-Path $StateRoot ("qemu-"+[guid]::NewGuid())
    Expand-Archive -LiteralPath $zip -DestinationPath $tools
    $exe = @(Get-ChildItem -LiteralPath $tools -Recurse -File -Filter qemu-img.exe)
    if ($exe.Count -ne 1) { throw 'Invalid qemu-img package.' }
    $temp = "$Path.$([guid]::NewGuid()).vhdx"
    & $exe[0].FullName convert -f qcow2 -O vhdx -o subformat=dynamic $image $temp
    if ($LASTEXITCODE) { throw 'Ubuntu conversion failed.' }
    $temp = ConvertTo-PhantomDiskFile $temp
    Resize-VHD -Path $temp -SizeBytes 40GB
    [IO.File]::Move($temp,$Path)
}

function ConvertTo-PhantomDiskFile([string]$temp) {
    # Only used on the newly converted, temporary VHDX.
    # qemu can mark the NTFS file sparse. Hyper-V rejects this even for dynamic VHDX.
    if ([IO.File]::GetAttributes($temp) -band [IO.FileAttributes]::SparseFile) {
        $flat = Join-Path (Split-Path $temp) "$([guid]::NewGuid()).vhdx"
        $source = [IO.File]::OpenRead($temp)
        try {
            $dest = [IO.File]::Open($flat,'CreateNew','Write','None')
            try { $source.CopyTo($dest,1MB); $dest.Flush($true) } finally { $dest.Dispose() }
        } finally { $source.Dispose() }
        if ((Get-FileHash -LiteralPath $temp).Hash -ne (Get-FileHash -LiteralPath $flat).Hash) {
            throw 'System VHDX copy verification failed.'
        }
        [IO.File]::Delete($temp)
        $temp = $flat
    }
    if ([IO.File]::GetAttributes($temp) -band [IO.FileAttributes]'SparseFile,Compressed,Encrypted') {
        throw 'Choose an uncompressed, unencrypted local volume for Hyper-V.'
    }
    $temp
}

function Assert-PhantomResources($Directory,$MemoryProfile) {
    $profile=Get-PhantomMemoryProfile $MemoryProfile
    $free = (Get-CimInstance Win32_OperatingSystem).FreePhysicalMemory * 1KB
    if ($free -lt ($profile.Startup+2GB)) { throw "Free at least $(2+$profile.Startup/1GB) GiB RAM for startup and host headroom." }
    $drive = [IO.DriveInfo]::new([IO.Path]::GetPathRoot($Directory))
    if ($drive.AvailableFreeSpace -lt 20GB) { throw 'At least 20 GiB free space required. Monitor dynamic disk growth.' }
}

function Assert-PhantomDisk($Directory,$Role,$Id,$Image) {
    $file=Get-PhantomDiskPath $Directory $Role $Image
    $size = if ($Role -eq 'System') { 40GB } else { 128GB }
    $vhd = Get-VHD -Path $file
    if (!$Id -or "$($vhd.DiskIdentifier)" -ne $Id -or $vhd.ParentPath -or $vhd.Size -ne $size -or $vhd.VhdType -ne 'Dynamic' -or $vhd.Path -ne $file) {
        throw "Unrecognized $Role VHDX. Refusing to continue."
    }
}

function Get-PhantomVM([string]$StateRoot) {
    $path = Join-Path $StateRoot node.json
    if (!(Test-Path -LiteralPath $path)) { return }
    $node = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json
    if (!$node.Ready) { throw 'VM provisioning incomplete. Run Install-Phantom.ps1 -Resume.' }
    $vm = Get-VM -Id ([guid]$node.VmId)
    if ($vm.Name -ne $script:Name -or $vm.Generation -ne 2) { throw 'Unexpected VM identity.' }
    $drives = @(Get-VMHardDiskDrive -VM $vm)
    if ($drives.Count -ne 2) { throw 'Unexpected VM disk count.' }
    foreach ($lun in 0,1) {
        $role = @('System','Servers')[$lun]
        $disk = @($drives | Where-Object { $_.ControllerType -eq 'SCSI' -and $_.ControllerNumber -eq 0 -and $_.ControllerLocation -eq $lun })
        if ($disk.Count -ne 1 -or $disk[0].Path -ne (Get-PhantomDiskPath $node.Directory $role $node.Image)) { throw "Unsafe SCSI LUN $lun." }
        Assert-PhantomDisk $node.Directory $role $node.$role $node.Image
    }
    $adapters = @(Get-VMNetworkAdapter -VM $vm)
    if ($adapters.Count -ne 1 -or "$($adapters[0].SwitchId)" -ne $node.SwitchId) { throw 'Unexpected VM network adapter.' }
    $dvd = @(Get-VMDvdDrive -VM $vm)
    $identity=Get-PhantomIdentityRoot $StateRoot $node
    $iso = Join-Path $identity cidata.iso
    if ($node.Image -and ($node.SeedDetached -or ($node.Detaching -and !$dvd.Count -and $vm.State -eq 'Off'))) {
        if ($dvd.Count) {throw 'Seed drive must be removed after enrollment.'}
    } elseif ($dvd.Count -ne 1 -or $dvd[0].Path -ne $iso -or (Get-FileHash -LiteralPath $iso).Hash -ne $node.Seed) {
        throw 'Unexpected VM seed or DVD attachment.'
    }
    if ((Get-FileHash -LiteralPath "$identity\known_hosts").Hash -ne $node.HostPin) { throw 'Pinned SSH identity changed.' }
    Assert-PhantomMachine $vm $node.MemoryProfile
    $vm
}

function Start-PhantomVM([string]$StateRoot) {
    $vm = Get-PhantomVM $StateRoot
    if (!$vm) { throw 'Install the managed VM first.' }
    $node = Get-Content -LiteralPath "$StateRoot\node.json" -Raw | ConvertFrom-Json
    if ($node.Image -and $node.Detaching) {
        if ($vm.State -ne 'Off' -or $node.SeedDetached) {throw 'Inconsistent seed retirement state.'}
        Disconnect-MembraneSeed $StateRoot
        return
    }
    $network = Initialize-PhantomNetwork -StateRoot $StateRoot -CheckOnly
    if ($network.SwitchId -ne $node.SwitchId -or $network.Guest -ne $node.Guest) { throw 'Managed network changed.' }
    if ($vm.State -eq 'Running') { return }
    if ($vm.State -ne 'Off') { throw "Unsafe VM start state: $($vm.State)" }
    Assert-PhantomResources $node.Directory $node.MemoryProfile
    Start-VM -VM $vm | Out-Null
}

function Stop-PhantomVM([string]$StateRoot) {
    $vm = Get-PhantomVM $StateRoot
    if (!$vm -or $vm.State -eq 'Off') { return }
    if ($vm.State -ne 'Running') { throw "Unsafe VM shutdown state: $($vm.State)" }
    Stop-VM -VM $vm -Confirm:$false -ErrorAction Stop
    if ((Get-VM -Id $vm.Id).State -ne 'Off') { throw 'Graceful guest shutdown did not complete.' }
}

function Install-PhantomVM {
    param([Parameter(Mandatory)][string]$StateRoot,[Parameter(Mandatory)][string]$InstallRoot)
    $path = Join-Path $StateRoot node.json
    $dir = Join-Path $InstallRoot "HyperV\$script:Name"
    $node = if (Test-Path -LiteralPath $path) { Get-Content -LiteralPath $path -Raw | ConvertFrom-Json }
    if ($node -and $node.Directory -ne $dir) { throw 'Cannot change the recorded VM directory.' }
    $plan=if (Test-Path "$StateRoot\install.json") {Get-Content "$StateRoot\install.json" -Raw | ConvertFrom-Json}
    if ($node) {Assert-MembraneCheckpoint $node $plan}
    if ($plan.Image) {$null=Get-MembraneRelease $StateRoot $plan.Image}
    if ($node.Ready) { Start-PhantomVM $StateRoot; return }
    $existing = @(Get-VM | Where-Object Name -eq $script:Name)
    if ($existing.Count -or $node.VmId) {
        if ($existing.Count -ne 1 -or "$($existing[0].Id)" -ne $node.VmId -or $existing[0].State -ne 'Off') {
            throw 'Missing, unowned or running VM during provisioning.'
        }
    }
    Assert-PhantomResources $dir $plan.MemoryProfile
    if (!$node -and (Test-Path -LiteralPath $dir)) { throw "Unowned directory $dir" }
    $network = Initialize-PhantomNetwork -StateRoot $StateRoot
    if (!$node) {
        $node = [pscustomobject]@{
            Directory=$dir; Guest=$network.Guest; Gateway=$network.Gateway; SwitchId=$network.SwitchId
            Image=$plan.Image; MemoryProfile=$plan.MemoryProfile; SeedDetached=$false; VolumeUuid=$null
            VmId=''; System=''; Servers=''; DiskIdentifier='hyperv-scsi0-lun1'; Seed=''; HostPin=''; Ready=$false
        }
        New-Item -ItemType Directory -Path $dir | Out-Null
        Save-PhantomRecord $node $path
    }
    if ($node.SwitchId -ne $network.SwitchId -or $node.Guest -ne $network.Guest) { throw 'Network ownership changed.' }
    foreach ($role in 'System','Servers') {
        $file=Get-PhantomDiskPath $dir $role $node.Image
        if (!$node.$role) {
            if (Test-Path -LiteralPath $file) { throw "Unowned disk $file" }
            if ($role -eq 'System' -and $node.Image) { New-MembraneSystemDisk $StateRoot $node.Image $file }
            elseif ($role -eq 'System') { New-PhantomSystemDisk $StateRoot $file }
            else { New-VHD -Path $file -Dynamic -SizeBytes 128GB | Out-Null }
            $node.$role = [string](Get-VHD -Path $file).DiskIdentifier
            Save-PhantomRecord $node $path
        }
        Assert-PhantomDisk $dir $role $node.$role $node.Image
    }
    if (!$node.VmId) {
        $profile=Get-PhantomMemoryProfile $node.MemoryProfile
        $vm = New-VM -Name $script:Name -Generation 2 -MemoryStartupBytes $profile.Startup -NoVHD -SwitchName Phantom-Internal -Path $dir
        $node.VmId = [string]$vm.Id
        Save-PhantomRecord $node $path
    } else { $vm = $existing[0] }
    Set-PhantomMachine $vm $node.MemoryProfile
    foreach ($lun in 0,1) {
        $role = @('System','Servers')[$lun]
        $file=Get-PhantomDiskPath $dir $role $node.Image
        $drive = Get-VMHardDiskDrive -VM $vm -ControllerType SCSI -ControllerNumber 0 -ControllerLocation $lun
        if (!$drive) {
            Add-VMHardDiskDrive -VM $vm -ControllerType SCSI -ControllerNumber 0 -ControllerLocation $lun -Path $file
        } elseif ($drive.Path -ne $file) { throw "Occupied SCSI LUN $lun." }
    }
    $os = Get-VMHardDiskDrive -VM $vm -ControllerType SCSI -ControllerNumber 0 -ControllerLocation 0
    Set-VMFirmware -VM $vm -EnableSecureBoot On -SecureBootTemplate MicrosoftUEFICertificateAuthority -FirstBootDevice $os
    $identity=Get-PhantomIdentityRoot $StateRoot $node
    if (!(Test-Path -LiteralPath $identity)) {New-Item -ItemType Directory -Path $identity | Out-Null}
    $iso = Join-Path $identity cidata.iso
    if (!$node.Seed) {
        if (Test-Path -LiteralPath $iso) { throw 'Unowned CIDATA seed.' }
        New-PhantomSeed $identity $node $iso
        $node.Seed = (Get-FileHash -LiteralPath $iso).Hash
        $node.HostPin = (Get-FileHash -LiteralPath "$identity\known_hosts").Hash
        Save-PhantomRecord $node $path
    }
    if ((Get-FileHash -LiteralPath $iso).Hash -ne $node.Seed) { throw 'CIDATA changed.' }
    $dvd = @(Get-VMDvdDrive -VM $vm)
    if (!$dvd.Count) { Add-VMDvdDrive -VM $vm -ControllerNumber 0 -ControllerLocation 2 -Path $iso }
    elseif ($dvd.Count -ne 1 -or $dvd[0].Path -ne $iso) { throw 'Unexpected DVD attachment.' }
    $node.Ready = $true
    Save-PhantomRecord $node $path
    Start-PhantomVM $StateRoot
}

Export-ModuleMember -Function Enable-PhantomHyperV,Install-PhantomVM,Get-PhantomVM,Start-PhantomVM,Stop-PhantomVM,Switch-MembraneDisk,Disconnect-MembraneSeed,Optimize-PhantomDisks,Remove-PreviousSystemDisk
