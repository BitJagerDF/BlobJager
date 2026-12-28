BeforeAll { . (Join-Path $PSScriptRoot 'Load.ps1') }

Describe 'Exclusions' {
    BeforeAll { $rules = ConvertTo-ExclusionRules @('AppData', '*.tmp', '?:\Users\*\.*', 'C:\Data\**\cache') }

    It 'matches the name <Name>: <Expected>' -TestCases @(
        @{ Name = 'appdata'; Expected = $true }
        @{ Name = 'x.tmp'; Expected = $true }
        @{ Name = 'x.tmp.txt'; Expected = $false }
    ) { $rules.Name.IsMatch($Name) | Should -Be $Expected }

    It 'matches the path <Path>: <Expected>' -TestCases @(
        @{ Path = 'C:\Users\me\.ssh'; Expected = $true }
        @{ Path = 'C:\Users\me\Documents\.git'; Expected = $false }
        @{ Path = 'C:\Data\a\b\cache'; Expected = $true }
    ) { $rules.Path.IsMatch($Path) | Should -Be $Expected }
}

Describe 'SAS URL' {
    It 'adds the container and reads the expiry date' {
        $d = Get-Destination @{ SasUrl = 'https://x.blob.core.windows.net/?sv=1&se=2030-01-02T03%3A04%3A05Z&sig=a'; Container = 'backup'; Tier = 'Cool' }
        $d.Base | Should -Be 'https://x.blob.core.windows.net/backup'
        $d.Expires.ToUniversalTime().ToString('s') | Should -Be '2030-01-02T03:04:05'
    }
    It 'refuses <Url>' -TestCases @(
        @{ Url = 'http://x.blob.core.windows.net/backup?sig=a' }
        @{ Url = 'https://x.blob.core.windows.net/backup?sv=1' }
        @{ Url = 'https://x.blob.core.windows.net/?sig=a' }
        @{ Url = '' }
    ) { { Get-Destination @{ SasUrl = $Url; Container = ''; Tier = '' } } | Should -Throw }
}

Describe 'Backup plan' {
    It 'is full without an earlier backup' { (Get-Plan $null 'd' 'Auto').Kind | Should -Be 'FULL' }
    It 'is full in a new month' { (Get-Plan @{ Dest = 'd'; Id = 'x'; FullId = '2000-01-01_000000-FULL' } 'd' 'Auto').Kind | Should -Be 'FULL' }
    It 'is a difference later in the month' {
        (Get-Plan @{ Dest = 'd'; Id = 'x'; FullId = (Get-Date).ToString('yyyy-MM') + '-01_000000-FULL' } 'd' 'Auto').Kind | Should -Be 'DIFF'
    }
}

Describe 'Manifest' {
    It 'reads back what it wrote' {
        $m = @{ Dest = 'd'; Id = 'i'; FullId = 'f'; Files = (New-FileMap) }
        $m.Files['C:\a b.txt'] = @('PC/i/C/a b.txt', [long]5, [long]7)
        $file = Join-Path $TestDrive 'm.gz'
        Write-ManifestGz $file $m
        $r = Read-ManifestGz ([IO.File]::OpenRead($file))
        $r.FullId | Should -Be 'f'
        $r.Files['c:\A B.txt'] | Should -Be @('PC/i/C/a b.txt', 5, 7)
    }
}

Describe 'Storage tiers' {
    It 'explains every tier in the list' {
        $list = [regex]::Match([IO.File]::ReadAllText((Join-Path $PSScriptRoot '../src/BlobJager.ps1')), 'cbTier\.Items\.AddRange\(@\((.+?)\)\)').Groups[1].Value
        @($list -split ',' | ForEach-Object { $_.Trim(" '") } | Sort-Object) | Should -Be @($TierInfo.Keys | Sort-Object)
    }
}
