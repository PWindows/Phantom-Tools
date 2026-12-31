$ErrorActionPreference='Stop'

function Assert-MembraneHash([string]$Path,[string]$Digest) {
    $file=Get-Item -LiteralPath $Path -Force
    if ($file.PSIsContainer -or ($file.Attributes -band [IO.FileAttributes]::ReparsePoint) -or
        $Digest -notmatch '^[0-9a-f]{64}$' -or (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash -ne $Digest) {
        throw "Membrane digest or file type mismatch for $($file.Name)."
    }
}

function Assert-MembraneSignature([string]$Directory,[string]$Signer) {
    if ($Signer -notmatch '^[a-f0-9]{40}$') {throw 'A full trusted GPG fingerprint is required.'}
    $gpg=(Get-Command gpg.exe -CommandType Application | Select-Object -First 1).Source
    # Windows PowerShell 5 treats GPG's normal stderr diagnostics as errors.
    $previous=$ErrorActionPreference
    try {
        $ErrorActionPreference='Continue'
        $status=& $gpg --no-options --batch --no-auto-key-retrieve --status-fd 1 --verify "$Directory\manifest.json.asc" "$Directory\manifest.json" 2>$null
        $code=$LASTEXITCODE
    } finally { $ErrorActionPreference=$previous }
    $valid=@($status | Where-Object {$_ -cmatch '^\[GNUPG:\] VALIDSIG '})
    if ($code -or $valid.Count -ne 1 -or $status -match '^\[GNUPG:\] (BADSIG|ERRSIG|REVKEYSIG|EXPKEYSIG|EXPSIG|KEYREVOKED) ') {
        throw 'Missing, invalid, revoked or expired Membrane signature.'
    }
    Assert-MembraneSigner $valid[0] $Signer
}

function Assert-MembraneSigner([string]$ValidSig,[string]$Signer) {
    $fields=$ValidSig -split ' '
    if (($fields[2] -ne $Signer -and $fields[-1] -ne $Signer) -or $fields[9] -notin '8','9','10') {
        throw 'Unexpected Membrane signer or signature algorithm.'
    }
}

function Assert-MembraneCheckpoint($Node,$Record) {
    if (!$Node.Image -and !$Record.Image) {return}
    if (!$Node.Image -or !$Record.Image) {throw 'Image checkpoint mismatch: missing selection.'}
    foreach ($field in 'ManifestSha256','SignerFingerprint','Version','GuestApi','WingsSha256') {
        if (!$Node.Image.$field -or $Node.Image.$field -ne $Record.Image.$field) {throw "Image checkpoint mismatch: $field"}
    }
    if ($Node.MemoryProfile -notin 'Static','Dynamic' -or $Node.MemoryProfile -ne $Record.MemoryProfile) {throw 'Memory profile checkpoint mismatch.'}
}

function Read-MembraneRelease {
    param([string]$Directory,[string]$ManifestSha256,[string]$SignerFingerprint)
    if (!$Directory -or (Get-Item -LiteralPath $Directory -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) {throw 'Invalid release directory.'}
    $path=Join-Path $Directory 'manifest.json'
    Assert-MembraneHash $path $ManifestSha256
    Assert-MembraneSignature $Directory $SignerFingerprint
    $m=[IO.File]::ReadAllText($path) | ConvertFrom-Json
    if ($m.schema -ne 1 -or $m.guestApi -ne 1 -or $m.distro -cne 'debian' -or $m.codename -cne 'trixie' -or
        $m.supportedTools.guestApi -ne 1 -or $m.supportedTools.repository -cne 'PWindows/Phantom-Tools' -or
        $m.arch -cne 'amd64' -or $m.version -cnotmatch '^[0-9]+\.[0-9]+\.[0-9]+$' -or
        $m.secureBootTemplate -cne 'MicrosoftUEFICertificateAuthority' -or
        [long]$m.virtualBytes -lt 3GB -or [long]$m.virtualBytes -gt 40GB -or
        [long]$m.vhdxBytes -lt 1MB -or [long]$m.vhdxBytes -gt 41GB) {throw 'Unsupported Membrane manifest, guest API or disk geometry.'}
    foreach ($field in 'vhdxSha256','archiveSha256','packagesSha256','wingsSha256') {
        if ($m.$field -notmatch '^[0-9a-f]{64}$') {throw "Invalid $field in signed manifest."}
    }
    Assert-MembraneHash "$Directory\packages.txt" $m.packagesSha256
    Assert-MembraneHash "$Directory\membrane.vhdx.gz" $m.archiveSha256
    $m
}

function Expand-MembraneDisk($Directory,$Manifest,[string]$Path) {
    if (Test-Path -LiteralPath $Path) { throw 'Refusing to overwrite an existing disk.' }
    $temp="$Path.$([guid]::NewGuid()).part"
    try {
        $source=[IO.File]::OpenRead("$Directory\membrane.vhdx.gz")
        try {
            $gzip=[IO.Compression.GZipStream]::new($source,[IO.Compression.CompressionMode]::Decompress)
            try {
                $dest=[IO.File]::Open($temp,'CreateNew','Write','None')
                try {
                    $buffer=New-Object byte[] 1048576
                    while (($count=$gzip.Read($buffer,0,$buffer.Length)) -gt 0) {
                        if ($dest.Position+$count -gt [long]$Manifest.vhdxBytes) {throw 'Expanded disk exceeds signed length.'}
                        $dest.Write($buffer,0,$count)
                    }
                    if ($dest.Position -ne [long]$Manifest.vhdxBytes) {throw 'Expanded disk length mismatch.'}
                    $dest.Flush($true)
                } finally {$dest.Dispose()}
            } finally {$gzip.Dispose()}
        } finally {$source.Dispose()}
        Assert-MembraneHash $temp $Manifest.vhdxSha256
        if ([IO.File]::GetAttributes($temp) -band [IO.FileAttributes]'SparseFile,Compressed,Encrypted') {throw 'Hyper-V requires an ordinary disk file.'}
        [IO.File]::Move($temp,$Path)
    } finally {if ([IO.File]::Exists($temp)) {[IO.File]::Delete($temp)}}
}

function Save-MembraneRelease {
    param([string]$StateRoot,[string]$ImageDirectory,[string]$ManifestSha256,[string]$SignerFingerprint)
    if ($ManifestSha256 -notmatch '^[a-f0-9]{64}$' -or $SignerFingerprint -notmatch '^[a-f0-9]{40}$') {throw 'Provide the approved manifest digest and signer fingerprint.'}
    $dir=Join-Path $StateRoot "image-$ManifestSha256"
    if (!(Test-Path -LiteralPath $dir)) {
        $tmp="$dir.$([guid]::NewGuid())"
        New-Item -ItemType Directory -Path $tmp | Out-Null
        foreach ($f in 'manifest.json','manifest.json.asc','packages.txt','membrane.vhdx.gz') {
            [IO.File]::Copy((Join-Path $ImageDirectory $f),(Join-Path $tmp $f))
        }
        $null=Read-MembraneRelease $tmp $ManifestSha256 $SignerFingerprint
        [IO.Directory]::Move($tmp,$dir)
    }
    $m=Read-MembraneRelease $dir $ManifestSha256 $SignerFingerprint
    [pscustomobject]@{Version=$m.version;ManifestSha256=$ManifestSha256;SignerFingerprint=$SignerFingerprint;GuestApi=1;WingsSha256=$m.wingsSha256}
}

function Get-MembraneRelease($StateRoot,$Image) {
    if (!$Image -or $Image.ManifestSha256 -notmatch '^[a-f0-9]{64}$') {throw 'Missing pinned release.'}
    $dir=Join-Path $StateRoot "image-$($Image.ManifestSha256)"
    $m=Read-MembraneRelease $dir $Image.ManifestSha256 $Image.SignerFingerprint
    if ($m.version -cne $Image.Version -or $m.guestApi -ne $Image.GuestApi -or $m.wingsSha256 -ne $Image.WingsSha256) {throw 'Image checkpoint differs from signed release.'}
    $m
}

function Get-PhantomMemoryProfile([string]$Name) {
    switch ($Name) {
        'Dynamic' {return [pscustomobject]@{Dynamic=$true;Minimum=2GB;Startup=4GB;Maximum=8GB;GameMiB=2048}}
        {$_ -in 'Static',''} {return [pscustomobject]@{Dynamic=$false;Minimum=8GB;Startup=8GB;Maximum=8GB;GameMiB=6144}}
        default {throw 'Unknown VM memory profile.'}
    }
}

function Get-PhantomIdentityRoot($StateRoot,$Node) {
    if ($Node.Image) {return Join-Path $StateRoot 'membrane-identity'}
    $StateRoot
}

Export-ModuleMember -Function Read-MembraneRelease,Expand-MembraneDisk,Save-MembraneRelease,Get-MembraneRelease,Get-PhantomMemoryProfile,Get-PhantomIdentityRoot,Assert-MembraneCheckpoint
