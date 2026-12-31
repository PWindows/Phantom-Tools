Import-Module (Join-Path $PSScriptRoot 'NodeHealth.psm1')

function Get-PhantomPathInfo {
    param([string]$Path, [switch]$Executable)

    $result = [ordered]@{ Path = $Path; Status = 'Unknown' }
    try {
        $item = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
        $result.Status = 'Present'
        if ($Executable) {
            $result.FileVersion = $item.VersionInfo.FileVersion
            $result.ProductVersion = $item.VersionInfo.ProductVersion
        } else {
            try {
                $result.Owner = (Get-Acl -LiteralPath $Path -ErrorAction Stop).Owner
            } catch {
                $result.Owner = $null
            }
        }
    } catch [System.Management.Automation.ItemNotFoundException] {
        $result.Status = 'Missing'
    } catch {
        $result.Status = 'Unavailable'
    }
    [pscustomobject]$result
}

function Get-PhantomComposerDrift {
    param([string]$PanelRoot)

    try {
        $lock = Get-Content -LiteralPath ([IO.Path]::Combine($PanelRoot, 'composer.lock')) -Raw -ErrorAction Stop |
            ConvertFrom-Json -ErrorAction Stop
        $inventory = Get-Content -LiteralPath ([IO.Path]::Combine($PanelRoot, 'vendor/composer/installed.json')) -Raw -ErrorAction Stop |
            ConvertFrom-Json -ErrorAction Stop

        if ($null -eq $lock -or $null -eq $lock.PSObject.Properties['packages'] -or $null -eq $inventory) {
            throw 'Unexpected Composer inventory format.'
        }
        $installed = @{}
        $packages = $inventory
        if ($inventory.PSObject.Properties['packages']) { $packages = $inventory.packages }
        foreach ($package in $packages) {
            if (-not $package.name -or -not $package.version) { throw 'Invalid installed package.' }
            $installed[$package.name] = $package.version
        }
        $changes = @(foreach ($package in $lock.packages) {
            if (-not $package.name -or -not $package.version) { throw 'Invalid locked package.' }
            $actual = $installed[$package.name]
            if ($actual -cne $package.version) {
                [pscustomobject]@{ Name = $package.name; Locked = $package.version; Installed = $actual }
            }
        })
        $versions = @(foreach ($name in 'filament/filament', 'laravel/framework', 'livewire/livewire') {
            if ($installed.ContainsKey($name)) {
                [pscustomobject]@{ Name = $name; Installed = $installed[$name] }
            }
        })
        [pscustomobject]@{ Status = 'Checked'; LockedCount = @($lock.packages).Count; Differences = $changes; Versions = $versions }
    } catch {
        [pscustomobject]@{ Status = 'Unavailable'; LockedCount = $null; Differences = @(); Versions = @() }
    }
}

function Get-PhantomGitInfo {
    param([string]$PanelRoot)

    $result = [ordered]@{ Status = 'Unavailable'; Commit = $null; TrackedChanges = $null; ChangedPublicAssets = $null }
    $git = Get-Command git -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($git -and (Test-Path -LiteralPath ([IO.Path]::Combine($PanelRoot, '.git')))) {
        try {
            $head = & $git.Source --no-optional-locks -c core.fsmonitor=false -C $PanelRoot rev-parse --verify HEAD 2>$null
            if ($LASTEXITCODE -eq 0 -and $head -match '^[0-9a-f]{40,64}$') { $result.Commit = [string]$head }
            $changes = @(& $git.Source --no-optional-locks -c core.fsmonitor=false -C $PanelRoot status --porcelain=v1 --untracked-files=no --ignore-submodules=all 2>$null)
            if ($LASTEXITCODE -eq 0) {
                $result.TrackedChanges = $changes.Count
                $result.ChangedPublicAssets = @($changes | Where-Object { $_ -match '^..\s+"?public/.*\.(css|js)"?$' }).Count
                $result.Status = 'Checked'
            }
        } catch {
            $result.Status = 'Unavailable'
        }
    }
    [pscustomobject]$result
}

