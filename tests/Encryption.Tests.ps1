BeforeDiscovery { $noAzurite = -not $env:BLOBJAGER_TEST_AZURITE }

Describe 'Encrypted pieces' {
    BeforeAll {
        . (Join-Path $PSScriptRoot 'Load.ps1')
        $key = New-Key 'correct horse battery' ([byte[]](1..16)) 100000
        $keys = Get-BlobKeys $key 'PC/run/_encrypted/x'
        function Open-All([byte[]]$Data, [long]$Size, [int]$Portion = 7) {
            $o = New-Opener $keys $Size; $ms = New-Object IO.MemoryStream
            for ($i = 0; $i -lt $Data.Length; $i += $Portion) {
                $part = [byte[]]$Data[$i..([Math]::Min($i + $Portion, $Data.Length) - 1)]
                Add-SealedBytes $o $part $part.Length $ms
            }
            @{ Done = $o.Done; Text = [Text.Encoding]::ASCII.GetString($ms.ToArray()) }
        }
        $a = Protect-Piece $keys ([Text.Encoding]::ASCII.GetBytes('first piece ')) 0 $false
        $b = Protect-Piece $keys ([Text.Encoding]::ASCII.GetBytes('second')) 1 $true
    }
    It 'makes the PBKDF2-SHA256 key other software makes' {
        # python3: hashlib.pbkdf2_hmac('sha256', b'correct horse battery', bytes(range(1, 17)), 100000).hex()
        ConvertTo-Hex $key.Master | Should -Be 'e451ff3424828d537f1d166a4e12fc06c9839f87c7c84fa441e8108aeafc97d6'
    }
    It 'opens pieces that arrive in small portions' {
        $r = Open-All ($a + $b) 18
        $r.Text | Should -Be 'first piece second'; $r.Done | Should -BeTrue
    }
    It 'handles <Size> bytes and predicts the encrypted size' -TestCases @(@{ Size = 0 }, @{ Size = 15 }, @{ Size = 16 }, @{ Size = 17 }) {
        $p = Protect-Piece $keys (New-Object byte[] $Size) 0 $true
        $p.Length | Should -Be (Get-SealedSize $Size)
        (Open-All $p $Size).Done | Should -BeTrue
    }
    It 'never gives the same result twice' {
        [Convert]::ToBase64String((Protect-Piece $keys ([byte[]](1, 2)) 0 $true)) | Should -Not -Be ([Convert]::ToBase64String((Protect-Piece $keys ([byte[]](1, 2)) 0 $true)))
    }
    It 'notices a changed byte at <At>' -TestCases @(@{ At = 5 }, @{ At = 25 }, @{ At = 60 }) {
        $c = [byte[]]$a.Clone(); $c[$At] = $c[$At] -bxor 1
        { Open-All ($c + $b) 18 } | Should -Throw '*damaged or was changed*'
    }
    It 'notices swapped pieces' { { Open-All ($b + $a) 18 } | Should -Throw '*damaged or was changed*' }
    It 'notices a missing end' { (Open-All $a 18).Done | Should -BeFalse }
    It 'notices the piece of another file' {
        $other = Protect-Piece (Get-BlobKeys $key 'PC/run/_encrypted/y') ([byte[]](1, 2)) 0 $true
        { Open-All $other 2 } | Should -Throw '*damaged or was changed*'
    }
}

