$script:FreshPanelOrigin = 'https://github.com/PWindows/Phantom-Panel.git'
# Win32_OperatingSystem.OperatingSystemSKU (PRODUCT_* constants from winnt.h)
# for Hyper-V-capable Windows 10 (1809+) and Windows 11 x64 client editions (excluding Home, S, and SE).
$script:MinimumFreshBuild = 17763
$script:SupportedFreshSkus = [int[]]@(
    4,   # PRODUCT_ENTERPRISE
    27,  # PRODUCT_ENTERPRISE_N
    48,  # PRODUCT_PROFESSIONAL
    49,  # PRODUCT_PROFESSIONAL_N
    72,  # PRODUCT_ENTERPRISE_EVALUATION
    84,  # PRODUCT_ENTERPRISE_N_EVALUATION
    121, # PRODUCT_EDUCATION
    122, # PRODUCT_EDUCATION_N
    125, # PRODUCT_ENTERPRISE_S (LTSC)
    126, # PRODUCT_ENTERPRISE_S_N (LTSC N)
    129, # PRODUCT_ENTERPRISE_S_EVALUATION (LTSC Eval)
    130, # PRODUCT_ENTERPRISE_S_N_EVALUATION (LTSC N Eval)
    138, # PRODUCT_PRO_SINGLE_LANGUAGE
    139, # PRODUCT_PRO_CHINA
    140, # PRODUCT_ENTERPRISE_SUBSCRIPTION
    141, # PRODUCT_ENTERPRISE_SUBSCRIPTION_N
    161, # PRODUCT_PRO_WORKSTATION
    162, # PRODUCT_PRO_WORKSTATION_N
    164, # PRODUCT_PRO_FOR_EDUCATION
    165, # PRODUCT_PRO_FOR_EDUCATION_N
    171, # PRODUCT_ENTERPRISEG
    172, # PRODUCT_ENTERPRISEGN
    175, # PRODUCT_SERVERRDSH (Enterprise multi-session)
    188, # PRODUCT_IOTENTERPRISE
    191, # PRODUCT_IOTENTERPRISES (IoT Enterprise LTSC)
    205, # PRODUCT_IOTENTERPRISESK (IoT Enterprise LTSC Subscription)
    206, # PRODUCT_IOTENTERPRISEK (IoT Enterprise Subscription)
    207  # PRODUCT_IOTENTERPRISESEVAL (IoT Enterprise LTSC Eval)
)

function Test-FreshSupportedOS {
    param($OperatingSystem)

    if ($null -eq $OperatingSystem -or
        [int]$OperatingSystem.BuildNumber -lt $script:MinimumFreshBuild -or
        [int]$OperatingSystem.ProductType -ne 1) {
        return $false
    }
    $sku = $OperatingSystem.OperatingSystemSKU
    if ($null -ne $sku -and [int]$sku -in $script:SupportedFreshSkus) {
        return $true
    }
    return $false
}

function Write-FreshFile {
    param([string]$Path, [string]$Content)

    $temporary = "$Path.$([guid]::NewGuid().ToString('N')).tmp"
    [IO.File]::WriteAllText($temporary, $Content, [Text.UTF8Encoding]::new($false))
    try {
        if ([IO.File]::Exists($Path)) {
            [IO.File]::Replace($temporary, $Path, [NullString]::Value)
        } else {
            [IO.File]::Move($temporary, $Path)
        }
    } finally {
        if ([IO.File]::Exists($temporary)) { [IO.File]::Delete($temporary) }
    }
}

function Invoke-FreshCommand {
    param([string]$Program, [string[]]$Arguments, [string]$Operation)

    & $Program @Arguments | Out-Host
    if ($LASTEXITCODE -ne 0) { throw "$Operation failed with exit code $LASTEXITCODE." }
}

