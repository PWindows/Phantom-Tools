[CmdletBinding()]
param(
    [Parameter(Position=0)][ValidateSet('Start','Stop','Restart','Status','Doctor','Logs')][string]$Command='Status',
    [ValidateSet('All','Panel','VM')][string]$Target='All',
    [ValidateRange(1,500)][int]$Tail=40
)
$ErrorActionPreference='Stop'
$state="$env:ProgramData\Phantom-Tools"
foreach ($module in 'Common','Diagnostics','Panel','Wings','NodeHealth') { Import-Module "$PSScriptRoot\modules\$module.psm1" }
$plan=Get-PhantomLayout $state
$panel=$Target -ne 'VM'
$vm=$Target -ne 'Panel'
switch ($Command) {
    Doctor { Get-PhantomDiagnostics $plan.PanelRoot $plan.LocalRoot $state -SkipNodeHealth:(!$vm) | ConvertTo-Json -Depth 8; return }
    Logs {
        if (!(Test-Path "$state\logs")) { 'No managed logs yet.'; return }
        foreach ($file in Get-ChildItem "$state\logs" -Filter '*.log' -File) {
            if (($Target -eq 'VM' -and $file.Name -ne 'host.log') -or ($Target -eq 'Panel' -and $file.Name -eq 'host.log')) { continue }
            "[$($file.Name)]"
            Get-Content -LiteralPath $file.FullName -Tail $Tail | ForEach-Object {
                if ($_ -match '(?i)token|authorization|password|app_key|private key|bearer') { '[sensitive line withheld]' } else { $_ }
            }
        }
        return
    }
    Status {
        $result=[ordered]@{}
        if ($panel) { $result.Panel=Get-PanelHealth $plan $state }
        if ($vm) {
            $status = 'Guest SSH unavailable'
            try {
                $wingsStatus = Get-WingsStatus $state
                if ($wingsStatus -cin 'VM not provisioned','Guest identity incomplete or inconsistent. Check install and host logs.' -or
                    $wingsStatus -cmatch '\AGuest online\. Wings (active|reloading|inactive|failed|activating|deactivating|maintenance|refreshing|unknown)(\. Waiting for Panel)?\z') {
                    $status = $wingsStatus
                } elseif ($wingsStatus -clike 'Guest online. Wings *') {
                    $status = 'Guest online. Wings unknown'
                }
            } catch {}
            $result.VM = $status
            $result.NodeHealth = Get-PhantomNodeHealth $state
        }
        $result | ConvertTo-Json -Depth 6
        return
    }
}
if (!(Test-Path "$state\install.json")) { throw 'Run Install-Phantom.ps1 first.' }
if ($panel -and (Test-PhantomAdmin)) { throw 'Run Panel controls from a normal PowerShell.' }
Initialize-PhantomState $state
$lock=Enter-PhantomLock "$state\operation.lock"
try {
    $installed=Test-Path "$state\node.json"
    if ($Command -in 'Stop','Restart') {
        if ($vm -and $installed) { Invoke-PhantomHost Stop $state }
        if ($panel) { Stop-ManagedPanel $plan $state }
        if ($Command -eq 'Stop') { "$Target stopped. Unmanaged services were left alone." }
    }
    if ($Command -in 'Start','Restart') {
        if ($panel) { $null=Start-ManagedPanel $plan $state; 'Panel ready at http://127.0.0.1:18080' }
        if ($vm) {
            if (!$installed) { throw 'VM not provisioned. Use -Target Panel for Panel-only operation.' }
            Invoke-PhantomHost Start $state
            Wait-PhantomSSH $state
            Get-WingsStatus $state
        }
    }
} finally { $lock.Dispose() }
