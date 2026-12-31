# Dot sourced by HyperV.psm1. Seed and key material stay inside the protected state directory.
function New-PhantomKey([string]$Path) {
    if (!(Test-Path -LiteralPath $Path)) {
        if (Test-Path -LiteralPath "$Path.pub") { throw "Missing matching private key for $Path.pub" }
        $exe = (Get-Command ssh-keygen.exe -CommandType Application).Source
        $argsText = '-q -t ed25519 -C phantom -N "" -f "' + $Path + '"'
        $p = Start-Process -FilePath $exe -ArgumentList $argsText -WindowStyle Hidden -Wait -PassThru
        if ($p.ExitCode) { throw 'SSH key generation failed.' }
    }
    $public = [IO.File]::ReadAllText("$Path.pub").Trim()
    $check = & ssh-keygen.exe -y -P 'unused' -f $Path
    if ($LASTEXITCODE -or !$check -or !$public.StartsWith([string]$check)) { throw 'SSH key pair mismatch.' }
    $public
}

function New-PhantomSeed($StateRoot,$Node,$Iso) {
    $client = New-PhantomKey (Join-Path $StateRoot id_ed25519)
    $key = Join-Path $StateRoot guest_ed25519
    $hostPublic = New-PhantomKey $key
    $pin = "$($Node.Guest) $hostPublic"
    $hostsFile = Join-Path $StateRoot known_hosts
    if ((Test-Path -LiteralPath $hostsFile) -and [IO.File]::ReadAllText($hostsFile).Trim() -ne $pin) {
        throw 'Refusing to replace the pinned guest SSH identity.'
    }
    [IO.File]::WriteAllLines($hostsFile,[string[]]@($pin))
    $dir = Join-Path $StateRoot ("seed-" + [guid]::NewGuid())
    New-Item -ItemType Directory -Path $dir | Out-Null
    $private = ([IO.File]::ReadAllLines($key) | ForEach-Object { "    $_" }) -join [char]10
    $user = @"
#cloud-config
disable_root: true
ssh_pwauth: false
ssh_authorized_keys:
  - $client
ssh_deletekeys: true

ssh_keys:
  ed25519_private: |
$private
  ed25519_public: $hostPublic
bootcmd:
  - [sh, -c, 'iptables -C INPUT -p tcp --dport 22 ! -s $($Node.Gateway) -j DROP || iptables -I INPUT -p tcp --dport 22 ! -s $($Node.Gateway) -j DROP']
  - [sh, -c, 'ip6tables -C INPUT -p tcp --dport 22 -j DROP || ip6tables -I INPUT -p tcp --dport 22 -j DROP']
"@
    $hostname='phantom-node-01'
    if ($Node.Image) {
        $hostname='phantom-'+([guid]$Node.VmId).ToString('N').Substring(0,12)
        $account=@"
users:
  - name: phantom
    lock_passwd: true
    shell: /bin/bash
    ssh_authorized_keys:
      - $client
"@
        $user=$user -replace '(?m)^ssh_authorized_keys:\r?\n  - [^\r\n]+',$account
    }
    $network = @"
version: 2
ethernets:
  primary:
    match:
      driver: hv_netvsc
    dhcp4: false
    dhcp6: false
    accept-ra: false
    link-local: []
    addresses: [$($Node.Guest)/28]
    routes:
      - to: default
        via: $($Node.Gateway)
    nameservers:
      addresses: [1.1.1.1, 9.9.9.9]
"@
    [IO.File]::WriteAllText("$dir\user-data", $user.Replace([string][char]13,'') + [char]10)
    [IO.File]::WriteAllText("$dir\network-config", $network.Replace([string][char]13,'') + [char]10)
    [IO.File]::WriteAllLines("$dir\meta-data", [string[]]@("instance-id: $($Node.VmId)","local-hostname: $hostname"))
    if (!('PhantomIsoWriter' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.IO;
using System.Runtime.InteropServices.ComTypes;
public static class PhantomIsoWriter {
    public static void Write(object stream, string path, long count) {
        IStream source = (IStream)stream;
        var buffer = new byte[2048];
        using (var file = new FileStream(path, FileMode.CreateNew)) {
            for (long i=0; i<count; i++) {
                source.Read(buffer, buffer.Length, IntPtr.Zero);
                file.Write(buffer,0,buffer.Length);
            }
        }
    }
}
'@
    }
    $image = New-Object -ComObject IMAPI2FS.MsftFileSystemImage
    $image.FileSystemsToCreate = 3 # ISO9660 and Joliet for lower-case filenames
    $image.VolumeName = 'CIDATA'
    $image.Root.AddTree($dir,$false)
    $result = $image.CreateResultImage()
    [PhantomIsoWriter]::Write($result.ImageStream,$Iso,$result.TotalBlocks)
    & icacls.exe $Iso /grant "NT VIRTUAL MACHINE\$($Node.VmId):(R)" | Out-Null
    if ($LASTEXITCODE) { throw 'Cannot grant VM read access to seed.' }
}