Describe 'Encrypted backup and restore' -Skip:$noAzurite {
    BeforeAll {
        . (Join-Path $PSScriptRoot 'Load.ps1')
        . (Join-Path $PSScriptRoot 'Azurite.ps1')
        . (Join-Path $PSScriptRoot 'Drive.ps1')
        # Windows protects the key with DPAPI, which doesn't exist elsewhere
        if (-not $onWindows) {
            function Protect-Text([string]$Text) { "test:$Text" }
            function Unprotect-Text([string]$Text) { if (-not $Text.StartsWith('test:')) { throw 'other computer' }; $Text.Substring(5) }
        }
        function Test-Admin { $true }
        function Restore-All([string]$To) {
            $RestoreTo = $To; $RunId = ''; $Filter = '*'; $Computer = $env:COMPUTERNAME
            @(Invoke-Restore)[-1]
        }
        function Get-Different([string]$To) { $got = Get-RestoredHashes $To; @($made.Keys | Where-Object { $got[$_] -ne $made[$_] }) }
        New-TestFile 'secret plans.txt'
        New-TestFile 'empty.bin' 0
        New-TestFile 'one block.bin' 8MB
        New-TestFile 'big.bin' 40000001
        $null = Invoke-Backup
        $env:BLOBJAGER_PASSWORD = 'correct horse battery'
        Enable-Encryption
        Remove-Item Env:BLOBJAGER_PASSWORD
        Start-Sleep -Seconds 1
        $code = @(Invoke-Backup)[-1]
        $state = Read-State
    }
    AfterAll {
        Remove-Item Env:BLOBJAGER_PASSWORD -ErrorAction SilentlyContinue
        Remove-TestDrive
    }

    It 'starts with a new full backup' {
        $code | Should -Be 0
        $state.Id | Should -BeLike '*-FULL'
        @($state.Files.Values | Where-Object { -not (Test-EncryptedName $_[0]) }) | Should -BeNullOrEmpty
    }
    It 'shows no names or contents in Azure' {
        $names = Get-BlobNames "$env:COMPUTERNAME/$($state.Id)/"
        $names.Count | Should -Be 4
        $names -join ' ' | Should -Not -Match 'secret|big'
        $e = $state.Files["$drive\secret plans.txt"]
        $stored = (Invoke-Azure 'GET' (Get-BlobUrl $e[0] '') $null $null).Response.Content.ReadAsByteArrayAsync().Result
        $plain = [IO.File]::ReadAllBytes((Get-Win32Path "$drive\secret plans.txt"))
        [Convert]::ToBase64String($stored) | Should -Not -Match ([regex]::Escape([Convert]::ToBase64String($plain[1..30])))
    }
    It 'restores with the saved key' {
        Restore-All "$work\saved" | Should -Be 0
        Get-Different "$work\saved" | Should -BeNullOrEmpty
    }
    It 'restores on a new computer with only the password' {
        $keep = [IO.File]::ReadAllText($SettingsFile); [IO.File]::Delete($SettingsFile)
        try {
            $env:BLOBJAGER_PASSWORD = 'correct horse battery'
            Restore-All "$work\newpc" | Should -Be 0
            Get-Different "$work\newpc" | Should -BeNullOrEmpty
            $env:BLOBJAGER_PASSWORD = 'wrong horse battery'
            { Restore-All "$work\wrong" } | Should -Throw '*password is wrong*'
        } finally { [IO.File]::WriteAllText($SettingsFile, $keep); Remove-Item Env:BLOBJAGER_PASSWORD }
    }
    It 'uploads only changes, and finds its list in Azure when the local one is gone' {
        Start-Sleep -Seconds 1
        New-TestFile 'new.txt'
        [IO.File]::Delete($StateFile)
        @(Invoke-Backup)[-1] | Should -Be 0
        $now = Read-State
        $now.Id | Should -BeLike '*-DIFF'
        $now.Files["$drive\big.bin"][0] | Should -Be $state.Files["$drive\big.bin"][0]
    }
    It 'continues a download after the connection drops' {
        Connect-Destination (Get-Settings)
        $p = "$drive\big.bin"; $entry = $state.Files[$p]; $url = Get-BlobUrl $entry[0] ''
        $full = (Invoke-Azure 'GET' $url $null $null).Response.Content.ReadAsByteArrayAsync().Result
        $cut = New-Object Net.Http.HttpResponseMessage
        $cut.Content = New-Object Net.Http.StreamContent -ArgumentList @(New-Object IO.MemoryStream -ArgumentList @($full, 0, 15000000))
        $cut.Content.Headers.ContentLength = $full.Length
        Save-Download $cut "$work\cut.bin" $entry $url (Get-BlobKeys $script:Key $entry[0])
        Get-Hash (Get-Win32Path "$work\cut.bin") | Should -Be $made[$p]
    }
    It 'keeps the key when other settings are saved' {
        Save-Settings @{ Container = ''; Tier = 'Default'; Time = '21:00'; SasUrl = '' }
        (Get-Settings).Key.Id | Should -Be $script:Key.Id
    }
    It 'refuses to back up when the key cannot be read' {
        $keep = [IO.File]::ReadAllText($SettingsFile)
        try {
            Save-Settings (Get-Settings) 'bm9uc2Vuc2U='
            { Invoke-Backup } | Should -Throw '*key cannot be read*'
        } finally { [IO.File]::WriteAllText($SettingsFile, $keep) }
    }
    It 'refuses a short password' {
        $env:BLOBJAGER_PASSWORD = 'short'
        try { { Enable-Encryption } | Should -Throw '*12 characters*' } finally { Remove-Item Env:BLOBJAGER_PASSWORD }
    }
    It 'warns, and stays as it was unless the user confirms that the password is saved' {
        $before = Get-SavedKeyText
        $script:said = ''
        Mock Write-Host { $script:said += "$Object`n" }
        Mock Read-Password { 'another good password' }
        Mock Read-Host { 'yes' }
        { Enable-Encryption } | Should -Throw '*Save the password first*'
        $script:said | Should -Match 'IF YOU LOSE THE PASSWORD, YOUR BACKUPS ARE LOST'
        Get-SavedKeyText | Should -Be $before
        Mock Read-Host { 'SAVED' }
        Enable-Encryption
        Get-SavedKeyText | Should -Not -Be $before
    }
    It 'makes a new full backup in plain form after turning it off' {
        Start-Sleep -Seconds 1
        Disable-Encryption
        @(Invoke-Backup)[-1] | Should -Be 0
        $now = Read-State
        $now.Id | Should -BeLike '*-FULL'
        $now.Files["$drive\new.txt"][0] | Should -BeLike '*/new.txt'
    }
}
