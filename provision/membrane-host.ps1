# Dot-sourced by HyperV.psm1. Only operate on the installer-owned VM.
function Get-PhantomDiskPath($Directory,$Role,$Image) {
    if ($Image -and $Role -eq 'System') {return Join-Path $Directory 'Membrane.vhdx'}
    Join-Path $Directory "$Role.vhdx"
}

function Assert-PhantomMachine($VM,$Name) {
    $profile=Get-PhantomMemoryProfile $Name
    $firmware=Get-VMFirmware -VM $VM
    if ($firmware.SecureBoot -ne 'On' -or $firmware.SecureBootTemplate -ne 'MicrosoftUEFICertificateAuthority' -or
        $VM.MemoryStartup -ne $profile.Startup -or $VM.DynamicMemoryEnabled -ne $profile.Dynamic -or
        ($profile.Dynamic -and ($VM.MemoryMinimum -ne $profile.Minimum -or $VM.MemoryMaximum -ne $profile.Maximum)) -or
        $VM.ProcessorCount -ne 4 -or $VM.AutomaticStartAction -ne 'Nothing' -or $VM.AutomaticStopAction -ne 'ShutDown') {
        throw 'VM firmware, memory or lifecycle settings drifted.'
    }
}

function Set-PhantomMachine($VM,$Name) {
    $p=Get-PhantomMemoryProfile $Name
    Set-VM -VM $VM -ProcessorCount 4 -AutomaticStartAction Nothing -AutomaticStopAction ShutDown -AutomaticCheckpointsEnabled $false
    if ($p.Dynamic) {
        Set-VMMemory -VM $VM -DynamicMemoryEnabled $true -StartupBytes $p.Startup -MinimumBytes $p.Minimum -MaximumBytes $p.Maximum
    } else {
        Set-VMMemory -VM $VM -DynamicMemoryEnabled $false -StartupBytes $p.Startup
    }
}

function New-MembraneSystemDisk($StateRoot,$Image,$Path) {
    $m=Get-MembraneRelease $StateRoot $Image
    $temp="$Path.$([guid]::NewGuid()).vhdx"
    Expand-MembraneDisk "$StateRoot\image-$($Image.ManifestSha256)" $m $temp
    $disk=Get-VHD -Path $temp
    if ($disk.Attached -or $disk.VhdType -ne 'Dynamic' -or $disk.ParentPath -or $disk.Size -ne $m.virtualBytes) {throw 'Unexpected VHDX layout.'}
    Set-VHD -Path $temp -ResetDiskIdentifier -Force
    if ($disk.Size -lt 40GB) {Resize-VHD -Path $temp -SizeBytes 40GB}
    $clone=Get-VHD -Path $temp
    if (!$clone.DiskIdentifier -or $clone.DiskIdentifier -eq $disk.DiskIdentifier -or $clone.Size -ne 40GB) {throw 'VHDX clone failed.'}
    [IO.File]::Move($temp,$Path)
}

