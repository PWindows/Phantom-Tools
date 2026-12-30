$ErrorActionPreference = 'Stop'
Import-Module "$PSScriptRoot\Common.psm1"
function Get-PanelRoles($Layout,$StateRoot) {
    $php = "$($Layout.LocalRoot)\php"
    $root = $Layout.PanelRoot
    $nginx = "$($Layout.LocalRoot)\nginx"
    $conf = 'conf/phantom.conf'
    if (Test-Path "$StateRoot\integrated.conf") { $conf = "$StateRoot\integrated.conf".Replace('\','/') }
    foreach ($port in 18083..18086) {
        [pscustomobject]@{Name="cgi$port"; Exe="$php\php-cgi.exe"; Arguments="-b 127.0.0.1:$port -d cgi.fix_pathinfo=0"; Dir=$root; Port=$port}
    }
    [pscustomobject]@{Name='worker'; Exe="$php\php.exe"; Arguments='artisan queue:work --tries=3 --sleep=3'; Dir=$root}
    [pscustomobject]@{Name='scheduler'; Exe="$php\php.exe"; Arguments='artisan schedule:work'; Dir=$root}
    [pscustomobject]@{Name='nginx'; Exe="$nginx\nginx.exe"; Arguments="-c `"$conf`""; Dir=$nginx; Port=18080}
}
function Get-RoleArguments($Process) {
    ($Process.CommandLine -replace '^\s*(?:"[^"]+"|\S+)\s*','').Replace('"','').Trim()
}
function Test-PanelIdentity($Record,$Process) {
    $null -ne $Process -and $Record.Id -eq $Process.ProcessId -and
    $Record.Exe -eq $Process.ExecutablePath -and
    $Record.Born -eq $Process.CreationDate.ToUniversalTime().Ticks.ToString() -and
    $Record.Arguments -ceq (Get-RoleArguments $Process)
}
function Get-PanelInventory($Layout,$StateRoot) {
    $processes = @(Get-CimInstance Win32_Process -Filter "Name='php.exe' OR Name='php-cgi.exe' OR Name='nginx.exe'")
    $listeners = @(Get-NetTCPConnection -State Listen)
    foreach ($role in Get-PanelRoles $Layout $StateRoot) {
        $rec = Read-PhantomJson "$StateRoot\$($role.Name).json"
        $owned = @($processes | Where-Object { $rec -and (Test-PanelIdentity $rec $_) -and
            $role.Exe -eq $_.ExecutablePath -and $role.Arguments.Replace('"','') -ceq $rec.Arguments })
        $ids = @($owned | ForEach-Object { $_.ProcessId })
        $other = @()
        if ($role.Name -eq 'nginx') {
            $children = @($processes | Where-Object { $_.ParentProcessId -in $ids -and $_.ExecutablePath -eq $role.Exe -and $_.CreationDate -ge $owned[0].CreationDate })
            $ids += @($children | ForEach-Object { $_.ProcessId })
            $other = @($processes | Where-Object { $_.ExecutablePath -eq $role.Exe -and $_.ProcessId -notin $ids })
        } elseif (!$role.Port) {
            $token = ($role.Arguments -split ' ')[1]
            $other = @($processes | Where-Object { $_.Name -eq 'php.exe' -and $_.CommandLine -match "\bartisan[`"'\s]+$token\b" -and $_.ProcessId -notin $ids })
        } else {
            $other = @($processes | Where-Object { $_.Name -eq 'php-cgi.exe' -and $_.CommandLine -match ":$($role.Port)\b" -and $_.ProcessId -notin $ids })
        }
        $bound = @($listeners | Where-Object { $_.LocalPort -eq $role.Port })
        $addresses = @('127.0.0.1')
        if ($role.Name -eq 'nginx' -and (Test-Path "$StateRoot\integrated.conf")) {
            $addresses += (Read-PhantomJson "$StateRoot\node.json").Gateway
        }
        $foreign = @($bound | Where-Object { $_.OwningProcess -notin $ids -or $_.LocalAddress -notin $addresses })
        $status = 'Stopped'
        if ($foreign.Count -or $other.Count) { $status = 'Unmanaged' }
        elseif ($owned.Count) {
            $status = 'Managed'
            if ($role.Port -and $bound.Count -ne $addresses.Count) { $status = 'Starting' }
        }
        [pscustomobject]@{Name=$role.Name; Status=$status; Id=$owned.ProcessId; Role=$role; Record=$rec}
    }
}
function Get-PanelHealth($Layout,$StateRoot) {
    $roles = @(Get-PanelInventory $Layout $StateRoot)
    $http = Test-PhantomPanel
    $beats = $null
    if ($http -and !(Test-PhantomAdmin) -and !@($roles | Where-Object Status -ne Managed).Count) {
        Push-Location $Layout.PanelRoot
        try { $out = & "$($Layout.LocalRoot)\php\php.exe" "$PSScriptRoot\..\provision\health.php" $Layout.PanelRoot 2>$null } finally { Pop-Location }
        if (!$LASTEXITCODE) { $beats = ($out -join '') | ConvertFrom-Json }
    }
    $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    $since = Read-PhantomJson "$StateRoot\since.json"
    $ok = $true
    foreach ($key in 'Worker','Scheduler') {
        if (!$beats.$key -or $beats.$key -lt ($now-150) -or $beats.$key -gt $now+2 -or $beats.$key -lt $since.$key) { $ok=$false }
    }
    [pscustomobject]@{
        HTTP=$http; Heartbeats=$beats; Ready=($http -and $ok -and (Test-Supervisor $StateRoot))
        Roles=@($roles | Select-Object Name,Status,Id)
    }
}
function Test-Supervisor($StateRoot) {
    $file = "$StateRoot\supervisor.lock"
    if (!(Test-Path $file)) { return $false }
    try { $handle=Enter-PhantomLock $file; $handle.Dispose(); return $false } catch { return $true }
}
function Move-PanelLog($File) {
    if ((Test-Path $File) -and (Get-Item $File).Length -gt 2MB) {
        for ($i=3; $i -ge 1; $i--) {
            $from = if ($i -eq 1) { $File } else { "$File.$($i-1)" }
            if (Test-Path $from) { Move-Item -LiteralPath $from -Destination "$File.$i" -Force }
        }
    }
}
function Start-PanelRole($Role,$StateRoot) {
    $base = "$StateRoot\logs\$($Role.Name)"
    Move-PanelLog "$base.out.log"
    Move-PanelLog "$base.err.log"
    if ($Role.Name -eq 'nginx') {
        $check = Start-Process $Role.Exe -WorkingDirectory $Role.Dir -ArgumentList "-t $($Role.Arguments)" -Wait -PassThru -WindowStyle Hidden -RedirectStandardError "$base.test.log"
        if ($check.ExitCode) { throw 'nginx configuration test failed.' }
    }
    if ($Role.Name -in 'worker','scheduler') {
        $since = Read-PhantomJson "$StateRoot\since.json"
        if (!$since) { $since=[pscustomobject]@{worker=0;scheduler=0} }
        $since.($Role.Name)=[DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
        Write-PhantomJson "$StateRoot\since.json" $since
    }
    $p = Start-Process $Role.Exe -ArgumentList $Role.Arguments -WorkingDirectory $Role.Dir -WindowStyle Hidden -PassThru -RedirectStandardOutput "$base.out.log" -RedirectStandardError "$base.err.log"
    $proc = Get-CimInstance Win32_Process -Filter "ProcessId=$($p.Id)"
    if (!$proc -or $p.HasExited -or $proc.ExecutablePath -ne $Role.Exe -or (Get-RoleArguments $proc) -cne $Role.Arguments.Replace('"','')) {
        throw "Cannot verify $($Role.Name) after launch."
    }
    Write-PhantomJson "$StateRoot\$($Role.Name).json" @{
        Id=$p.Id; Exe=$Role.Exe; Born=$proc.CreationDate.ToUniversalTime().Ticks.ToString(); Arguments=(Get-RoleArguments $proc)
    }
}
function Stop-PanelRoles($Layout,$StateRoot) {
    $list = @(Get-PanelInventory $Layout $StateRoot)
    if (@($list | Where-Object Status -eq Unmanaged).Count) { throw 'Unmanaged processes detected. Complete manual handover first.' }
    foreach ($name in 'worker','scheduler','nginx','cgi18083','cgi18084','cgi18085','cgi18086') {
        $entry = $list | Where-Object Name -eq $name
        if (!$entry.Id) { continue }
        $proc = Get-Process -Id $entry.Id -ErrorAction SilentlyContinue
        if (!$proc) { continue }
        $null = $proc.Handle
        if (!(Test-PanelIdentity $entry.Record (Get-CimInstance Win32_Process -Filter "ProcessId=$($entry.Id)"))) { throw "Ownership changed for $name" }
        if ($name -eq 'worker') {
            Push-Location $entry.Role.Dir
            try { & $entry.Role.Exe artisan queue:restart | Out-Null; if ($LASTEXITCODE) { throw 'Queue drain failed' } }
            finally { Pop-Location }
        } elseif ($name -eq 'nginx') {
            if ([int](Get-Content "$($entry.Role.Dir)\logs\nginx.pid" -Raw) -ne $entry.Id) { throw 'nginx pid mismatch' }
            $quit = Start-Process $entry.Role.Exe -WorkingDirectory $entry.Role.Dir -ArgumentList "$($entry.Role.Arguments) -s quit" -WindowStyle Hidden -Wait -PassThru
            if ($quit.ExitCode) { throw 'nginx quit failed' }
        } else {
            # Windows PHP lacks POSIX signals. Wait for scheduler children / FastCGI connections to drain.
            $deadline = [datetime]::UtcNow.AddSeconds(90)
            do {
                $busy = if ($name -eq 'scheduler') { Get-CimInstance Win32_Process -Filter "ParentProcessId=$($entry.Id) AND Name <> 'conhost.exe'" }
                        else { Get-NetTCPConnection | Where-Object { $_.OwningProcess -eq $entry.Id -and $_.State -in 'Established','CloseWait' } }
                if ($busy) { Start-Sleep -Milliseconds 500 }
            } while ($busy -and [datetime]::UtcNow -lt $deadline)
            if ($busy) { throw "Drain timeout for $name" }
            if (!$proc.HasExited) { $proc.Kill() }
        }
        if (!$proc.WaitForExit(95000)) { throw "Timeout waiting for $name. Stop aborted." }
    }
}
function Invoke-PanelSupervisor($Layout,$StateRoot) {
    if (Test-PhantomAdmin) { throw 'Panel must run without elevation.' }
    $lock = Enter-PhantomLock "$StateRoot\supervisor.lock"
    $attempts = @{}
    $log = "$StateRoot\logs\supervisor.log"
    try {
        while ($true) {
            Move-PanelLog $log
            if (Test-Path "$StateRoot\stop.request") {
                Stop-PanelRoles $Layout $StateRoot
                Remove-Item -LiteralPath "$StateRoot\stop.request"
                return
            }
            $list = @(Get-PanelInventory $Layout $StateRoot)
            if (@($list | Where-Object Status -eq Unmanaged).Count) { throw 'Unmanaged roles or conflicting listeners detected.' }
            foreach ($entry in $list) {
                if ($entry.Status -ne 'Stopped') { continue }
                $name = $entry.Name
                $recent = @($attempts[$name] | Where-Object { $_ -gt [datetime]::UtcNow.AddMinutes(-5) })
                if ($recent.Count -ge 3) { throw "Restart limit reached for $name." }
                $attempts[$name] = $recent + @([datetime]::UtcNow)
                try { Start-PanelRole $entry.Role $StateRoot; Add-Content $log "$(Get-Date -Format o) started $name" }
                catch { Add-Content $log "$(Get-Date -Format o) failed $name"; break }
            }
            Start-Sleep 3
        }
    } catch { Add-Content $log "$(Get-Date -Format o) $($_.Exception.Message)"; throw }
    finally { $lock.Dispose() }
}
function Start-ManagedPanel($Layout,$StateRoot) {
    if (Test-PhantomAdmin) { throw 'Use a non-elevated shell for Panel.' }
    if (!(Test-Path "$StateRoot\panel.ready")) { throw 'Run Install-Phantom.ps1 -Mode Existing -Stage Panel first.' }
    if (!(Test-Supervisor $StateRoot)) {
        if (@(Get-PanelInventory $Layout $StateRoot | Where-Object Status -eq 'Unmanaged').Count) { throw 'Unmanaged Panel detected. Stop it with its existing launcher before handover.' }
        if (Test-Path "$StateRoot\stop.request") { throw 'Previous shutdown incomplete. Retry Stop first.' }
        $supervisor = Start-Process (Get-Process -Id $PID).Path -ArgumentList "-NoProfile -NonInteractive -File `"$PSScriptRoot\..\Supervisor.ps1`" -StateRoot `"$StateRoot`"" -WindowStyle Hidden -PassThru
    }
    $end = [datetime]::UtcNow.AddSeconds(150)
    do {
        if ($supervisor -and $supervisor.HasExited) { throw 'Supervisor exited. Check Logs.' }
        $health = Get-PanelHealth $Layout $StateRoot
        if ($health.Ready) { return $health }
        Start-Sleep 4
    } while ([datetime]::UtcNow -lt $end)
    throw 'Panel readiness timed out. Check Status and Logs.'
}
function Stop-ManagedPanel($Layout,$StateRoot) {
    if (Test-PhantomAdmin) { throw 'Use a non-elevated shell for Panel.' }
    if (!(Test-Supervisor $StateRoot)) {
        Stop-PanelRoles $Layout $StateRoot
        if (Test-Path "$StateRoot\stop.request") { Remove-Item -LiteralPath "$StateRoot\stop.request" }
        return
    }
    [IO.File]::WriteAllText("$StateRoot\stop.request",'stop')
    $finish = [datetime]::UtcNow.AddMinutes(5)
    while ((Test-Supervisor $StateRoot) -and [datetime]::UtcNow -lt $finish) { Start-Sleep 2 }
    if ((Test-Path "$StateRoot\stop.request") -or (Test-Supervisor $StateRoot)) { throw 'Panel shutdown incomplete. Check Logs.' }
}
Export-ModuleMember -Function Get-PanelHealth,Start-ManagedPanel,Stop-ManagedPanel,Invoke-PanelSupervisor,Get-PanelInventory
