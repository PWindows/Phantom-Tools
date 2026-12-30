$ErrorActionPreference = 'Stop'
function Test-PhantomAdmin {
    $principal = [Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent())
    $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}
function Initialize-PhantomState([string]$Path) {
    $user = [Security.Principal.WindowsIdentity]::GetCurrent().User
    $allowed = @($user.Value,'S-1-5-18','S-1-5-32-544')
    if (!(Test-Path -LiteralPath $Path)) {
        $acl = [Security.AccessControl.DirectorySecurity]::new()
        $acl.SetAccessRuleProtection($true,$false)
        $acl.SetOwner($user)
        foreach ($sid in $allowed) {
            $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new(
                [Security.Principal.SecurityIdentifier]::new($sid),'FullControl','ContainerInherit,ObjectInherit','None','Allow'))
        }
        $dir = [IO.DirectoryInfo]::new($Path)
        if ($PSVersionTable.PSVersion.Major -ge 7) { [IO.FileSystemAclExtensions]::Create($dir,$acl) }
        else { $dir.Create($acl) }
    }
    $item = Get-Item -LiteralPath $Path -Force
    $acl = Get-Acl -LiteralPath $Path
    $rules = $acl.GetAccessRules($true,$true,[Security.Principal.SecurityIdentifier])
    if (!$item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -or
        !$acl.AreAccessRulesProtected -or $acl.GetOwner([Security.Principal.SecurityIdentifier]).Value -notin $allowed -or
        @($rules | Where-Object { $_.IdentityReference.Value -notin $allowed }).Count) {
        throw "Untrusted state directory or permissions at $Path. No changes made to it."
    }
}
function Read-PhantomJson([string]$Path) {
    if (Test-Path -LiteralPath $Path) { Get-Content -Raw -LiteralPath $Path | ConvertFrom-Json }
}
function Write-PhantomJson([string]$Path,$Data) {
    $tmp = "$Path.$([guid]::NewGuid()).tmp"
    [IO.File]::WriteAllText($tmp,($Data | ConvertTo-Json -Depth 12))
    if ([IO.File]::Exists($Path)) { [IO.File]::Replace($tmp,$Path,"$Path.previous") }
    else { [IO.File]::Move($tmp,$Path) }
}
function Get-PhantomLayout([string]$StateRoot) {
    $plan = Read-PhantomJson "$StateRoot\install.json"
    if ($plan) { return $plan }
    [pscustomobject]@{ Mode='Existing'; PanelRoot="$env:USERPROFILE\Phantom-Panel"; LocalRoot="$env:USERPROFILE\Phantom-Local" }
}
function Test-PhantomHttp([string]$Uri,[int]$Code) {
    $request = [Net.WebRequest]::Create($Uri)
    $request.Timeout = 4000
    $request.AllowAutoRedirect = $false
    $request.Proxy = $null
    $request.Accept = 'application/json'
    $response = $null
    try { $response = $request.GetResponse() }
    catch { $ex=$_.Exception; while ($ex -and !$ex.Response) { $ex=$ex.InnerException }; $response=$ex.Response; if (!$response) { return $false } }
    try { return [int]$response.StatusCode -eq $Code } finally { $response.Close() }
}
function Test-PhantomPanel {
    (Test-PhantomHttp 'http://127.0.0.1:18080/up' 200) -and
    (Test-PhantomHttp 'http://127.0.0.1:18080/api/remote/servers' 401)
}
function Enter-PhantomLock([string]$Path) {
    try { [IO.File]::Open($Path,'OpenOrCreate','ReadWrite','None') }
    catch { throw "Another operation holds $Path or access was denied." }
}
Export-ModuleMember -Function *-Phantom*