function Get-PhantomPortInfo {
    $ports = @(18080, 18081, 18083, 18084, 18085, 18086, 12022, 25565, 25566, 2022, 8080, 22)
    try {
        $listeners = @(Get-NetTCPConnection -State Listen -ErrorAction Stop)
    } catch {
        $listeners = $null
    }
    foreach ($port in $ports) {
        $owners = @()
        $status = 'Unavailable'
        if ($null -ne $listeners) {
            $owners = @(foreach ($listener in $listeners) {
                if ($listener.LocalPort -ne $port) { continue }
                $process = Get-Process -Id $listener.OwningProcess -ErrorAction SilentlyContinue
                [pscustomobject]@{ Address = $listener.LocalAddress; Pid = $listener.OwningProcess; Process = $process.ProcessName }
            })
            $status = 'NotListening'
            if ($owners.Count) { $status = 'Listening' }
        }
        [pscustomobject]@{ Port = $port; Status = $status; Listeners = $owners }
    }
}

function ConvertTo-PhantomIPv4Number {
    param([string]$Address)

    $ip = $null
    if (-not [System.Net.IPAddress]::TryParse($Address, [ref]$ip) -or
        $ip.AddressFamily -ne [System.Net.Sockets.AddressFamily]::InterNetwork) {
        throw 'Invalid IPv4 address.'
    }
    $bytes = $ip.GetAddressBytes()
    [array]::Reverse($bytes)
    [bitconverter]::ToUInt32($bytes, 0)
}

function Get-PhantomNetworkInfo {
    $target = '192.168.247.0/28'
    $sources = [ordered]@{ Routes = 'Unavailable'; Nat = 'Unavailable' }
    $prefixes = @()
    try {
        $prefixes += @(Get-NetRoute -AddressFamily IPv4 -ErrorAction Stop | ForEach-Object {
            [pscustomobject]@{ Kind = 'Route'; Prefix = $_.DestinationPrefix; Name = $_.InterfaceAlias }
        })
        $sources.Routes = 'Checked'
    } catch {}
    try {
        $prefixes += @(Get-NetNat -ErrorAction Stop | ForEach-Object {
            [pscustomobject]@{ Kind = 'Nat'; Prefix = $_.InternalIPInterfaceAddressPrefix; Name = $_.Name }
        })
        $sources.Nat = 'Checked'
    } catch {}
    $targetStart = ConvertTo-PhantomIPv4Number '192.168.247.0'
    $conflicts = @(foreach ($entry in $prefixes) {
        if ($entry.Prefix -notmatch '^([0-9.]+)/([0-9]{1,2})$') { continue }
        $length = [int]$Matches[2]
        if ($length -gt 32 -or ($length -eq 0 -and $entry.Kind -eq 'Route')) { continue }
        try {
            $address = ConvertTo-PhantomIPv4Number $Matches[1]
        } catch { continue }
        $size = [math]::Pow(2, 32 - $length)
        $start = [math]::Floor($address / $size) * $size
        if ($start -le ($targetStart + 15) -and ($start + $size - 1) -ge $targetStart) { $entry }
    })
    [pscustomobject]@{
        PlannedSubnet = $target
        Sources = [pscustomobject]$sources
        Overlaps = $conflicts
        ExistingNat = @($prefixes | Where-Object Kind -eq 'Nat')
    }
}

function Get-PhantomHostInfo {
    $os = $null
    $machine = $null
    $admin = $null
    $vmService = $null
    try { $os = Get-CimInstance Win32_OperatingSystem -ErrorAction Stop } catch {}
    try { $machine = Get-CimInstance Win32_ComputerSystem -ErrorAction Stop } catch {}
    try {
        $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
        $admin = ([Security.Principal.WindowsPrincipal]::new($identity)).IsInRole(
            [Security.Principal.WindowsBuiltInRole]::Administrator
        )
    } catch {}
    try { $vmService = (Get-Service -Name vmms -ErrorAction Stop).Status.ToString() } catch {}
    $drives = @(foreach ($drive in [System.IO.DriveInfo]::GetDrives()) {
        try {
            if ($drive.DriveType -eq 'Fixed' -and $drive.IsReady) {
                [pscustomobject]@{ Name = $drive.Name; FreeBytes = $drive.AvailableFreeSpace }
            }
        } catch {}
    })
    [pscustomobject]@{
        OS = $os.Caption
        OSBuild = $os.BuildNumber
        PowerShell = $PSVersionTable.PSVersion.ToString()
        Elevated = $admin
        LogicalProcessors = $machine.NumberOfLogicalProcessors
        TotalMemoryKiB = $os.TotalVisibleMemorySize
        FreeMemoryKiB = $os.FreePhysicalMemory
        HypervisorPresent = $machine.HypervisorPresent
        HyperVManagementCommandAvailable = [bool](Get-Command Get-VM -ErrorAction SilentlyContinue)
        HyperVManagementServiceStatus = $vmService
        Drives = $drives
    }
}

