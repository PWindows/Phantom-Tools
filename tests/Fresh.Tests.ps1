BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '../modules/Prerequisites.psm1') -Force
}

Describe 'Fresh Panel package verification' {
    It 'accepts pinned publisher packages and rejects an untrusted PHP source' {
        InModuleScope Prerequisites {
            $manifestPath = Join-Path $TestDrive 'fresh-packages.json'
            (Get-FreshPackages $manifestPath).Count | Should -Be 6
            $sha = 'A' * 64
            $manifest = @{
                Php = @{ Uri = 'https://downloads.php.net/~windows/releases/archives/php-8.4.29-nts-Win32-vs17-x64.zip'; Sha256 = $sha }
                Nginx = @{ Uri = 'https://nginx.org/download/nginx-1.31.11.zip'; Sha256 = $sha }
                Node = @{ Uri = 'https://nodejs.org/download/release/v24.22.3/node-v24.22.3-win-x64.zip'; Sha256 = $sha }
                Composer = @{ Uri = 'https://getcomposer.org/download/2.11.1/composer.phar'; Sha256 = $sha }
                Yarn = @{ Uri = 'https://github.com/yarnpkg/yarn/releases/download/v1.22.22/yarn-v1.22.22.tar.gz'; Sha256 = $sha }
                VcRuntime = @{ Uri = 'https://download.visualstudio.microsoft.com/download/pr/c1bd4f2c-3672-468e-8480-7ed419dbb641/90E48ADE404E4576D023ABFA374F323555F233982A8805EA9AC63DCA9491A16B/VC_redist.x64.exe'; Sha256 = $sha }
            }
            Write-FreshFile $manifestPath ($manifest | ConvertTo-Json)
            $packages = Get-FreshPackages $manifestPath
            $packages.Count | Should -Be 6
            $packages.Node.FileName | Should -Be 'node-v24.22.3-win-x64.zip'

            $manifest.Php.Uri = 'https://example.invalid/php-8.4.29-nts-Win32-vs17-x64.zip'
            Write-FreshFile $manifestPath ($manifest | ConvertTo-Json)
            { Get-FreshPackages $manifestPath } | Should -Throw '*publisher URL*'
        }
    }

    It 'rejects a modified cached package before executing or extracting it' {
        InModuleScope Prerequisites {
            $package = [pscustomobject]@{
                Sha256 = 'A' * 64
                FileName = 'composer.phar'
                Uri = 'https://getcomposer.org/download/2.11.1/composer.phar'
            }
            $cached = Join-Path $TestDrive "$($package.Sha256)-$($package.FileName)"
            Write-FreshFile $cached 'corrupted archive'
            { Get-FreshPackageFile $package $TestDrive } | Should -Throw '*Cached package checksum*'
        }
    }

    It 'refuses an unowned existing directory and preserves its contents' {
        InModuleScope Prerequisites {
            $directory = Join-Path $TestDrive 'php'
            $null = [IO.Directory]::CreateDirectory($directory)
            $file = Join-Path $directory 'php.exe'
            Write-FreshFile $file 'existing package'
            $package = [pscustomobject]@{ Sha256 = 'A' * 64; FileName = 'php.zip' }
            { Expand-FreshPackage $package $TestDrive $directory 'php.exe' } | Should -Throw '*ownership*'
            [IO.File]::ReadAllText($file) | Should -Be 'existing package'
        }
    }

    It 'preserves the application key across environment checkpoint retries' {
        InModuleScope Prerequisites {
            $environmentFile = Join-Path $TestDrive '.env'
            Write-FreshFile $environmentFile "APP_KEY=base64:test-key-value`nAPP_DEBUG=true`n"
            Set-FreshPanelEnvironment $environmentFile ([ordered]@{ APP_DEBUG = 'false'; DB_CONNECTION = 'sqlite' })
            Set-FreshPanelEnvironment $environmentFile ([ordered]@{ APP_DEBUG = 'false'; DB_CONNECTION = 'sqlite' })
            $contents = [IO.File]::ReadAllText($environmentFile)
            $contents | Should -Match 'APP_KEY=base64:test-key-value'
            $contents | Should -Match 'APP_DEBUG=false'
            ([regex]::Matches($contents, 'DB_CONNECTION=sqlite')).Count | Should -Be 1
        }
    }
}
