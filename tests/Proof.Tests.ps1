# The restore test and the alarm
BeforeDiscovery { $emulator = $env:BLOBJAGER_TEST_AZURITE -eq '1' }

Describe 'Alarm' {
    BeforeAll {
        . (Join-Path $PSScriptRoot 'Load.ps1')
        function Start-Sleep { }
    }
    BeforeEach { $script:asked = @(); Mock Invoke-WebRequest { $script:asked += [string]$Uri } }

    It 'calls <Expected>' -TestCases @(
        @{ Url = 'https://hc-ping.com/abc'; Good = $true; Expected = 'https://hc-ping.com/abc' }
        @{ Url = 'https://hc-ping.com/abc'; Good = $false; Expected = 'https://hc-ping.com/abc/fail' }
        @{ Url = 'https://x.test/abc/?a=1'; Good = $false; Expected = 'https://x.test/abc/fail?a=1' }
    ) { Send-Heartbeat $Url $Good; $script:asked -join ' ' | Should -Be $Expected }
    It 'does nothing without an address' { Send-Heartbeat '' $true; $script:asked.Count | Should -Be 0 }
    It 'tries three times and never fails the backup' {
        Mock Invoke-WebRequest { $script:asked += [string]$Uri; throw 'no network' }
        { Send-Heartbeat 'https://hc-ping.com/abc' $true } | Should -Not -Throw
        $script:asked.Count | Should -Be 3
    }
    It 'refuses the address "<Url>"' -TestCases @(@{ Url = 'abc' }, @{ Url = 'file:///c:/x' }, @{ Url = 'hc-ping.com/abc' }) { { Assert-HeartbeatUrl $Url } | Should -Throw }
}

Describe 'Status of an older version' {
    It 'keeps the last success' {
        . (Join-Path $PSScriptRoot 'Load.ps1')
        $StatusFile = Join-Path $TestDrive 'status.json'
        [IO.File]::WriteAllText($StatusFile, '{"LastSuccess":"2026-12-01T10:00:00","LastRun":"2026-12-01T10:00:00","Result":"OK","Message":"m"}')
        Set-Status @{ TestMessage = 'x' }
        $s = Get-Status
        ([datetime]$s.LastSuccess).Day | Should -Be 1
        $s.TestMessage | Should -Be 'x'
        $s.LastProven | Should -Be ''
    }
}

Describe 'Restore test<What>' -Skip:(-not $emulator) -ForEach @(@{ What = ''; Encrypted = $false }, @{ What = ', encrypted'; Encrypted = $true }) {
    BeforeAll {
        . (Join-Path $PSScriptRoot 'Load.ps1')
        . (Join-Path $PSScriptRoot 'Azurite.ps1')
        . (Join-Path $PSScriptRoot 'Drive.ps1')
        $LogDir = "$work/logs"; $null = [IO.Directory]::CreateDirectory($LogDir)
        function Remove-Snapshots { }
        function Set-KeepAwake { }
        function Protect-Text($t) { $t }
        function Unprotect-Text($t) { $t }
        function Test-Admin { $true }
        function Invoke-Heartbeat($Url, $Good) { $script:beats += "$Url $Good" }
        function Set-Alert($Text) { $script:alert = $Text }
        function Start-Run { Start-Sleep -Seconds 1; $script:beats = @(); $script:alert = ''; @(Start-BackupWithGuard)[-1] }
        # What ransomware with the URL could do: same name, other content
        function Set-Junk([string]$Path, [int]$Size) {
            $r = Invoke-Azure 'PUT' (Get-BlobUrl (Read-State).Files[$Path][0] '') (New-Object byte[] $Size) @{ 'x-ms-blob-type' = 'BlockBlob' }
            $r.Ok | Should -BeTrue
        }
        if ($Encrypted) { $env:BLOBJAGER_PASSWORD = 'correct horse battery'; Enable-Encryption; Remove-Item Env:BLOBJAGER_PASSWORD }
        $s = Get-Settings; $s.Heartbeat = 'https://hc'; Save-Settings $s
        foreach ($n in 'a.txt', 'b [1].txt', "$([char]0xE9).txt") { New-TestFile $n }
        New-TestFile 'big.bin' 9000000
    }
    AfterAll { Remove-TestDrive }

    It 'proves the first backup and reports it' {
        Start-Run | Should -Be 0
        $s = Get-Status
        $s.LastProven | Should -Not -BeNullOrEmpty
        $s.TestMessage | Should -Be '4 files restored correctly, 4 compared with the originals'
        $script:beats -join '|' | Should -Be 'https://hc True'
        [IO.Directory]::Exists((Get-Win32Path "$DataDir\restore-test")) | Should -BeFalse
    }
    It 'waits a month for the next test' {
        Mock Test-Backup { throw 'not now' }
        Start-Run | Should -Be 0
        Should -Invoke Test-Backup -Times 0 -Exactly
        Set-Status @{ LastProven = (Get-Date).AddDays(-31).ToString('s') }
        $null = Start-Run
        Should -Invoke Test-Backup -Times 1 -Exactly
        $script:beats -join '|' | Should -Be 'https://hc True'   # a test that cannot finish is no alarm
    }
    It 'raises the alarm for a file that was overwritten in Azure with <Size> bytes' -TestCases @(@{ Size = 100 }, @{ Size = 500 }, @{ Size = 7 }) {
        Set-Junk "$drive\a.txt" $Size
        Set-Status @{ LastProven = '' }
        Start-Run | Should -Be 1
        $script:beats -join '|' | Should -Be 'https://hc False'
        $script:alert | Should -BeLike "*$drive\a.txt*"
        (Get-Status).TestBad | Should -Be "$drive\a.txt"
    }
    It 'keeps testing that file, until a full backup repairs it' {
        $TestCount = 1
        Start-Run | Should -Be 1
        (Get-Status).TestBad | Should -Be "$drive\a.txt"
        $Mode = 'Full'
        Start-Run | Should -Be 0
        (Get-Status).TestBad | Should -Be ''
        $script:alert | Should -Be ''
        $script:beats -join '|' | Should -Be 'https://hc True'
    }
    It 'reports a failed backup' {
        Set-Status @{ LastSuccess = '2026-01-01T00:00:00' }
        Mock Invoke-Backup { throw 'broken' }
        Start-Run | Should -Be 2
        $script:beats -join '|' | Should -Be 'https://hc False'
    }
    It 'keeps the alarm when other settings are saved' {
        Save-Settings @{ Container = ''; Tier = 'Default'; Time = '21:00'; SasUrl = '' }
        (Get-Settings).Heartbeat | Should -Be 'https://hc'
    }
}
