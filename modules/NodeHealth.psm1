Import-Module (Join-Path $PSScriptRoot 'Common.psm1')
Import-Module (Join-Path $PSScriptRoot 'Wings.psm1')

function ConvertTo-HealthUuid($Value) {
    $uuid = [guid]::Empty
    if ([guid]::TryParseExact([string]$Value, 'D', [ref]$uuid) -and $uuid -ne [guid]::Empty) {
        $uuid.ToString()
    }
}

function ConvertTo-HealthCounter($Value) {
    $number = 0L
    if ([string]$Value -cmatch '\A[0-9]{1,19}\z' -and [long]::TryParse([string]$Value, [ref]$number)) {
        $number
    }
}

function Get-PhantomGuestMetrics([string]$StateRoot) {
    # The pinned connection is shared with Wings. Each optional probe can fail independently.
    $probe = @'
exec 2>/dev/null
export LC_ALL=C
emit() { [ -n "$2" ] && printf '%s=%s\n' "$1" "$2"; }
emit kernel "$(uname -r)"
for var in /sys/firmware/efi/efivars/SecureBoot-*; do
    value=$(od -An -tu1 -j4 -N1 "$var" || sudo -n od -An -tu1 -j4 -N1 "$var")
    case "$(printf '%s' "$value" | tr -d ' ')" in 0) emit secureBoot Off;; 1) emit secureBoot On;; esac
done
if [ -n "$(find /var/lib/apt/lists -maxdepth 1 -type f -name '*_Packages*' -print -quit)" ] &&
    packages=$(timeout 8 apt -o Dir::Cache::pkgcache= -o Dir::Cache::srcpkgcache= list --upgradable); then
    emit updates "$(printf '%s\n' "$packages" | awk '/\[upgradable from: / {n++} END {print n+0}')"
fi
cgroup=$(timeout 3 systemctl show --property=ControlGroup --value phantom-games.slice)
case "$cgroup" in
    /phantom.slice/phantom-games.slice|/phantom-games.slice)
        for resource in cpu memory io; do
            emit "$resource" "$(awk '$1=="some" {sub(/^avg10=/, "", $2); print $2; exit}' "/sys/fs/cgroup$cgroup/$resource.pressure")"
        done
        ;;
esac
for store in docker containerd; do
    if usage=$(sudo -n timeout 8 du -sx -B1 -- "/var/lib/$store"); then
        emit "$store" "$(printf '%s\n' "$usage" | cut -f1)"
    fi
done
target=/var/lib/pelican/volumes
if mounted=$(awk -v target="$target" '$5==target {found=1} END {print (found ? "Mounted" : "Missing")}' /proc/self/mountinfo); then
    emit mount "$mounted"
    if [ "$mounted" = Mounted ]; then
        if mount=$(findmnt -nr -o FSTYPE,OPTIONS --mountpoint "$target"); then
            if printf '%s\n' "$mount" | awk '$1=="ext4" && $2 ~ /(^|,)rw(,|$)/ && $2 ~ /(^|,)nodev(,|$)/ && $2 ~ /(^|,)nosuid(,|$)/ {ok=1} END {exit !ok}'; then
                emit mountOptions Expected
            else
                emit mountOptions Unexpected
            fi
        fi
        uuid=$(findmnt -nr -o UUID --mountpoint "$target")
        [ -n "$uuid" ] || uuid=$(sudo -n findmnt -nr -o UUID --mountpoint "$target")
        emit uuid "$uuid"
    fi
fi
emit legacyUuid "$(cat /etc/phantom-tools/volume-uuid || sudo -n cat /etc/phantom-tools/volume-uuid)"
exit 0
'@
    $fields = @{}
    $status = 'Unavailable'
    try {
        $connection = Get-WingsConnection $StateRoot
        $result = Invoke-WingsSSH $connection 'sh -s' -Payload ($probe -replace "`r", '') -Timeout 30
        if ($null -ne $result.Code -and $result.Code -eq 0) {
            foreach ($line in ([string]$result.Text -split '\r?\n')) {
                if ($line -cmatch '^(kernel|secureBoot|updates|cpu|memory|io|docker|containerd|mount|mountOptions|uuid|legacyUuid)=([^\r\n]{1,128})$') {
                    $fields[$Matches[1]] = $Matches[2]
                }
            }
            $status = 'Reachable'
        }
    } catch {}
    [pscustomobject]@{ Status = $status; Fields = $fields }
}

