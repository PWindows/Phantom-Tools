BeforeAll {
    Import-Module "$PSScriptRoot\..\modules\Panel.psm1" -Force
    Import-Module "$PSScriptRoot\..\modules\Common.psm1" -Force
}
Describe 'Panel ownership' {
        It 'requires executable, start time, PID and exact arguments together' {
        InModuleScope Panel {
            $when=[datetime]::UtcNow
            $p=[pscustomobject]@{ProcessId=42;ExecutablePath='C:\PHP\php.exe';CreationDate=$when;CommandLine='"C:\PHP\php.exe" artisan schedule:work'}
            $record=@{Id=42;Exe=$p.ExecutablePath;Born=$when.Ticks.ToString();Arguments='artisan schedule:work'}
            Test-PanelIdentity $record $p | Should -BeTrue
            foreach ($key in 'Exe','Id','Born','Arguments') {
                $bad=$record.Clone()
                $bad[$key]='other'
                Test-PanelIdentity $bad $p | Should -BeFalse
            }
        }
        }
        It 'keeps a dedicated callback process and a single worker and scheduler' {
        InModuleScope Panel -Parameters @{Root=$TestDrive} {
            param($Root)
            $roles=@(Get-PanelRoles ([pscustomobject]@{LocalRoot='C:\Local';PanelRoot='C:\Panel'}) $Root)
            $roles.Count | Should -Be 7
            @($roles | Where-Object Port -eq 18086).Count | Should -Be 1
            @($roles | Where-Object Name -eq scheduler).Count | Should -Be 1
            @($roles | Where-Object Name -eq worker).Count | Should -Be 1
        }
    }
    It 'rejects concurrent work and releases the lock afterwards' {
        $file=Join-Path $TestDrive 'operation.lock'
        $handle=Enter-PhantomLock $file
        try { { Enter-PhantomLock $file } | Should -Throw } finally { $handle.Dispose() }
        (Enter-PhantomLock $file).Dispose()
    }
}
Describe 'Installation previews' {
    It 'keeps preview free of state changes' {
        $old=$env:ProgramData
        try {
            $env:ProgramData=$TestDrive
            $preview=& "$PSScriptRoot\..\Install-Phantom.ps1" -Mode Existing -WhatIf | ConvertFrom-Json
            $preview.Pending | Should -Contain 'Integration'
            Test-Path "$TestDrive\Phantom-Tools" | Should -BeFalse
        } finally { $env:ProgramData=$old }
    }
}
