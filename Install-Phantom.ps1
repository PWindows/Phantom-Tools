[CmdletBinding(SupportsShouldProcess,DefaultParameterSetName='Install')]
param(
    [Parameter(ParameterSetName='Install')][ValidateSet('Existing','Fresh')][string]$Mode='Existing',
    [Parameter(Mandatory,ParameterSetName='Resume')][switch]$Resume,
    [ValidateSet('All','Panel','HyperV','VM','Integration','Validate')][string]$Stage='All',
    [string]$InstallRoot,
    [string]$ImageDirectory,
    [string]$ManifestSha256,
    [string]$SignerFingerprint,
    [ValidateSet('Static','Dynamic')][string]$MemoryProfile
)
$ErrorActionPreference='Stop'
foreach ($module in 'Common','Panel','Diagnostics','Prerequisites','Wings','Registration','Membrane') {
    Import-Module "$PSScriptRoot\modules\$module.psm1"
}
$state="$env:ProgramData\Phantom-Tools"
$path="$state\install.json"
$plan=Read-PhantomJson $path
if ($Resume -and !$plan) { throw 'No installation checkpoint found.' }
if ($InstallRoot) {
    if ($InstallRoot -notmatch '^[A-Za-z]:\\[^"<>|?*]+$') { throw 'Specify an absolute local install directory.' }
    $InstallRoot=[IO.Path]::GetFullPath($InstallRoot).TrimEnd('\')
    if ($InstallRoot.Length -lt 4) { throw 'Refusing drive root.' }
}
if ($plan) {
    if ((!$Resume -and $plan.Mode -ne $Mode) -or ($InstallRoot -and $InstallRoot -ne $plan.InstallRoot)) { throw 'Existing installation has a different mode or root.' }
    $Mode=$plan.Mode
    $InstallRoot=$plan.InstallRoot
} else {
    if (!$InstallRoot) { $InstallRoot=if (Test-Path D:\) {'D:\Phantom'} else {'C:\Phantom'} }
    $plan=Get-PhantomLayout $state
    $plan.Mode=$Mode
    if ($Mode -eq 'Fresh') { $plan.PanelRoot="$InstallRoot\Panel"; $plan.LocalRoot="$InstallRoot\Local" }
    $plan | Add-Member NoteProperty InstallRoot $InstallRoot
    $plan | Add-Member NoteProperty Completed @()
}
$new=!(Test-Path -LiteralPath $path)
if (!$new) {
    $savedNode=Read-PhantomJson "$state\node.json"
    if ($savedNode) {Assert-MembraneCheckpoint $savedNode $plan}
    elseif ($plan.Image -and 'VM' -in $plan.Completed) {throw 'Missing installed VM checkpoint.'}
}
if ($new -and $ImageDirectory) {
    $ImageDirectory=(Resolve-Path -LiteralPath $ImageDirectory).ProviderPath
    $null=Read-MembraneRelease $ImageDirectory $ManifestSha256 $SignerFingerprint
    if (!$MemoryProfile) {$MemoryProfile='Static'}
} elseif ($ImageDirectory -or $ManifestSha256 -or $SignerFingerprint -or $MemoryProfile) {
    throw 'Set the full image selection only on first installation. Resume uses the recorded pins. Use Switch-PhantomImage.ps1 for an existing node.'
}
$stages=@('Panel','HyperV','VM','Integration','Validate')
$todo=@($stages | Where-Object { if ($Stage -eq 'All') { $_ -notin $plan.Completed } else { $_ -eq $Stage } })
if ($WhatIfPreference) {
    [pscustomobject]@{Mode=$Mode;Root=$InstallRoot;Panel=$plan.PanelRoot;Local=$plan.LocalRoot;Pending=$todo;State=$state} | ConvertTo-Json
    foreach ($step in $todo) { $null=$PSCmdlet.ShouldProcess($InstallRoot,"$Mode $step") }
    return
}
if (!$todo.Count) { Write-Output 'All stages complete. Run Phantom.ps1 Status.'; return }
if ((Test-PhantomAdmin) -and !($Mode -eq 'Fresh' -and $Stage -eq 'Panel')) { throw 'Run from a normal PowerShell. Host operations request UAC individually.' }
Initialize-PhantomState $state
$lock=Enter-PhantomLock "$state\operation.lock"
function Backup-Panel {
    $folder="$state\backups\$([guid]::NewGuid())"
    New-Item -ItemType Directory -Path $folder -Force | Out-Null
    $files=@{"$($plan.PanelRoot)\.env"='panel.env';"$($plan.LocalRoot)\nginx\conf\phantom.conf"='phantom.conf';"$($plan.LocalRoot)\php\php.ini"='php.ini'}
    if ($Mode -eq 'Existing') { $files["$($plan.LocalRoot)\config.yml"]='legacy-wings.yml' }
    foreach ($src in $files.Keys) {
        $dest=Join-Path $folder $files[$src]
        Copy-Item -LiteralPath $src -Destination $dest
        if ((Get-FileHash $dest).Hash -ne (Get-FileHash $src).Hash) { throw 'Configuration copy validation failed.' }
    }
    & "$($plan.LocalRoot)\php\php.exe" "$PSScriptRoot\provision\backup.php" "$($plan.PanelRoot)\database\database.sqlite" "$folder\database.sqlite"
    if ($LASTEXITCODE) { throw 'Database backup failed.' }
    Write-Output "Verified recovery copy at $folder"
}
try {
    New-Item -ItemType Directory -Path "$state\logs" -Force | Out-Null
    if ($new -and (Test-Path $path)) {throw 'A different installer created the checkpoint.'}
    if ($new -and $ImageDirectory) {
        $image=Save-MembraneRelease $state $ImageDirectory $ManifestSha256 $SignerFingerprint
        $plan | Add-Member NoteProperty Image $image
        $plan | Add-Member NoteProperty MemoryProfile $MemoryProfile
    }
    if ($plan.Image) {$null=Get-MembraneRelease $state $plan.Image}
    if ($new) { Write-PhantomJson $path $plan }
    foreach ($step in $todo) {
        $index=[array]::IndexOf($stages,$step)
        if ($index -gt 0 -and $stages[$index-1] -notin $plan.Completed) { throw "Complete $($stages[$index-1]) first." }
        if (!$PSCmdlet.ShouldProcess($InstallRoot,"$Mode $step")) { break }
        switch ($step) {
            Panel {
                if ($Mode -eq 'Fresh') {
                    $null=Install-FreshPanel -InstallRoot $InstallRoot -StateRoot $state
                    $conf="$($plan.LocalRoot)\nginx\conf\phantom.conf"
                    $expected=[IO.File]::ReadAllText("$PSScriptRoot\templates\phantom.conf").Replace('@PANEL@',$plan.PanelRoot.Replace('\','/'))
                    if (Test-Path $conf) {
                        if ([IO.File]::ReadAllText($conf) -cne $expected) { throw 'Unexpected nginx configuration.' }
                    } else { [IO.File]::WriteAllText($conf,$expected) }
                }
                $report=Get-PhantomDiagnostics $plan.PanelRoot $plan.LocalRoot $state
                $report.PanelGit | Format-List
                if ($report.Runtime.SettingDrift.Count) { throw ('Unexpected Panel settings: ' + ($report.Runtime.SettingDrift -join ', ')) }
                if ($report.Composer.Status -ne 'Checked' -or $report.Composer.Differences.Count) { throw 'Composer drift or unavailable inventory. Repair separately.' }
                foreach ($file in 'php\php.exe','php\php-cgi.exe','nginx\nginx.exe','nginx\conf\phantom.conf') {
                    if (!(Test-Path "$($plan.LocalRoot)\$file")) { throw "Missing $file" }
                }
                $cfg=[IO.File]::ReadAllText("$($plan.LocalRoot)\nginx\conf\phantom.conf")
                $original=[IO.File]::ReadAllText("$PSScriptRoot\templates\phantom.conf").Replace('@PANEL@',$plan.PanelRoot.Replace('\','/'))
                if ($cfg.Replace("`r",'').Trim() -cne $original.Replace("`r",'').Trim()) { throw 'nginx configuration differs from reviewed loopback template. Review before handover.' }
                Backup-Panel
                [IO.File]::WriteAllText("$state\panel.ready",(Get-Date -Format o))
            }
            HyperV { Invoke-PhantomHost Enable $state }
            VM { Invoke-PhantomHost Provision $state; Install-PhantomGuest $state }
            Integration {
                Invoke-PhantomHost Start $state
                Wait-PhantomSSH $state
                if (!(Test-Path "$state\integrated.conf")) {
                    if (@(Get-PanelInventory $plan $state | Where-Object Status -ne Stopped).Count) { throw 'Stop the Panel deliberately before adding the guest callback listener, then resume.' }
                    Backup-Panel
                    Invoke-PhantomHost Firewall $state
                    New-PhantomCallback $plan $state
                }
                $null=Start-ManagedPanel $plan $state
                Register-PhantomNode $plan $state
            }
            Validate {
                if (!(Get-PanelHealth $plan $state).Ready) { throw 'Panel health check failed.' }
                $node=Read-PhantomJson "$state\node.json"
                if (!(Test-PhantomHttp "http://$($node.Gateway):18080/api/remote/servers" 403)) { throw 'Callback allowed a non-guest request or could not be tested.' }
                $end=[datetime]::UtcNow.AddMinutes(2)
                do {
                    $status=Get-WingsStatus $state
                    if ($status -match '\bactive\b' -and (Test-PhantomHttp "http://$($node.Guest):8080/api/system" 401)) { break }
                    Start-Sleep 5
                } while ([datetime]::UtcNow -lt $end)
                if ($status -notmatch '\bactive\b' -or !(Test-PhantomHttp "http://$($node.Guest):8080/api/system" 401)) { throw "Wings not ready. $status" }
                Write-Output 'Basic checks passed. Complete the manual acceptance checklist before hosting games.'
            }
        }
        if ($step -notin $plan.Completed) { $plan.Completed=@($plan.Completed)+$step }
        Write-PhantomJson $path $plan
        Write-Output "$step complete."
    }
} finally { $lock.Dispose() }