function Get-FreshPackages {
    param([string]$ManifestPath)

    $requirements = [ordered]@{
        Php = '^https://(?:windows\.php\.net/downloads/(?:releases/)?|downloads\.php\.net/~windows/releases/)(?:archives/)?php-8\.4\.\d+-nts-Win32-vs\d+-x64\.zip$'
        Nginx = '^https://nginx\.org/download/nginx-\d+\.\d+\.\d+\.zip$'
        Node = '^https://nodejs\.org/(?:dist|download/release)/v(24\.\d+\.\d+)/node-v\1-win-x64\.(?:zip|7z)$'
        Composer = '^https://getcomposer\.org/download/2\.\d+\.\d+/composer\.phar$'
        Yarn = '^https://github\.com/yarnpkg/yarn/releases/download/v(1\.22\.\d+)/yarn-v\1\.tar\.gz$'
        VcRuntime = '^https://download\.visualstudio\.microsoft\.com/download/pr/[0-9a-f-]{36}/[0-9A-F]{64}/VC_redist\.x64\.exe$'
    }
    if (-not [IO.File]::Exists($ManifestPath)) {
        $ManifestPath = Join-Path $PSScriptRoot '../templates/fresh-packages.json'
    }
    $manifest = Get-Content -LiteralPath $ManifestPath -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
    $result = [ordered]@{}
    foreach ($name in $requirements.Keys) {
        $entry = $manifest.PSObject.Properties[$name]
        if ($null -eq $entry -or $entry.Value.Uri -cnotmatch $requirements[$name] -or
            $entry.Value.Sha256 -notmatch '^[A-Fa-f0-9]{64}$') {
            throw "Invalid or missing publisher URL or SHA256 for $name in $ManifestPath."
        }
        $uri = [uri]$entry.Value.Uri
        $result[$name] = [pscustomobject]@{
            Uri = $uri.AbsoluteUri
            Sha256 = $entry.Value.Sha256.ToUpperInvariant()
            FileName = [IO.Path]::GetFileName($uri.AbsolutePath)
        }
    }
    return $result
}

function Get-FreshPackageFile {
    param($Package, [string]$Cache)

    $path = Join-Path $Cache "$($Package.Sha256)-$($Package.FileName)"
    Assert-FreshOrdinaryPath $path
    if (-not [IO.File]::Exists($path)) {
        $temporary = "$path.$([guid]::NewGuid().ToString('N')).tmp"
        try {
            Invoke-WebRequest -Uri $Package.Uri -UseBasicParsing -OutFile $temporary -ErrorAction Stop
            if ((Get-FileHash -LiteralPath $temporary -Algorithm SHA256 -ErrorAction Stop).Hash -ne $Package.Sha256) {
                throw "Publisher checksum verification failed for $($Package.FileName)."
            }
            [IO.File]::Move($temporary, $path)
        } finally {
            if ([IO.File]::Exists($temporary)) { [IO.File]::Delete($temporary) }
        }
    }
    if ((Get-FileHash -LiteralPath $path -Algorithm SHA256 -ErrorAction Stop).Hash -ne $Package.Sha256) {
        throw "Cached package checksum verification failed for $($Package.FileName)."
    }
    return $path
}

function Assert-FreshOrdinaryPath {
    param([string]$Path)

    $current = [IO.Path]::GetFullPath($Path)
    while ($current) {
        if (Test-Path -LiteralPath $current) {
            $item = Get-Item -LiteralPath $current -Force -ErrorAction Stop
            if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) {
                throw "Fresh installation refuses to write through a reparse point at $current."
            }
        }
        $current = [IO.Path]::GetDirectoryName($current)
    }
}

function Expand-FreshPackage {
    param(
        $Package, [string]$Cache, [string]$Destination,
        [string]$Executable, [string]$ArchiveRoot
    )

    Assert-FreshOrdinaryPath $Destination
    $marker = Join-Path $Destination '.phantom-package-sha256'
    if (Test-Path -LiteralPath $Destination) {
        if (-not [IO.File]::Exists($marker) -or
            [IO.File]::ReadAllText($marker) -ne $Package.Sha256 -or
            -not [IO.File]::Exists((Join-Path $Destination $Executable))) {
            throw "Fresh package destination has an ownership or package mismatch at $Destination."
        }
        return
    }

    $archive = Get-FreshPackageFile $Package $Cache
    # Extract under the destination parent so promotion is a same-volume directory move.
    $parent = Split-Path -Path $Destination -Parent
    $stage = Join-Path $parent ".phantom-extract-$([guid]::NewGuid().ToString('N'))"
    $null = [IO.Directory]::CreateDirectory($stage)
    try {
        if ($Package.FileName -match '\.(?:7z|tar\.gz)$') {
            $tarExe = (Get-Command tar.exe -CommandType Application -ErrorAction Stop).Source
            Invoke-FreshCommand $tarExe @('-xf', $archive, '-C', $stage) "Extracting $($Package.FileName)"
        } else {
            Add-Type -AssemblyName System.IO.Compression.FileSystem -ErrorAction Stop
            [IO.Compression.ZipFile]::ExtractToDirectory($archive, $stage)
        }
        $content = $stage
        if ($ArchiveRoot) { $content = Join-Path $stage $ArchiveRoot }
        $exe = Join-Path $content $Executable
        Assert-FreshOrdinaryPath $exe
        if (-not [IO.File]::Exists($exe)) { throw "Verified archive did not contain $Executable." }
        Write-FreshFile (Join-Path $content '.phantom-package-sha256') $Package.Sha256
        [IO.Directory]::Move($content, $Destination)
    } finally {
        if ([IO.Directory]::Exists($stage)) { [IO.Directory]::Delete($stage, $true) }
    }
}

