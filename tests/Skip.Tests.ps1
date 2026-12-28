# What is skipped, tried with a real backup and restore
BeforeDiscovery { $emulator = $env:BLOBJAGER_TEST_AZURITE -eq '1' }

Describe 'Skipping file types and folders' -Skip:(-not $emulator) {
    BeforeAll {
        . (Join-Path $PSScriptRoot 'Load.ps1')
        . (Join-Path $PSScriptRoot 'Azurite.ps1')
        . (Join-Path $PSScriptRoot 'Drive.ps1')
        foreach ($n in 'top.iso', 'top.txt', 'a\b\deep.ISO', 'a\iso.txt', 'a\film.mp4', 'b\film.mp4', 'old\x.txt', 'old\deep\y.txt', 'older\z.txt') { New-TestFile $n }
    }
    AfterAll { Remove-TestDrive }

    It 'leaves them out of the next backup and keeps the earlier one complete' {
        @(Invoke-Backup)[-1] | Should -Be 0
        $lines = (Get-TypePatterns 'iso' '') + (Get-TypePatterns 'mp4' "$drive\a") + "$drive\old"
        [IO.File]::WriteAllText($ExcludeFile, (Add-Lines '' $lines))
        Start-Sleep -Seconds 1   # the name of a backup holds the time in seconds
        @(Invoke-Backup)[-1] | Should -Be 0

        $runs = @(Get-Runs $env:COMPUTERNAME | ForEach-Object { $_ })
        $runs.Count | Should -Be 2
        $RestoreTo = "$work\new"
        $Computer = $env:COMPUTERNAME; $Filter = '*'; $RunId = $runs[0]
        @(Invoke-Restore)[-1] | Should -Be 0
        $h = Get-RestoredHashes $RestoreTo
        $gone = @($h.Keys | Where-Object { $h[$_] -eq 'missing' } | ForEach-Object { $_.Substring($drive.Length + 1) } | Sort-Object)
        $gone -join '|' | Should -Be ((@('top.iso', 'a\b\deep.ISO', 'a\film.mp4', 'old\x.txt', 'old\deep\y.txt') | Sort-Object) -join '|')

        $RestoreTo = "$work\first"; $RunId = $runs[1]
        @(Invoke-Restore)[-1] | Should -Be 0
        $h = Get-RestoredHashes $RestoreTo
        foreach ($p in $made.Keys) { $h[$p] | Should -Be $made[$p] -Because $p }
    }
}
