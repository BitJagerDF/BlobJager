# Real uploads and downloads against Azurite, the Azure Storage emulator, on 127.0.0.1:10000.
# Runs only when BLOBJAGER_TEST_AZURITE is set (CI sets it), because the Windows part makes real backups.
BeforeDiscovery {
    $noAzurite = -not $env:BLOBJAGER_TEST_AZURITE
    $notWindows = [IO.Path]::DirectorySeparatorChar -ne '\'
}

BeforeAll {
    . (Join-Path $PSScriptRoot 'Load.ps1')
    . (Join-Path $PSScriptRoot 'Azurite.ps1')
}

Describe 'Storage' -Skip:$noAzurite {
    It 'writes, reads and lists' {
        { Test-Destination @{ SasUrl = $sasUrl; Container = ''; Tier = 'Cool' } } | Should -Not -Throw
        $names = Get-BlobNames "$env:COMPUTERNAME/"
        $names | Should -Contain "$env:COMPUTERNAME/_connection-test.txt"
    }
    It 'finds no backups for an unknown computer' {
        Connect-Destination @{ SasUrl = $sasUrl; Container = ''; Tier = '' }
        $runs = Get-Runs 'NOSUCHPC'
        $runs.Count | Should -Be 0
    }
    It 'reports a refused token' {
        { Test-Destination @{ SasUrl = ($sasUrl -replace 'sig=.*', 'sig=AAAA'); Container = ''; Tier = '' } } | Should -Throw '*refused the SAS token*'
    }
}