function Initialize-FreshWindowsTools {
    param($VcPackage, [string]$Cache)

    $vc = Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\VisualStudio\14.0\VC\Runtimes\x64' -ErrorAction SilentlyContinue
    $sshPath = Join-Path $env:WINDIR 'System32/OpenSSH/ssh.exe'
    if ($vc.Installed -eq 1 -and [IO.File]::Exists($sshPath)) { return }

    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = [Security.Principal.WindowsPrincipal]::new($identity)
    if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        throw 'Fresh requires Windows OpenSSH Client and the x64 Microsoft Visual C++ runtime. Run the prerequisite installation from an elevated PowerShell or install both Windows prerequisites before resuming.'
    }
    if ($vc.Installed -ne 1) {
        $installer = Get-FreshPackageFile $VcPackage $Cache
        $signature = Get-AuthenticodeSignature -LiteralPath $installer
        if ($signature.Status -ne 'Valid' -or $signature.SignerCertificate.Subject -notmatch '(?:^|,\s*)O=Microsoft Corporation(?:,|$)') {
            throw 'Visual C++ runtime package must have a valid Microsoft Authenticode signature.'
        }
        $process = Start-Process -FilePath $installer -ArgumentList '/install', '/quiet', '/norestart' -WindowStyle Hidden -Wait -PassThru
        if ($process.ExitCode -in 1641,3010) { throw 'Restart Windows and resume Fresh installation.' }
        if ($process.ExitCode -ne 0) { throw "Visual C++ runtime installer returned $($process.ExitCode)." }
    }
    if (-not [IO.File]::Exists($sshPath)) {
        $result = Add-WindowsCapability -Online -Name 'OpenSSH.Client~~~~0.0.1.0' -ErrorAction Stop
        if ($result.RestartNeeded -or -not [IO.File]::Exists($sshPath)) {
            throw 'Restart Windows and resume Fresh installation to finish OpenSSH Client setup.'
        }
    }
    throw 'The Windows prerequisites are installed. Resume Fresh from a non-elevated PowerShell to build the Panel.'
}

function Set-FreshPanelEnvironment {
    param([string]$EnvironmentFile, [System.Collections.IDictionary]$Values)

    $content = [IO.File]::ReadAllText($EnvironmentFile)
    foreach ($key in $Values.Keys) {
        $pattern = '(?m)^' + [regex]::Escape($key) + '=[^\r\n]*'
        $line = "$key=$($Values[$key])"
        if ([regex]::IsMatch($content, $pattern)) {
            $content = [regex]::Replace($content, $pattern, $line)
        } else {
            $content = $content.TrimEnd() + [Environment]::NewLine + $line + [Environment]::NewLine
        }
    }
    Write-FreshFile $EnvironmentFile $content
}

function Set-FreshCheckpoint {
    param($State, [string]$StateFile, [string]$Step)

    if ($Step -notin $State.Completed) { $State.Completed = @($State.Completed) + @($Step) }
    Write-FreshFile $StateFile ($State | ConvertTo-Json -Depth 8)
}

