param([string]$StateRoot="$env:ProgramData\Phantom-Tools")
$ErrorActionPreference='Stop'
Import-Module "$PSScriptRoot\modules\Common.psm1"
Import-Module "$PSScriptRoot\modules\Panel.psm1"
Initialize-PhantomState $StateRoot
Invoke-PanelSupervisor (Get-PhantomLayout $StateRoot) $StateRoot
