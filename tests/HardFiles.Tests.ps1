# A complete backup and restore of files that are hard to handle, against Azurite (see Integration.Tests.ps1).
# Outside Windows the drive T: is a folder: file access goes through Get-Win32Path, which is replaced here.
BeforeDiscovery { $noAzurite = -not $env:BLOBJAGER_TEST_AZURITE }

Describe 'Names' {
    BeforeAll { . (Join-Path $PSScriptRoot 'Load.ps1') }

    It 'keeps a normal path readable in Azure' { Get-BlobName 'run' 'C:\a [1]\b#%.txt' | Should -Be "$env:COMPUTERNAME/run/C/a [1]/b#%.txt" }
    It 'stores <What> under a hash' -TestCases @(
        @{ What = 'a path over 1024 characters'; Path = 'C:\' + (('x' * 200 + '\') * 6) + 'f' }
        @{ What = 'a very deep path'; Path = 'C:\' + ('d\' * 300) + 'f' }
        @{ What = 'a name ending in a dot'; Path = 'C:\a.' }
        @{ What = 'a folder ending in a space'; Path = 'C:\a \f.txt' }
        @{ What = 'half a surrogate pair'; Path = 'C:\a' + [char]0xD83D + 'b' }
    ) { Get-BlobName 'run' $Path | Should -Match '/run/_renamed/[0-9a-f]{64}$' }
    It 'gives different broken names different places' {
        Get-BlobName 'run' ('C:\a' + [char]0xD83D) | Should -Not -Be (Get-BlobName 'run' ('C:\a' + [char]0xD83E))
    }
    It 'writes and reads broken Unicode without loss' {
        $odd = 'C:\a' + [char]0xD83D + 'b' + [char]0xDE00 + 'c' + [char]::ConvertFromUtf32(0x1F600)
        [string]::Equals((ConvertFrom-SafeText (ConvertTo-SafeText $odd)), $odd, 'Ordinal') | Should -BeTrue
        ConvertTo-SafeText ([char]::ConvertFromUtf32(0x1F600)) | Should -Be ([char]::ConvertFromUtf32(0x1F600))
    }
}

Describe 'Backup and restore of hard files' -Skip:$noAzurite {
    BeforeAll {
        . (Join-Path $PSScriptRoot 'Load.ps1')
        . (Join-Path $PSScriptRoot 'Azurite.ps1')
        $onWindows = [IO.Path]::DirectorySeparatorChar -eq '\'
        $work = Join-Path ([IO.Path]::GetTempPath()) "bj-$container"
        if ($onWindows) { $work = "$env:SystemDrive\bj-$container"; $drive = "$work\source" }
        else {
            $drive = 'T:\source'
            function Get-Win32Path([string]$Path) { ($Path -replace '^T:', "$work/T").Replace('\', '/') }
        }
        function New-Snapshots { }   # shadow copies are covered by Integration.Tests.ps1
        function Set-Alert { }
        $PathsFile = Join-Path $work 'paths.txt'; $ExcludeFile = Join-Path $work 'exclusions.txt'
        $StateFile = Join-Path $work 'state.gz'; $JournalFile = Join-Path $work 'journal.tsv'; $StatusFile = Join-Path $work 'status.json'
        $null = [IO.Directory]::CreateDirectory($work)
        [IO.File]::WriteAllText($PathsFile, $drive); [IO.File]::WriteAllText($ExcludeFile, '')
        $env:BLOBJAGER_SAS_URL = $sasUrl
        $Mode = 'Auto'

        $random = New-Object Random 1
        $made = @{}
        function New-TestFile([string]$Name, [int]$Size = 100) {
            $path = "$drive\$Name"
            $null = [IO.Directory]::CreateDirectory((Get-Win32Path $path.Substring(0, $path.LastIndexOf('\'))))
            $bytes = New-Object byte[] $Size; $random.NextBytes($bytes)
            [IO.File]::WriteAllBytes((Get-Win32Path $path), $bytes)
            $made[$path] = Get-Hash (Get-Win32Path $path)
        }
        function Get-Hash([string]$File) {
            $sha = [Security.Cryptography.SHA256]::Create(); $fs = [IO.File]::OpenRead($File)
            try { [BitConverter]::ToString($sha.ComputeHash($fs)) } finally { $fs.Dispose(); $sha.Dispose() }
        }
        $e = { param($c) [char]::ConvertFromUtf32($c) }
        New-TestFile 'plain.txt'
        New-TestFile 'empty.bin' 0
        New-TestFile 'exactly one block.bin' 8MB
        New-TestFile 'one byte more.bin' (8MB + 1)
        New-TestFile 'big.bin' 40000001
        New-TestFile "brackets [2024] (1) {x}.txt"
        New-TestFile "signs #1 & 100% + a=b;c,d @ ~ ^ `$x ``y 'z' !.txt"
        New-TestFile 'looks encoded %41%2F%20.txt'
        New-TestFile ' starts with a space.txt'
        New-TestFile 'ends with a space '
        New-TestFile 'ends with a dot.'
        New-TestFile 'folder with a dot.\inside.txt'
        New-TestFile '...\only dots.txt'
        New-TestFile '.hidden'
        New-TestFile 'no extension'
        New-TestFile "$(& $e 0x1F600) emoji $(& $e 0x1F469)$(& $e 0x200D)$(& $e 0x1F4BB).txt"
        New-TestFile "$(& $e 0x65E5)$(& $e 0x672C)$(& $e 0x8A9E) $(& $e 0x416)$(& $e 0x5D0)$(& $e 0x639).txt"
        New-TestFile "composed $(& $e 0xE9).txt"
        New-TestFile "decomposed e$(& $e 0x301).txt"
        New-TestFile "non-breaking$(& $e 0xA0)space, zero$(& $e 0x200B)width, rtl$(& $e 0x202E)mark.txt"
        # A name can have 255 characters on Windows and 255 bytes on Linux
        New-TestFile (('n' * 251) + '.txt')
        New-TestFile ((('long folder name ' + 'x' * 80 + '\') * 4) + 'over 260.txt')
        New-TestFile ((('y' * 200 + '\') * 8) + 'over 1024.txt')
        New-TestFile (('d\' * 300) + 'very deep.txt')
        if ($onWindows) { New-TestFile ('broken ' + [char]0xD83D + ' unicode.txt') }

        function Get-RestoredHashes([string]$To) {
            $h = @{}
            foreach ($p in $made.Keys) {
                $f = Get-Win32Path "$To\$(Get-RelativeName $p)"
                $h[$p] = if ([IO.File]::Exists($f)) { Get-Hash $f } else { 'missing' }
            }
            $h
        }
        $code1 = @(Invoke-Backup)[-1]
        $manifest1 = Read-State
    }
    AfterAll {
        Remove-Item Env:BLOBJAGER_SAS_URL -ErrorAction SilentlyContinue
        if ($work) { [IO.Directory]::Delete($(if ($onWindows) { "\\?\$work" } else { $work }), $true) }
    }

    It 'backs up every file without a warning' {
        $code1 | Should -Be 0
        $manifest1.Files.Count | Should -Be $made.Count
    }
    It 'restores every file with the same content and date' {
        $RestoreTo = "$work\restore"; $RunId = ''; $Filter = '*'; $Computer = $env:COMPUTERNAME
        @(Invoke-Restore)[-1] | Should -Be 0
        $got = Get-RestoredHashes $RestoreTo
        @($made.Keys | Where-Object { $got[$_] -ne $made[$_] }) | Should -BeNullOrEmpty
        foreach ($p in $made.Keys) {
            [IO.File]::GetLastWriteTimeUtc((Get-Win32Path "$RestoreTo\$(Get-RelativeName $p)")).Ticks | Should -Be $manifest1.Files[$p][2]
        }
    }
    It 'treats brackets in the restore filter as plain text' {
        $RestoreTo = "$work\filtered"; $RunId = ''; $Filter = '*\brackets [2024]*'; $Computer = $env:COMPUTERNAME
        @(Invoke-Restore)[-1] | Should -Be 0
        @((Get-RestoredHashes $RestoreTo).Values | Where-Object { $_ -ne 'missing' }).Count | Should -Be 1
    }
    It 'finds nothing to upload when nothing changed' {
        Start-Sleep -Seconds 1
        $null = Invoke-Backup
        $changed = @((Read-State).Files.GetEnumerator() | Where-Object { $_.Value[0] -ne $manifest1.Files[$_.Key][0] })
        $changed | Should -BeNullOrEmpty
    }
    It 'continues a large file after an interruption' {
        Start-Sleep -Seconds 1
        New-TestFile 'interrupted.bin' 40000000
        $real = Get-Command Invoke-Azure
        $script:unplugged = $true
        Mock Invoke-Azure {
            if ($script:unplugged -and $Method -eq 'PUT' -and $Url -like '*comp=blocklist*') { $script:Fatal = $true; throw 'cable unplugged' }
            & $real $Method $Url $Body $Headers $(if ($Completion) { $Completion } else { 'ResponseContentRead' })
        }
        { Invoke-Backup } | Should -Throw '*cable unplugged*'
        $script:unplugged = $false; $script:Fatal = $false
        $script:sent = 0
        $start = Get-Command Start-Request
        Mock Start-Request { if ($Job.Url -like '*comp=block&*') { $script:sent++ }; & $start $Job }
        @(Invoke-Backup)[-1] | Should -Be 0
        $script:sent | Should -Be 0
        $RestoreTo = "$work\resumed"; $RunId = ''; $Filter = '*interrupted*'; $Computer = $env:COMPUTERNAME
        @(Invoke-Restore)[-1] | Should -Be 0
        (Get-RestoredHashes $RestoreTo)["$drive\interrupted.bin"] | Should -Be $made["$drive\interrupted.bin"]
    }
    It 'does not restore finished files again after a restore was cut off' {
        $RestoreTo = "$work\restore"; $RunId = (Get-Runs $env:COMPUTERNAME)[0]; $Filter = '*'; $Computer = $env:COMPUTERNAME
        [IO.File]::WriteAllText((Get-Win32Path "$RestoreTo\$(Get-RelativeName "$drive\plain.txt")"), 'half')
        Mock Save-Download { }
        $null = Invoke-Restore
        # Damaged by the test, and backed up since the first restore
        Should -Invoke Save-Download -Times 2 -Exactly
    }
    It 'takes the file list from Azure when the local one is <State>' -TestCases @(@{ State = 'damaged' }, @{ State = 'gone' }) {
        Start-Sleep -Seconds 1
        if ($State -eq 'gone') { [IO.File]::Delete($StateFile) } else { [IO.File]::WriteAllBytes($StateFile, (New-Object byte[] 500)) }
        @(Invoke-Backup)[-1] | Should -Be 0
        $now = Read-State
        $now.Id | Should -BeLike '*-DIFF'
        $now.Files["$drive\plain.txt"][0] | Should -Be $manifest1.Files["$drive\plain.txt"][0]
    }
    It 'survives a journal that ends in a half-written line' {
        $null = Get-Settings
        [IO.File]::WriteAllText($JournalFile, "#`t$($script:Dest.Base)/$env:COMPUTERNAME`t$((Get-Date).ToString('yyyy-MM-dd_HHmmss'))-DIFF`t-`r`nPC/x`t12`t3" + ("`0" * 100))
        @(Invoke-Backup)[-1] | Should -Be 0
        [IO.File]::Exists($JournalFile) | Should -BeFalse
    }
    It 'notices that the previous backup was cut off' {
        Start-Sleep -Seconds 1
        $LogDir = "$work/logs"; $null = [IO.Directory]::CreateDirectory($LogDir)
        Set-Status @{ LastRun = '2026-01-02T03:04:05'; Result = 'RUNNING'; Message = '' }
        function Remove-Snapshots { }
        function Set-KeepAwake { }
        Mock Set-Alert { }
        $null = Start-BackupWithGuard
        Get-Content "$LogDir/*.log" -Raw | Should -Match 'cut off'
        (Get-Status).Result | Should -Be 'OK'
    }
    It 'continues a download after the connection drops' {
        Connect-Destination (Get-Settings)
        $p = "$drive\big.bin"; $entry = $manifest1.Files[$p]
        $url = Get-BlobUrl $entry[0] ''
        $full = (Invoke-Azure 'GET' $url $null $null).Response
        $cut = New-Object Net.Http.HttpResponseMessage
        $cut.Content = New-Object Net.Http.ByteArrayContent -ArgumentList @($full.Content.ReadAsByteArrayAsync().Result, 0, 15000000)
        $cut.Content.Headers.ContentMD5 = $full.Content.Headers.ContentMD5
        Save-Download $cut "$work\cut.bin" $entry $url
        Get-Hash (Get-Win32Path "$work\cut.bin") | Should -Be $made[$p]
    }
}