function Initialize-FreshOwnedDirectory {
    param([string]$Directory, [string]$OwnerId)

    Assert-FreshOrdinaryPath $Directory
    $marker = Join-Path $Directory '.phantom-fresh-id'
    if (-not [IO.Directory]::Exists($Directory)) {
        $temporary = "$Directory.phantom-$([guid]::NewGuid().ToString('N'))"
        $null = [IO.Directory]::CreateDirectory($temporary)
        try {
            Write-FreshFile (Join-Path $temporary '.phantom-fresh-id') $OwnerId
            [IO.Directory]::Move($temporary, $Directory)
        } finally {
            if ([IO.Directory]::Exists($temporary)) { [IO.Directory]::Delete($temporary, $true) }
        }
    }
    if (-not [IO.File]::Exists($marker) -or [IO.File]::ReadAllText($marker) -ne $OwnerId) {
        throw "Fresh directory has an ownership mismatch at $Directory."
    }
}

function Initialize-FreshPanelSource {
    param([string]$Git, [string]$Panel, $State, [string]$StateFile)

    Initialize-FreshOwnedDirectory $Panel $State.Id
    if (-not $State.Commit) {
        $reference = & $Git ls-remote --exit-code $script:FreshPanelOrigin refs/heads/main
        if ($LASTEXITCODE -ne 0 -or $reference -notmatch '^([a-f0-9]{40})\s+refs/heads/main$') {
            throw 'Git could not resolve the authorized Phantom Panel repository main branch.'
        }
        $State.Commit = $Matches[1]
        Set-FreshCheckpoint $State $StateFile 'CommitResolved'
    }
    if ('Source' -notin $State.Completed) {
        Invoke-FreshCommand $Git @('-C', $Panel, 'init', '--quiet') 'Initializing Fresh Panel checkout'
        Invoke-FreshCommand $Git @('-C', $Panel, 'fetch', '--no-tags', '--depth=1', $script:FreshPanelOrigin, $State.Commit) 'Fetching pinned Panel source'
        Invoke-FreshCommand $Git @('-C', $Panel, 'checkout', '--quiet', '--detach', $State.Commit) 'Checking out pinned Panel source'
        Set-FreshCheckpoint $State $StateFile 'Source'
    }
    $actual = & $Git -C $Panel rev-parse --verify HEAD
    if ($LASTEXITCODE -ne 0 -or $actual -cne $State.Commit) { throw 'Fresh Panel checkout does not match the recorded commit.' }
}