function Get-PhantomRuntime($PanelRoot,$LocalRoot) {
    $values = @{}
    $path = Join-Path $PanelRoot '.env'
    if (Test-Path -LiteralPath $path -PathType Leaf) {
        foreach ($line in [IO.File]::ReadLines($path)) {
            if ($line -match '^(APP_ENV|APP_DEBUG|APP_INSTALLED|APP_URL|DB_CONNECTION|CACHE_STORE|SESSION_DRIVER|QUEUE_CONNECTION)=(.*)$') {
                $values[$Matches[1]] = $Matches[2].Trim().Trim([char]34,[char]39)
            }
        }
    }
    $expected = @{APP_ENV='production';APP_DEBUG='false';APP_INSTALLED='true';APP_URL='http://127.0.0.1:18080';DB_CONNECTION='sqlite';CACHE_STORE='file';SESSION_DRIVER='file';QUEUE_CONNECTION='database'}
    $drift = @($expected.Keys | Where-Object { $values[$_] -ne $expected[$_] })
    $nginx = Join-Path $LocalRoot 'nginx/nginx.exe'
    $version = $null
    if (Test-Path -LiteralPath $nginx -PathType Leaf) {
        try {
            $info = [Diagnostics.ProcessStartInfo]::new($nginx,'-v')
            $info.WorkingDirectory = Split-Path $nginx
            $info.UseShellExecute = $false
            $info.CreateNoWindow = $true
            $info.RedirectStandardError = $true
            $process = [Diagnostics.Process]::Start($info)
            if ($process.WaitForExit(3000) -and $process.StandardError.ReadToEnd() -match 'nginx/([0-9.]+)') { $version=$Matches[1] }
            $process.Dispose()
        } catch {}
    }
    [pscustomobject]@{SettingDrift=$drift; NginxVersion=$version}
}

function Get-PhantomDiagnostics {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$PanelRoot,
        [Parameter(Mandatory)][string]$LocalRoot,
        [Parameter(Mandatory)][string]$StateRoot,
        [switch]$SkipNodeHealth
    )

    $result = [ordered]@{
        Host = Get-PhantomHostInfo
        Paths = [pscustomobject]@{
            Panel = Get-PhantomPathInfo $PanelRoot
            Local = Get-PhantomPathInfo $LocalRoot
            State = Get-PhantomPathInfo $StateRoot
            PanelEnvironment = Get-PhantomPathInfo ([IO.Path]::Combine($PanelRoot, '.env'))
            PanelDatabase = Get-PhantomPathInfo ([IO.Path]::Combine($PanelRoot, 'database/database.sqlite'))
            Php = Get-PhantomPathInfo ([IO.Path]::Combine($LocalRoot, 'php/php.exe')) -Executable
            Nginx = Get-PhantomPathInfo ([IO.Path]::Combine($LocalRoot, 'nginx/nginx.exe')) -Executable
            NginxConfig = Get-PhantomPathInfo ([IO.Path]::Combine($LocalRoot, 'nginx/conf/phantom.conf'))
            Wings = Get-PhantomPathInfo ([IO.Path]::Combine($LocalRoot, 'wings.exe')) -Executable
            WingsConfig = Get-PhantomPathInfo ([IO.Path]::Combine($LocalRoot, 'config.yml'))
        }
        PanelGit = Get-PhantomGitInfo $PanelRoot
        Runtime = Get-PhantomRuntime $PanelRoot $LocalRoot
        Composer = Get-PhantomComposerDrift $PanelRoot
        Ports = @(Get-PhantomPortInfo)
        Network = Get-PhantomNetworkInfo
    }
    if (!$SkipNodeHealth) { $result.NodeHealth = Get-PhantomNodeHealth $StateRoot }
    [pscustomobject]$result
}

Export-ModuleMember -Function Get-PhantomDiagnostics
