$ErrorActionPreference='Stop'
Import-Module "$PSScriptRoot\Common.psm1"
Import-Module "$PSScriptRoot\Wings.psm1"
Import-Module "$PSScriptRoot\Membrane.psm1"
function Get-PhantomNodeList($Php) {
    $raw=& $Php artisan p:node:list --format=json --no-ansi
    if ($LASTEXITCODE) { throw 'Cannot list Panel nodes.' }
    ($raw -join '') | ConvertFrom-Json
}
function Get-PhantomPaper($StateRoot) {
    $egg="$StateRoot\egg-paper.yaml"
    $sha='E89BE26D0CB974340B42E3C43071B38FABC62DE683BCF054D34481BE258C2DBB'
    if (!(Test-Path $egg)) {
        $url='https://raw.githubusercontent.com/pelican-eggs/minecraft/47a5176e3cd6c32655142135ed4e234d2a36a1fc/java/paper/egg-paper.yaml'
        Invoke-WebRequest $url -UseBasicParsing -OutFile "$egg.part"
        if ((Get-FileHash "$egg.part").Hash -ne $sha) { throw 'Paper download checksum mismatch.' }
        [IO.File]::Move("$egg.part",$egg)
    }
    if ((Get-FileHash $egg).Hash -ne $sha) { throw 'Paper egg checksum mismatch.' }
    $egg
}
function Register-PhantomNode($Layout,$StateRoot) {
    if (Test-PhantomAdmin) { throw 'Run Panel registration without elevation.' }
    $node=Read-PhantomJson "$StateRoot\node.json"
    $budget=(Get-PhantomMemoryProfile $node.MemoryProfile).GameMiB
    $php="$($Layout.LocalRoot)\php\php.exe"
    $egg=Get-PhantomPaper $StateRoot
    $identity="$StateRoot\registration.json"
    $saved=Read-PhantomJson $identity
    $name='Phantom-Node-01'
    $address="http://$($node.Guest):8080"
    Push-Location $Layout.PanelRoot
    try {
        $list=@(Get-PhantomNodeList $php)
        $match=@($list | Where-Object { $_.name -eq $name -or ([uri]$_.host).Host -eq $node.Guest })
        if (!$saved) {
            if ($match.Count) { throw 'Unrecorded node name or address collision. Refusing adoption.' }
            & $php artisan p:node:make --no-interaction "--name=$name" --description=Private-Hyper-V "--fqdn=$($node.Guest)" --public=0 --scheme=http --proxy=0 --maintenance=0 "--maxMemory=$budget" --overallocateMemory=0 --maxDisk=32768 --overallocateDisk=0 --maxCpu=350 --overallocateCpu=0 --uploadSize=100 --daemonListeningPort=8080 --daemonConnectingPort=8080 --daemonSFTPPort=2022 "--daemonSFTPAlias=$($node.Guest)" --daemonBase=/var/lib/pelican/volumes
            if ($LASTEXITCODE) { throw 'Private node creation failed.' }
            $match=@(Get-PhantomNodeList $php | Where-Object { $_.name -eq $name -and $_.host -eq $address })
            if ($match.Count -ne 1 -or $match[0].uuid -in $list.uuid) { throw 'Cannot identify newly created node.' }
            $saved=@{Uuid=([guid]$match[0].uuid).ToString();VmId=$node.VmId}
            Write-PhantomJson $identity $saved
        }
        if ($match.Count -ne 1 -or $match[0].uuid -ne $saved.Uuid -or $match[0].host -ne $address -or $match[0].name -ne $name -or $saved.VmId -ne $node.VmId) { throw 'Node identity or address changed.' }
        $uuid=([guid]$saved.Uuid).ToString()
        & $php "$PSScriptRoot\..\provision\allocations.php" $Layout.PanelRoot $uuid $node.Guest $egg $budget
        if ($LASTEXITCODE) { throw 'Allocation reconciliation failed.' }
        $secret=& $php artisan p:node:configuration $uuid --format=json --no-ansi 2>$null
        if ($LASTEXITCODE -or !$secret) { throw 'Node configuration export failed.' }
        try { Send-PhantomConfig $StateRoot $uuid ($secret -join "`n") }
        finally { $secret=$null }
    } finally { Pop-Location }
}
function New-PhantomCallback($Layout,$StateRoot) {
    $node=Read-PhantomJson "$StateRoot\node.json"
    $nginx="$($Layout.LocalRoot)\nginx".Replace('\','/')
    $panel=$Layout.PanelRoot.Replace('\','/')
    $original=[IO.File]::ReadAllText("$nginx/conf/phantom.conf")
    $callback=[IO.File]::ReadAllText("$PSScriptRoot\..\templates\callback.conf").Replace('@NGINX@',$nginx).Replace('@PANEL@',$panel).Replace('@GUEST@',$node.Guest).Replace('@GATEWAY@',$node.Gateway)
    if ($original -notmatch 'upstream wings_php' -or $original -notmatch 'map \$request_uri \$php_pool' -or $original -notmatch '}\s*$') { throw 'Unexpected nginx layout.' }
    $original=$original.Replace('include mime.types;', "include `"$nginx/conf/mime.types`";").Replace('include fastcgi_params;', "include `"$nginx/conf/fastcgi_params`";")
    $merged=$original.Substring(0,$original.LastIndexOf('}'))+$callback+"}`n"
    $path="$StateRoot\integrated.conf"
    if (Test-Path $path) {
        if ([IO.File]::ReadAllText($path) -cne $merged) { throw 'Generated callback configuration drift.' }
        return
    }
    [IO.File]::WriteAllText("$path.new",$merged)
    $test=Start-Process "$nginx/nginx.exe" -WorkingDirectory $nginx -ArgumentList "-t -c `"$path.new`"" -Wait -PassThru -WindowStyle Hidden -RedirectStandardError "$StateRoot\logs\callback-test.log"
    if ($test.ExitCode) { throw 'Generated callback configuration failed nginx -t.' }
    [IO.File]::Move("$path.new",$path)
}
Export-ModuleMember -Function Register-PhantomNode,New-PhantomCallback