function Install-FreshPanel {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$InstallRoot,
        [Parameter(Mandatory)][string]$StateRoot
    )

    $os = Get-CimInstance Win32_OperatingSystem -ErrorAction Stop
    if (-not [Environment]::Is64BitProcess -or $env:PROCESSOR_ARCHITECTURE -ne 'AMD64' -or
        -not (Test-FreshSupportedOS $os)) {
        throw 'Fresh requires a Hyper-V-capable Windows 10 (build 17763+/1809+) or Windows 11 x64 edition (Pro, Pro for Workstations, Pro Education, Education, Enterprise, Enterprise LTSC, Enterprise multi-session, or IoT Enterprise; N and Evaluation variants supported) and a 64-bit PowerShell session.'
    }

    $InstallRoot = [IO.Path]::GetFullPath($InstallRoot)
    $StateRoot = [IO.Path]::GetFullPath($StateRoot)
    Assert-FreshOrdinaryPath $InstallRoot
    Assert-FreshOrdinaryPath $StateRoot
    $packages = Get-FreshPackages (Join-Path $StateRoot 'fresh-packages.json')
    $packageFingerprint = $packages | ConvertTo-Json -Depth 4 -Compress
    $git = (Get-Command git.exe -CommandType Application -ErrorAction Stop).Source
    $stateFile = Join-Path $StateRoot 'fresh-panel.json'
    $panel = Join-Path $InstallRoot 'Panel'
    $local = Join-Path $InstallRoot 'Local'
    $cache = Join-Path $StateRoot 'fresh-cache'
    foreach ($path in $stateFile, $panel, $local, $cache) { Assert-FreshOrdinaryPath $path }

    $probe = Join-Path ([IO.Path]::GetTempPath()) "phantom-symlink-$([guid]::NewGuid().ToString('N'))"
    try {
        [IO.Directory]::CreateDirectory("$probe-target") | Out-Null
        New-Item -ItemType SymbolicLink -Path $probe -Target "$probe-target" -ErrorAction Stop | Out-Null
    } catch {
        throw 'Symbolic link creation failed. Enable Developer Mode (Settings > System > For developers) or run from an elevated shell, then resume.'
    } finally {
        if ([IO.Directory]::Exists($probe)) { [IO.Directory]::Delete($probe) }
        if ([IO.Directory]::Exists("$probe-target")) { [IO.Directory]::Delete("$probe-target") }
    }

    $lockPath = Join-Path $StateRoot 'fresh-panel.lock'
    Assert-FreshOrdinaryPath $lockPath
    $lock = [IO.File]::Open($lockPath, [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
    try {
        if ([IO.File]::Exists($stateFile)) {
            $state = Get-Content -LiteralPath $stateFile -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
            if ($state.Schema -ne 1 -or $state.Id -notmatch '^[a-f0-9]{32}$' -or
                $state.InstallRoot -ne $InstallRoot -or $state.Packages -cne $packageFingerprint) {
                throw 'Fresh installation root or package manifest differs from the recorded installation.'
            }
            if ($state.Commit -and $state.Commit -cnotmatch '^[a-f0-9]{40}$') { throw 'Fresh checkpoint contains an invalid commit.' }
        } else {
            if ((Test-Path -LiteralPath $panel) -or (Test-Path -LiteralPath $local)) {
                throw 'Fresh detected existing Panel or Local installation directories.'
            }
            $state = [pscustomobject]@{
                Schema = 1
                Id = [guid]::NewGuid().ToString('N')
                InstallRoot = $InstallRoot
                Packages = $packageFingerprint
                Commit = $null
                Completed = @()
            }
            Set-FreshCheckpoint $state $stateFile 'Claimed'
        }

        $null = [IO.Directory]::CreateDirectory($cache)
        Initialize-FreshWindowsTools $packages.VcRuntime $cache
        $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
        if (([Security.Principal.WindowsPrincipal]::new($identity)).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
            throw 'Run the Fresh Panel build from a non-elevated PowerShell.'
        }
        Initialize-FreshOwnedDirectory $local $state.Id
        Initialize-FreshPanelSource $git $panel $state $stateFile

        $phpRoot = Join-Path $local 'php'
        $nodeRoot = Join-Path $local 'node'
        $yarnRoot = Join-Path $local 'yarn'
        Expand-FreshPackage $packages.Php $cache $phpRoot 'php.exe'
        Expand-FreshPackage $packages.Nginx $cache (Join-Path $local 'nginx') 'nginx.exe' ([IO.Path]::GetFileNameWithoutExtension($packages.Nginx.FileName))
        Expand-FreshPackage $packages.Node $cache $nodeRoot 'node.exe' ([IO.Path]::GetFileNameWithoutExtension($packages.Node.FileName))
        Expand-FreshPackage $packages.Yarn $cache $yarnRoot 'bin/yarn.js' ($packages.Yarn.FileName -replace '\.tar\.gz$', '')
        $composer = Get-FreshPackageFile $packages.Composer $cache

        $php = Join-Path $phpRoot 'php.exe'
        $phpIni = Join-Path $phpRoot 'php.ini'
        if ('PhpConfigured' -notin $state.Completed) {
            # The launcher invokes FastCGI without an explicit php.ini parameter.
            $ext = (Join-Path $phpRoot 'ext').Replace('\', '/')
            $extensions = @('curl', 'fileinfo', 'gd', 'intl', 'mbstring', 'openssl', 'pdo_sqlite', 'sqlite3', 'zip', 'sodium')
            $ini = @("extension_dir=$([char]34)$ext$([char]34)", 'cgi.fix_pathinfo=0') + @($extensions | ForEach-Object { "extension=$_" })
            Write-FreshFile $phpIni ($ini -join [Environment]::NewLine)
            Set-FreshCheckpoint $state $stateFile 'PhpConfigured'
        }
        $node = Join-Path $nodeRoot 'node.exe'
        $yarn = Join-Path $yarnRoot 'bin/yarn.js'
        $environmentFile = Join-Path $panel '.env'
        $database = Join-Path $panel 'database/database.sqlite'
        foreach ($path in $php, $phpIni, $node, $yarn, $environmentFile, $database) { Assert-FreshOrdinaryPath $path }

        $oldPath = $env:PATH
        Push-Location -LiteralPath $panel
        try {
            $env:PATH = "$phpRoot;$nodeRoot;$oldPath"
            if ('Dependencies' -notin $state.Completed) {
                Invoke-FreshCommand $php @($composer, 'install', '--no-dev', '--prefer-dist', '--no-interaction', '--optimize-autoloader') 'Installing locked Composer dependencies'
                Invoke-FreshCommand $node @($yarn, 'install', '--frozen-lockfile', '--non-interactive') 'Installing locked Yarn dependencies'
                Invoke-FreshCommand $node @($yarn, 'build') 'Building Panel assets'
                Set-FreshCheckpoint $state $stateFile 'Dependencies'
            }
            if ('Environment' -notin $state.Completed) {
                if (-not [IO.File]::Exists($environmentFile)) {
                    [IO.File]::Copy((Join-Path $panel '.env.example'), $environmentFile, $false)
                }
                Set-FreshPanelEnvironment $environmentFile ([ordered]@{
                    APP_ENV = 'production'; APP_DEBUG = 'false'; APP_URL = 'http://127.0.0.1:18080'
                    APP_INSTALLED = 'false'; DB_CONNECTION = 'sqlite'; QUEUE_CONNECTION = 'database'
                    SESSION_DRIVER = 'file'; CACHE_STORE = 'file'
                })
                if (-not [IO.File]::Exists($database)) {
                    $newDatabase = [IO.File]::Open($database, [IO.FileMode]::CreateNew)
                    $newDatabase.Dispose()
                }
                Invoke-FreshCommand $php @('artisan', 'p:environment:setup', '--url=http://127.0.0.1:18080', '--no-interaction') 'Configuring Fresh Panel environment'
                Invoke-FreshCommand $php @('artisan', 'p:environment:preflight', '--with-database', '--no-interaction') 'Checking Fresh Panel platform and database'
                Set-FreshCheckpoint $state $stateFile 'Environment'
            }
            if ('Migrated' -notin $state.Completed) {
                Invoke-FreshCommand $php @('artisan', 'migrate', '--force', '--seed', '--no-interaction') 'Migrating and seeding Fresh Panel database'
                Set-FreshCheckpoint $state $stateFile 'Migrated'
            }
            if ('AdminCreated' -notin $state.Completed) {
                # Check for an administrator after interruptions without reading password hashes or displaying user data.
                $probe = @'
require 'vendor/autoload.php';
$app = require 'bootstrap/app.php';
$app->make(Illuminate\Contracts\Console\Kernel::class)->bootstrap();
echo App\Models\User::query()->cursor()->contains(
    static fn (App\Models\User $user): bool => $user->isRootAdmin()
) ? '1' : '0';
'@
                $encoded = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($probe))
                $adminCount = & $php -r "eval(base64_decode('$encoded'));"
                if ($LASTEXITCODE -ne 0 -or $adminCount -notmatch '^\d+$') { throw 'Cannot verify the Fresh Panel administrator state.' }
                if ([int]$adminCount -eq 0) {
                    Invoke-FreshCommand $php @('artisan', 'p:user:make', '--admin=1') 'Creating the Fresh Panel administrator'
                }
                Set-FreshCheckpoint $state $stateFile 'AdminCreated'
            }
            if (-not [IO.Directory]::Exists((Join-Path $panel 'public/storage'))) {
                Invoke-FreshCommand $php @('artisan', 'storage:link', '--no-interaction') 'Creating public storage link'
            }
            if (-not [IO.File]::Exists((Join-Path $panel 'public/build/manifest.json')) -or
                -not [IO.Directory]::Exists((Join-Path $panel 'public/storage'))) {
                throw 'Fresh Panel asset manifest or public storage link is missing.'
            }
            if ('Healthy' -notin $state.Completed) {
                Set-FreshPanelEnvironment $environmentFile ([ordered]@{ APP_INSTALLED = 'true' })
                try {
                    Invoke-FreshCommand $php @('artisan', 'p:environment:health', '--no-interaction') 'Checking Fresh Panel health'
                } catch {
                    Set-FreshPanelEnvironment $environmentFile ([ordered]@{ APP_INSTALLED = 'false' })
                    throw
                }
                Set-FreshCheckpoint $state $stateFile 'Healthy'
            }
        } finally {
            $env:PATH = $oldPath
            Pop-Location
        }
        [pscustomobject]@{ PanelRoot = $panel; LocalRoot = $local; PanelCommit = $state.Commit }
    } finally {
        $lock.Dispose()
    }
}

Export-ModuleMember -Function Install-FreshPanel
