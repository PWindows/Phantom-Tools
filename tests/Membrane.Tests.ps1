Describe 'Membrane release and installation checkpoints' {
    BeforeAll {
        Import-Module "$PSScriptRoot/../modules/Membrane.psm1" -Force
        function New-TestPlan {
            @{MemoryProfile='Dynamic';Image=@{ManifestSha256='a'*64;SignerFingerprint='b'*40
                Version='0.1.0';GuestApi=1;WingsSha256='c'*64}}
        }
    }
    It 'rejects a changed manifest before invoking GPG' {
        $file=Join-Path $TestDrive manifest.json
        Set-Content $file '{}'
        $hash=(Get-FileHash $file).Hash
        Add-Content $file ' '
        Mock Assert-MembraneSignature -ModuleName Membrane {throw 'unexpected call'}
        {Read-MembraneRelease $TestDrive $hash ('b'*40)} | Should -Throw '*digest*'
        Should -Invoke Assert-MembraneSignature -ModuleName Membrane -Times 0 -Exactly
    }
    It 'requires a pinned signing key or primary key and an allowed digest' {
        InModuleScope Membrane {
            $sig="[GNUPG:] VALIDSIG $('a'*40) date time exp ver reserved alg 8 00 $('b'*40)"
            {Assert-MembraneSigner $sig ('b'*40)} | Should -Not -Throw
            {Assert-MembraneSigner $sig ('c'*40)} | Should -Throw '*signer*'
            {Assert-MembraneSigner ($sig.Replace(' 8 ',' 2 ')) ('b'*40)} | Should -Throw '*algorithm*'
        }
    }
    It 'rejects unsupported metadata even with a valid signature' {
        Mock Assert-MembraneSignature -ModuleName Membrane {}
        $file=Join-Path $TestDrive manifest.json
        Set-Content $file '{"schema":2}'
        {Read-MembraneRelease $TestDrive (Get-FileHash $file).Hash ('b'*40)} | Should -Throw '*Unsupported*'
    }
    It 'refuses a changed <_> pin on resume' -ForEach @('ManifestSha256','SignerFingerprint','Version','GuestApi','WingsSha256') {
        $node=New-TestPlan
        $node.Image[$_]=0
        {Assert-MembraneCheckpoint $node (New-TestPlan)} | Should -Throw '*checkpoint mismatch*'
    }
    It 'rejects a changed memory profile or a missing record' {
        $node=New-TestPlan
        $node.MemoryProfile='Static'
        {Assert-MembraneCheckpoint $node (New-TestPlan)} | Should -Throw '*profile*'
        {Assert-MembraneCheckpoint $node @{}} | Should -Throw '*missing selection*'
        {Assert-MembraneCheckpoint @{} @{}} | Should -Not -Throw
    }
}

Describe 'Offline Hyper-V operations' {
    BeforeAll {
        Import-Module "$PSScriptRoot/../modules/HyperV.psm1" -Force
        & (Get-Module HyperV) {
            function script:Get-VMDvdDrive {param($VM) throw 'Unmocked DVD query'}
            function script:Get-VMSnapshot {param($VM) throw 'Unmocked checkpoint query'}
        }
    }
    BeforeEach {
        Mock Get-PhantomVM -ModuleName HyperV { [pscustomobject]@{State='Off'} }
        Set-Content "$TestDrive/node.json" '{"Image":{"Version":"0.1.0"},"SeedDetached":false,"Detaching":true,"VolumeUuid":"test"}'
    }
    It 'finishes retirement before attempting a normal boot' {
        Mock Disconnect-MembraneSeed -ModuleName HyperV {}
        Start-PhantomVM $TestDrive
        Should -Invoke Disconnect-MembraneSeed -ModuleName HyperV -Times 1 -Exactly
    }
    It 'recovers after removal of the DVD but before saving the checkpoint' {
        Mock Get-VMDvdDrive -ModuleName HyperV {}
        Mock Start-PhantomVM -ModuleName HyperV {}
        Disconnect-MembraneSeed $TestDrive
        $node=Get-Content "$TestDrive/node.json" -Raw | ConvertFrom-Json
        $node.SeedDetached | Should -BeTrue
        $node.Detaching | Should -BeFalse
        Should -Invoke Start-PhantomVM -ModuleName HyperV -Times 1 -Exactly
    }
    It 'blocks offline operations on a running VM with incomplete retirement' {
        Mock Get-PhantomVM -ModuleName HyperV { [pscustomobject]@{State='Running'} }
        {Start-PhantomVM $TestDrive} | Should -Throw '*inconsistent*'
        {Optimize-PhantomDisks $TestDrive} | Should -Throw '*off without checkpoints*'
    }
    It 'refuses compaction while a checkpoint exists' {
        Mock Get-VMSnapshot -ModuleName HyperV {'checkpoint'}
        {Optimize-PhantomDisks $TestDrive} | Should -Throw '*off without checkpoints*'
    }
}
