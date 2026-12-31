[CmdletBinding(SupportsShouldProcess,DefaultParameterSetName='Switch')]
param(
    [Parameter(Mandatory,ParameterSetName='Switch')][string]$ImageDirectory,
    [Parameter(Mandatory,ParameterSetName='Switch')][string]$ManifestSha256,
    [Parameter(Mandatory,ParameterSetName='Switch')][string]$SignerFingerprint,
    [Parameter(Mandatory,ParameterSetName='Switch')][guid]$VolumeUuid,
    [Parameter(ParameterSetName='Switch')][ValidateSet('Static','Dynamic')][string]$MemoryProfile='Static',
    [Parameter(Mandatory,ParameterSetName='Resume')][switch]$Resume,
    [Parameter(Mandatory,ParameterSetName='Retire')][switch]$RetirePreviousDisk
)
$ErrorActionPreference='Stop'
foreach ($module in 'Common','Membrane','Panel','Wings','Registration') {
    Import-Module "$PSScriptRoot\modules\$module.psm1"
}
if (Test-PhantomAdmin) {throw 'Use a normal PowerShell. Host actions request elevation.'}
$state="$env:ProgramData\Phantom-Tools"
Initialize-PhantomState $state
$path="$state\replacement.json"
$lock=Enter-PhantomLock "$state\operation.lock"
try {
    $plan=Read-PhantomJson "$state\install.json"
    $node=Read-PhantomJson "$state\node.json"
    $reg=Read-PhantomJson "$state\registration.json"
    $r=Read-PhantomJson $path
    if (!$node.Ready -or $reg.VmId -ne $node.VmId -or !$reg.Uuid -or 'Validate' -notin $plan.Completed) {throw 'A registered, validated node is required.'}
    if ($Resume -or $RetirePreviousDisk) {
        if (!$r -or $r.VmId -ne $node.VmId -or $r.Servers -ne $node.Servers -or $reg.Uuid -ne $r.PanelUuid) {throw 'Wrong replacement identity.'}
        $null=Get-MembraneRelease $state $r.Image
        if ($r.Validated) {
            Assert-MembraneCheckpoint $node $r
            Assert-MembraneCheckpoint $node $plan
            if ($node.System -ne $r.NewSystem -or !$node.SeedDetached -or $plan.Image.ManifestSha256 -ne $r.Image.ManifestSha256) {throw 'Replacement changed.'}
            if ($RetirePreviousDisk -and $PSCmdlet.ShouldProcess($r.OldSystem,'Delete detached previous OS disk')) {
                Invoke-PhantomHost Retire $state
            }
            return
        }
        if ($RetirePreviousDisk) {throw 'Complete validation before retirement.'}
    } else {
        if ($node.Image -or $r -or $VolumeUuid -eq [guid]::Empty) {throw 'Expected an Ubuntu node, a nonempty game UUID and no replacement record. Use -Resume for pending work.'}
        $ImageDirectory=(Resolve-Path -LiteralPath $ImageDirectory).ProviderPath
        $null=Read-MembraneRelease $ImageDirectory $ManifestSha256 $SignerFingerprint
    }
    if (!(Get-PanelHealth $plan $state).Ready) {throw 'Start the managed Panel first.'}
    if (!$PSCmdlet.ShouldProcess($node.VmId,'Replace system disk, preserve the game filesystem and enroll Membrane')) {return}
    if (!$Resume) {
        $image=Save-MembraneRelease $state $ImageDirectory $ManifestSha256 $SignerFingerprint
        $folder="$state\backups\switch-$([guid]::NewGuid())"
        New-Item -ItemType Directory -Path $folder | Out-Null
        foreach ($name in 'install.json','node.json','network.json','registration.json','known_hosts','id_ed25519','id_ed25519.pub','guest_ed25519','guest_ed25519.pub','integrated.conf','cidata.iso') {
            Copy-Item -LiteralPath "$state\$name" -Destination $folder
        }
        Copy-Item -LiteralPath "$($plan.PanelRoot)\.env" -Destination "$folder\panel.env"
        & "$($plan.LocalRoot)\php\php.exe" "$PSScriptRoot\provision\backup.php" "$($plan.PanelRoot)\database\database.sqlite" "$folder\database.sqlite"
        if ($LASTEXITCODE) {throw 'SQLite recovery validation failed.'}
        $r=[pscustomobject]@{VmId=$node.VmId;PanelUuid=$reg.Uuid;Servers=$node.Servers;OldSystem=$node.System
            NewSystem='';VolumeUuid=$VolumeUuid.ToString();Image=$image;MemoryProfile=$MemoryProfile
            Seed='';HostPin='';Backup=$folder;Validated=$false}
        Write-PhantomJson $path $r
    }
    Invoke-PhantomHost Replace $state
    $r=Read-PhantomJson $path
    Install-PhantomGuest $state
    $node=Read-PhantomJson "$state\node.json"
    if (!$node.SeedDetached -or $node.VolumeUuid -ne $r.VolumeUuid -or $node.System -ne $r.NewSystem) {throw 'Replacement mismatch after enrollment.'}
    Register-PhantomNode $plan $state
    $deadline=[datetime]::UtcNow.AddMinutes(2)
    do {
        $ready=(Get-WingsStatus $state) -eq 'Guest online. Wings active' -and (Test-PhantomHttp "http://$($node.Guest):8080/api/system" 401)
        if (!$ready) {Start-Sleep -Seconds 4}
    } until ($ready -or [datetime]::UtcNow -gt $deadline)
    if (!$ready -or !(Test-PhantomHttp "http://$($node.Gateway):18080/api/remote/servers" 403)) {throw 'Wings or callback validation failed.'}
    $plan | Add-Member NoteProperty Image $r.Image -Force
    $plan | Add-Member NoteProperty MemoryProfile $r.MemoryProfile -Force
    Write-PhantomJson "$state\install.json" $plan
    $r.Validated=$true
    Write-PhantomJson $path $r
    'Membrane enrolled. Complete game acceptance before retiring the detached OS disk.'
} finally { $lock.Dispose() }