Describe 'Backup and restore on Windows' -Skip:($noAzurite -or $notWindows) {
    BeforeAll {
        $root = Join-Path $env:SystemDrive "blobjager-test-$container"
        $source = Join-Path $root 'source'; $data = Join-Path $root 'data'
        $null = New-Item -ItemType Directory -Path "$source\sub\node_modules", $data -Force
        Set-Content "$source\small.txt" 'first version'
        Set-Content "$source\deleted later.txt" 'still here in the first backup'
        $odd = "$source\sub\caf$([char]0xE9) #1 & 100%.txt"
        Set-Content -LiteralPath $odd 'odd name'
        [IO.File]::WriteAllBytes("$source\empty.bin", (New-Object byte[] 0))
        $big = New-Object byte[] 20MB; (New-Object Random 1).NextBytes($big)
        [IO.File]::WriteAllBytes("$source\big.bin", $big)
        Set-Content "$source\sub\node_modules\skipped.js" 'x'
        Set-Content "$data\paths.txt" $source

        $shell = (Get-Process -Id $PID).Path
        $script = Join-Path $PSScriptRoot '..\src\BlobJager.ps1'
        $env:BLOBJAGER_SAS_URL = $sasUrl
        function Invoke-Tool {
            $out = & $shell -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $script -DataDir $data @args
            @{ Code = $LASTEXITCODE; Text = $out -join "`n" }
        }
        function Get-Tree([string]$Dir) {
            Get-ChildItem -LiteralPath $Dir -Recurse -File | Where-Object FullName -NotLike '*node_modules*' |
                ForEach-Object { $_.FullName.Substring($Dir.Length) + ' ' + (Get-FileHash -LiteralPath $_.FullName).Hash } | Sort-Object
        }
        $inside = $source.Replace(':', '')
        $first = Get-Tree $source
        $run1 = Invoke-Tool -Action Backup
        Start-Sleep -Seconds 2
        Set-Content "$source\small.txt" 'second version, changed'
        Remove-Item "$source\deleted later.txt"
        $second = Get-Tree $source
        $run2 = Invoke-Tool -Action Backup
        $runs = @((Invoke-Tool -Action ListRuns).Text -split "`n" | Where-Object { $_ -match '-(FULL|DIFF)$' })
    }
    AfterAll {
        Remove-Item Env:BLOBJAGER_SAS_URL -ErrorAction SilentlyContinue
        if ($root) { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue }
    }

    It 'makes a full backup, then uploads only what changed' {
        $run1.Code | Should -Be 0 -Because $run1.Text
        $run2.Code | Should -Be 0 -Because $run2.Text
        $run1.Text | Should -Match 'FULL finished: 5 files'
        $run2.Text | Should -Match 'DIFF finished: 1 files'
        $runs.Count | Should -Be 2
    }
    It 'tests a restore after the first backup only' {
        $run1.Text | Should -Match 'Restore test: 5 files restored correctly, 5 compared with the originals'
        $run2.Text | Should -Not -Match 'Restore test'
        "$data\restore-test" | Should -Not -Exist
        $r = Invoke-Tool -Action TestRestore
        $r.Code | Should -Be 0 -Because $r.Text
    }
    It 'restores the newest state' {
        (Invoke-Tool -Action Restore -RestoreTo "$root\new").Code | Should -Be 0
        Get-Tree "$root\new\$inside" | Should -Be $second
    }
    It 'restores the first state, with the file deleted since' {
        (Invoke-Tool -Action Restore -RestoreTo "$root\old" -RunId $runs[-1]).Code | Should -Be 0
        Get-Tree "$root\old\$inside" | Should -Be $first
    }
    It 'continues after the process is killed' {
        $many = "$source\many"; $null = New-Item -ItemType Directory -Path $many
        foreach ($i in 1..1500) { [IO.File]::WriteAllText("$many\$i.txt", "file $i") }
        $journal = "$data\inprogress.tsv"
        $p = Start-Process $shell -PassThru -ArgumentList "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File ""$script"" -DataDir ""$data"" -Action Backup"
        $end = (Get-Date).AddSeconds(90)
        while ((Get-Date) -lt $end -and -not ((Test-Path $journal) -and (Get-Item $journal).Length -gt 20KB)) { Start-Sleep -Milliseconds 20 }
        Stop-Process -Id $p.Id -Force
        $p.WaitForExit()
        $journal | Should -Exist
        $r = Invoke-Tool -Action Resume
        $r.Code | Should -Be 0 -Because $r.Text
        $r.Text | Should -Match 'was cut off'
        $r.Text | Should -Match 'Continuing interrupted backup .* \([1-9]\d* files already uploaded\)'
        $journal | Should -Not -Exist
        (Invoke-Tool -Action Restore -RestoreTo "$root\killed").Code | Should -Be 0
        Get-Tree "$root\killed\$inside" | Should -Be (Get-Tree $source)
    }
    It 'does nothing on Resume when no backup is unfinished' {
        $before = Get-Content "$data\status.json" -Raw
        (Invoke-Tool -Action Resume).Code | Should -Be 0
        Get-Content "$data\status.json" -Raw | Should -Be $before
    }
    It 'schedules the daily backup and the hourly resume, and removes them' {
        try {
            $r = Invoke-Tool -Action Schedule
            $r.Code | Should -Be 0 -Because $r.Text
            (Get-ScheduledTask -TaskName 'BlobJager').Actions[0].Arguments | Should -BeLike '*-Action Backup'
            $resume = Get-ScheduledTask -TaskName 'BlobJager resume'
            $resume.Actions[0].Arguments | Should -BeLike '*-Action Resume'
            @($resume.Triggers).Count | Should -Be 2
        } finally { $null = Invoke-Tool -Action Unschedule }
        Get-ScheduledTask -TaskName 'BlobJager*' -ErrorAction SilentlyContinue | Should -BeNullOrEmpty
    }
    It 'draws the window' {
        $picture = Join-Path $(if ($env:RUNNER_TEMP) { $env:RUNNER_TEMP } else { $root }) "window-$($PSVersionTable.PSVersion.Major).png"
        $PathsFile = "$data\paths.txt"; $ExcludeFile = "$data\exclusions.txt"; $SettingsFile = "$data\settings.json"
        $StatusFile = "$data\status.json"; $JournalFile = "$data\inprogress.tsv"
        Show-Gui $picture
        (Get-Item $picture).Length | Should -BeGreaterThan 5000
        foreach ($n in 'restore', 'types', 'skipped', 'alarm') { (Get-Item ($picture -replace '\.png$', "-$n.png")).Length | Should -BeGreaterThan 3000 }
        # The example in the window for file types ends up in the saved list
        @(Get-Lines $ExcludeFile | ForEach-Object { $_ } | Where-Object { $_ -like '*\**\*.iso' -or $_ -like '*\**\*.mp4' }).Count | Should -Be 2
    }
}