function Switch-MembraneDisk($StateRoot) {
    $path="$StateRoot\replacement.json"
    $r=Get-Content -Raw -LiteralPath $path | ConvertFrom-Json
    $node=Get-Content -Raw -LiteralPath "$StateRoot\node.json" | ConvertFrom-Json
    $plan=Get-Content -Raw -LiteralPath "$StateRoot\install.json" | ConvertFrom-Json
    if ($node.VmId -ne $r.VmId -or $node.Servers -ne $r.Servers -or $node.Directory -ne (Join-Path $plan.InstallRoot "HyperV\$script:Name") -or
        $r.VolumeUuid -notmatch '^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$') {throw 'Wrong VM, install root or game disk.'}
    $null=Get-MembraneRelease $StateRoot $r.Image
    if ($node.Image) {
        Assert-MembraneCheckpoint $node $r
        if (!$r.NewSystem -or $node.System -ne $r.NewSystem -or $node.Image.ManifestSha256 -ne $r.Image.ManifestSha256 -or $node.VolumeUuid -ne $r.VolumeUuid) {throw 'Replacement identity mismatch.'}
        Start-PhantomVM $StateRoot
        return
    }
    if ($node.System -ne $r.OldSystem) {throw 'Unrecognized old system disk.'}
    $vm=Get-VM -Id ([guid]$node.VmId)
    if ($vm.Name -ne $script:Name -or $vm.Generation -ne 2 -or $vm.State -ne 'Off' -or @(Get-VMSnapshot -VM $vm).Count) {throw 'Replacement requires the recorded VM off with no checkpoints.'}
    $net=Initialize-PhantomNetwork -StateRoot $StateRoot -CheckOnly
    if ($net.SwitchId -ne $node.SwitchId -or $net.Guest -ne $node.Guest -or $net.Gateway -ne $node.Gateway) {throw 'Unexpected network.'}
    $os=Get-VMHardDiskDrive -VM $vm -ControllerType SCSI -ControllerNumber 0 -ControllerLocation 0
    $data=Get-VMHardDiskDrive -VM $vm -ControllerType SCSI -ControllerNumber 0 -ControllerLocation 1
    $dir=$node.Directory
    $new=Get-PhantomDiskPath $dir System $r.Image
    if ($data.Path -ne "$dir\Servers.vhdx" -or $os.Path -notin "$dir\System.vhdx",$new -or @(Get-VMHardDiskDrive -VM $vm).Count -ne 2) {throw 'Unsafe disk attachment.'}
    Assert-PhantomDisk $dir Servers $r.Servers
    Assert-PhantomDisk $dir System $r.OldSystem
    Assert-PhantomResources $dir $r.MemoryProfile
    if (!$r.NewSystem) {
        $null=Get-PhantomVM $StateRoot
        if (Test-Path -LiteralPath $new) {throw 'Refusing to overwrite an unrecorded system disk.'}
        New-MembraneSystemDisk $StateRoot $r.Image $new
        $r.NewSystem=[string](Get-VHD -Path $new).DiskIdentifier
        Save-PhantomRecord $r $path
    }
    Assert-PhantomDisk $dir System $r.NewSystem $r.Image
    $node | Add-Member NoteProperty Image $r.Image -Force
    $node | Add-Member NoteProperty MemoryProfile $r.MemoryProfile -Force
    $node | Add-Member NoteProperty VolumeUuid $r.VolumeUuid -Force
    $node | Add-Member NoteProperty SeedDetached $false -Force
    $identity=Get-PhantomIdentityRoot $StateRoot $node
    $iso=Join-Path $identity cidata.iso
    if (!$r.Seed) {
        if (!(Test-Path -LiteralPath $identity)) {New-Item -ItemType Directory -Path $identity | Out-Null}
        New-PhantomSeed $identity $node $iso
        $r.Seed=(Get-FileHash -LiteralPath $iso).Hash
        $r.HostPin=(Get-FileHash -LiteralPath "$identity\known_hosts").Hash
        Save-PhantomRecord $r $path
    }
    if ((Get-FileHash -LiteralPath $iso).Hash -ne $r.Seed -or (Get-FileHash -LiteralPath "$identity\known_hosts").Hash -ne $r.HostPin) {throw 'Changed replacement seed or SSH identity.'}
    $dvd=@(Get-VMDvdDrive -VM $vm)
    if ($dvd.Count -ne 1 -or $dvd[0].Path -notin "$StateRoot\cidata.iso",$iso) {throw 'Unexpected DVD.'}
    if ($os.Path -ne $new) {Set-VMHardDiskDrive -VMHardDiskDrive $os -Path $new}
    if ($dvd[0].Path -ne $iso) {Set-VMDvdDrive -VMDvdDrive $dvd[0] -Path $iso}
    Set-PhantomMachine $vm $r.MemoryProfile
    $os=Get-VMHardDiskDrive -VM $vm -ControllerType SCSI -ControllerNumber 0 -ControllerLocation 0
    Set-VMFirmware -VM $vm -EnableSecureBoot On -SecureBootTemplate MicrosoftUEFICertificateAuthority -BootOrder $os
    $node.System=$r.NewSystem
    $node.Seed=$r.Seed
    $node.HostPin=$r.HostPin
    Save-PhantomRecord $node "$StateRoot\node.json"
    Start-PhantomVM $StateRoot
}