function Get-PhantomHealthDisk($Node, [string]$Role, [long]$ExpectedCapacity) {
    $disk = [ordered]@{
        ExpectedId = ConvertTo-HealthUuid $Node.$Role
        ObservedId = $null
        ExpectedCapacityBytes = $ExpectedCapacity
        CapacityBytes = $null
        FileBytes = $null
        FileStatus = 'Unknown'
    }
    if ($Node.Directory -and [IO.Path]::IsPathRooted($Node.Directory)) {
        try {
            $name = if ($Role -eq 'System' -and $Node.Image) { 'Membrane.vhdx' } else { "$Role.vhdx" }
            $path = Join-Path $Node.Directory $name
            $item = Get-Item -LiteralPath $path -Force -ErrorAction Stop
            if (!$item.PSIsContainer -and !($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
                $disk.FileBytes = $item.Length
                $disk.FileStatus = 'Present'
                try {
                    $vhd = Get-VHD -Path $path -ErrorAction Stop
                    $disk.ObservedId = ConvertTo-HealthUuid $vhd.DiskIdentifier
                    $disk.CapacityBytes = ConvertTo-HealthCounter $vhd.Size
                    if ($disk.ExpectedId -and $disk.ObservedId -and $disk.ExpectedId -ne $disk.ObservedId) {
                        $disk.FileStatus = 'IdentityMismatch'
                    }
                } catch {}
            }
        } catch [System.Management.Automation.ItemNotFoundException] {
            $disk.FileStatus = 'Missing'
        } catch {}
    }
    [pscustomobject]$disk
}

function Get-PhantomNodeHealth {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$StateRoot)

    $node = $null
    try {
        $path = Join-Path $StateRoot 'node.json'
        $item = Get-Item -LiteralPath $path -Force -ErrorAction Stop
        if ($item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            return [pscustomobject]@{ Status = 'Unavailable' }
        }
        $node = Read-PhantomJson $path
        if ($node -isnot [pscustomobject]) { return [pscustomobject]@{ Status = 'Unavailable' } }
    } catch [System.Management.Automation.ItemNotFoundException] {
        return [pscustomobject]@{ Status = 'NotProvisioned' }
    } catch { return [pscustomobject]@{ Status = 'Unavailable' } }

    $guest = if ($node.Ready -eq $true) { Get-PhantomGuestMetrics $StateRoot }
    else { [pscustomobject]@{ Status = 'NotReady'; Fields = @{} } }
    $fields = $guest.Fields

    $mode = if (!$node.MemoryProfile) { 'Static' }
    elseif ($node.MemoryProfile -in 'Static','Dynamic') { [string]$node.MemoryProfile }
    $memory = [ordered]@{
        Profile = $mode
        ObservedProfile = $null
        MinimumMiB = $null; StartupMiB = $null; MaximumMiB = $null; GameBudgetMiB = $null
        AssignedBytes = $null; DemandBytes = $null
    }
    switch ($mode) {
        'Dynamic' { $memory.MinimumMiB = 2048; $memory.StartupMiB = 4096; $memory.MaximumMiB = 8192; $memory.GameBudgetMiB = 2048 }
        'Static'  { $memory.MinimumMiB = 8192; $memory.StartupMiB = 8192; $memory.MaximumMiB = 8192; $memory.GameBudgetMiB = 6144 }
    }
    $firmware = [ordered]@{
        Expected = 'On'; ExpectedTemplate = 'MicrosoftUEFICertificateAuthority'
        Observed = $null; ObservedTemplate = $null; GuestObserved = $null
    }
    $vmState = $null
    $vmId = ConvertTo-HealthUuid $node.VmId
    if ($vmId) {
        try {
            $vm = Get-VM -Id ([guid]$vmId) -ErrorAction Stop
            if ($vm.State -in 'Running','Off','Paused','Saved','Starting','Stopping','Saving','Resuming','Reset','FastSaved','FastSaving','ForceShutdown','ForceReboot','Critical') {
                $vmState = [string]$vm.State
            }
            if ($vmState -eq 'Running') {
                if ($vm.MemoryAssigned -gt 0) { $memory.AssignedBytes = ConvertTo-HealthCounter $vm.MemoryAssigned }
                if ($vm.MemoryDemand -gt 0) { $memory.DemandBytes = ConvertTo-HealthCounter $vm.MemoryDemand }
            }
            if ($vm) {
                if ($vm.DynamicMemoryEnabled -is [bool]) {
                    $memory.ObservedProfile = if ($vm.DynamicMemoryEnabled) { 'Dynamic' } else { 'Static' }
                }
                $settings = Get-VMFirmware -VM $vm -ErrorAction Stop
                if ($settings.SecureBoot -in 'On','Off') { $firmware.Observed = [string]$settings.SecureBoot }
                if ($settings.SecureBootTemplate -in 'MicrosoftUEFICertificateAuthority','MicrosoftWindows','OpenSourceShieldedVM') {
                    $firmware.ObservedTemplate = [string]$settings.SecureBootTemplate
                }
            }
        } catch {}
    }
    if ($fields.secureBoot -cin 'On','Off') { $firmware.GuestObserved = $fields.secureBoot }

    $expectedUuid = ConvertTo-HealthUuid $node.VolumeUuid
    $uuidSource = if ($expectedUuid) { 'HostRecord' }
    if (!$node.VolumeUuid -and !$node.Image) {
        $expectedUuid = ConvertTo-HealthUuid $fields.legacyUuid
        if ($expectedUuid) { $uuidSource = 'LegacyGuestRecord' }
    }
    $observedUuid = ConvertTo-HealthUuid $fields.uuid
    $mountStatus = 'Unknown'
    if ($fields.mount -ceq 'Missing') { $mountStatus = 'Missing' }
    elseif ($fields.mount -ceq 'Mounted') {
        $mountStatus = 'MountedUnverified'
        if ($expectedUuid -and $observedUuid) {
            if ($expectedUuid -ne $observedUuid) { $mountStatus = 'UuidMismatch' }
            elseif ($fields.mountOptions -ceq 'Expected') { $mountStatus = 'Healthy' }
            elseif ($fields.mountOptions -ceq 'Unexpected') { $mountStatus = 'UnexpectedOptions' }
        }
    }
    $pressure = [ordered]@{}
    foreach ($resource in 'Cpu','Memory','Io') {
        $pressure[$resource] = $null
        if ($fields[$resource] -cmatch '^(?:[0-9]{1,2}|100)\.[0-9]{2}$') {
            $percent = [double]::Parse($fields[$resource], [Globalization.CultureInfo]::InvariantCulture)
            if ($percent -le 100) { $pressure[$resource] = $percent }
        }
    }

    $result = [ordered]@{
        Status = $guest.Status
        VmState = $vmState
        Image = [pscustomobject]@{
            Version = $(if ($node.Image.Version -is [string] -and $node.Image.Version -cmatch '\A[A-Za-z0-9][A-Za-z0-9._+-]{0,63}\z') { $node.Image.Version })
            ManifestSha256 = $(if ($node.Image.ManifestSha256 -is [string] -and $node.Image.ManifestSha256 -match '\A[a-f0-9]{64}\z') { $node.Image.ManifestSha256 })
        }
        SecureBoot = [pscustomobject]$firmware
        Kernel = $(if ($fields.kernel -cmatch '^\d[0-9A-Za-z._+~-]{0,95}$') { $fields.kernel })
        PendingUpdates = ConvertTo-HealthCounter $fields.updates
        PendingUpdatesSource = 'CachedAptLists'
        Memory = [pscustomobject]$memory
        GameSliceSomeAvg10Percent = [pscustomobject]$pressure
        Disk = [pscustomobject]@{
            System = Get-PhantomHealthDisk $node 'System' 40GB
            Servers = Get-PhantomHealthDisk $node 'Servers' 128GB
            DockerUsedBytes = ConvertTo-HealthCounter $fields.docker
            ContainerdUsedBytes = ConvertTo-HealthCounter $fields.containerd
        }
        GameMount = [pscustomobject]@{
            Path = '/var/lib/pelican/volumes'; Status = $mountStatus
            ExpectedUuid = $expectedUuid; ExpectedUuidSource = $uuidSource; ObservedUuid = $observedUuid
        }
    }
    $restore = [DateTimeOffset]::MinValue
    $timestamp = $node.LastSuccessfulRestoreTestUtc
    if ($timestamp -is [datetime]) { $timestamp = $timestamp.ToString('o') }
    if ($timestamp -is [string] -and $timestamp -cmatch '^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(?:\.\d{1,7})?(?:Z|[+-]\d\d:\d\d)$' -and
        [DateTimeOffset]::TryParse($timestamp, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::None, [ref]$restore)) {
        $result.LastSuccessfulRestoreTestUtc = $restore.UtcDateTime.ToString('o')
    }
    [pscustomobject]$result
}

Export-ModuleMember -Function Get-PhantomNodeHealth