function Disconnect-MembraneSeed($StateRoot) {
    $path="$StateRoot\node.json"
    $node=Get-Content -LiteralPath $path -Raw | ConvertFrom-Json
    if (!$node.Image -or !$node.VolumeUuid) {throw 'Missing Membrane enrollment.'}
    if ($node.SeedDetached) {Start-PhantomVM $StateRoot; return}
    $vm=Get-PhantomVM $StateRoot
    if ($vm.State -eq 'Running') {Stop-PhantomVM $StateRoot}
    $vm=Get-PhantomVM $StateRoot
    if ($vm.State -ne 'Off') {throw 'Cannot remove enrollment media while running.'}
    $node | Add-Member NoteProperty Detaching $true -Force
    Save-PhantomRecord $node $path
    $dvd=@(Get-VMDvdDrive -VM $vm)
    if ($dvd.Count -eq 1) {Remove-VMDvdDrive -VMDvdDrive $dvd[0] -Confirm:$false}
    if (@(Get-VMDvdDrive -VM $vm).Count) {throw 'Could not retire the seed drive.'}
    $node.SeedDetached=$true
    $node.Detaching=$false
    Save-PhantomRecord $node $path
    Start-PhantomVM $StateRoot
}

function Optimize-PhantomDisks($StateRoot) {
    $vm=Get-PhantomVM $StateRoot
    if (!$vm -or $vm.State -ne 'Off' -or @(Get-VMSnapshot -VM $vm).Count) {throw 'Compaction requires the verified VM off without checkpoints.'}
    $drives=@(Get-VMHardDiskDrive -VM $vm)
    if ($drives.Count -ne 2) {throw 'Unexpected disk count.'}
    $backup=Join-Path $StateRoot "backups\compact-$([guid]::NewGuid())"
    New-Item -ItemType Directory -Path $backup -ErrorAction Stop | Out-Null
    foreach ($disk in $drives) {
        $vhd=Get-VHD -Path $disk.Path
        if ($vhd.Attached -or $vhd.ParentPath -or $vhd.VhdType -ne 'Dynamic') {throw 'Expected offline standalone dynamic disks.'}
        $copy=Join-Path $backup ([IO.Path]::GetFileName($disk.Path))
        [IO.File]::Copy($disk.Path,$copy)
        if ((Get-FileHash -LiteralPath $copy).Hash -ne (Get-FileHash -LiteralPath $disk.Path).Hash) {throw 'Disk backup verification failed.'}
    }
    Write-Output "Verified offline disk copies at $backup"
    foreach ($disk in $drives) {
        if ((Get-PhantomVM $StateRoot).State -ne 'Off' -or (Get-VHD -Path $disk.Path).Attached -or @(Get-VMSnapshot -VM $vm).Count) {throw 'VM changed before compaction.'}
        Optimize-VHD -Path $disk.Path -Mode Full
    }
    $null=Get-PhantomVM $StateRoot
}

function Remove-PreviousSystemDisk($StateRoot) {
    $vm=Get-PhantomVM $StateRoot
    $r=Get-Content -Raw -LiteralPath "$StateRoot\replacement.json" | ConvertFrom-Json
    $node=Get-Content -Raw -LiteralPath "$StateRoot\node.json" | ConvertFrom-Json
    Assert-MembraneCheckpoint $node $r
    if (!$node.Image -or !$node.VolumeUuid -or $node.VolumeUuid -ne $r.VolumeUuid -or @(Get-VMSnapshot -VM $vm).Count) {throw 'Unexpected replacement volume or checkpoints.'}
    if (!$r.Validated -or !$node.SeedDetached -or $node.System -ne $r.NewSystem -or $r.VmId -ne $vm.Id -or $node.Servers -ne $r.Servers) {throw 'Replacement has not passed validation.'}
    $old=Get-PhantomDiskPath $node.Directory System $null
    Assert-PhantomDisk $node.Directory System $r.OldSystem
    if ((Get-VHD -Path $old).Attached -or (Get-VM | Get-VMHardDiskDrive | Where-Object Path -eq $old)) {throw 'Old disk still referenced.'}
    Remove-Item -LiteralPath $old -Force
}
