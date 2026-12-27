BeforeAll {
    . (Join-Path $PSScriptRoot 'Load.ps1')
    $ProgressPreference = 'SilentlyContinue'

    function Get-FakeRelease([string]$Version, [string]$Digest = 'sha256:' + ('a' * 64), [string]$Repo = 'BitJagerDF/BlobJager') {
        [pscustomobject]@{
            tag_name = "v$Version"
            assets   = @([pscustomobject]@{
                    name                 = "BlobJager-$Version.zip"
                    digest               = $Digest
                    browser_download_url = "https://github.com/$Repo/releases/download/v$Version/BlobJager-$Version.zip"
                })
        }
    }
}

Describe 'Finding a release' {
    It 'offers version <Version>: <Newer>' -TestCases @(
        @{ Version = '99.0.0'; Newer = $true }
        @{ Version = '0.0.1'; Newer = $false }
    ) {
        Mock Invoke-RestMethod { Get-FakeRelease $Version }
        (Get-LatestRelease).IsNewer | Should -Be $Newer
    }
    It 'does not offer the installed version again' {
        Mock Invoke-RestMethod { Get-FakeRelease $AppVersion }
        (Get-LatestRelease).IsNewer | Should -BeFalse
    }
    It 'refuses a release without a checksum' {
        Mock Invoke-RestMethod { Get-FakeRelease '99.0.0' '' }
        { Get-LatestRelease } | Should -Throw '*checksum*'
    }
    It 'refuses a download from another repository' {
        Mock Invoke-RestMethod { Get-FakeRelease '99.0.0' -Repo 'someone/else' }
        { Get-LatestRelease } | Should -Throw '*download address*'
    }
    It 'refuses a strange version' {
        Mock Invoke-RestMethod { Get-FakeRelease '99.0.0-beta' }
        { Get-LatestRelease } | Should -Throw '*unexpected version*'
    }
}

Describe 'Installing a release' {
    BeforeEach {
        $DataDir = Join-Path $TestDrive 'data'
        $target = Join-Path $TestDrive 'target'
        $pkg = Join-Path $TestDrive 'pkg/BlobJager'
        foreach ($d in $DataDir, $target, $pkg) {
            if (Test-Path $d) { Remove-Item $d -Recurse -Force }
            $null = New-Item -ItemType Directory -Path $d -Force
        }
        Set-Content (Join-Path $target 'BlobJager.ps1') 'old'
        Set-Content (Join-Path $pkg 'BlobJager.ps1') "`$AppVersion = '99.0.0'"
        foreach ($n in 'LICENSE.txt', 'README.md', 'Start-BlobJager.cmd') { Set-Content (Join-Path $pkg $n) 'new' }
        $fakeZip = Join-Path $TestDrive 'fake.zip'
        Compress-Archive -Path $pkg -DestinationPath $fakeZip -Force
        $release = @{ Version = '99.0.0'; Url = 'https://example.invalid/x.zip'; Sha256 = (Get-FileHash $fakeZip).Hash; IsNewer = $true }
        Mock Invoke-WebRequest { Copy-Item $fakeZip $OutFile }
        Mock Write-Log { }
    }

    It 'replaces the files, keeps the previous script and cleans up' {
        Install-Release $release @($target)
        Get-Content (Join-Path $target 'BlobJager.ps1') | Should -Be "`$AppVersion = '99.0.0'"
        Get-Content (Join-Path $target 'BlobJager.ps1.previous') | Should -Be 'old'
        Get-Content (Join-Path $target 'Start-BlobJager.cmd') | Should -Be 'new'
        Join-Path $DataDir 'update' | Should -Not -Exist
    }
    It 'changes nothing when the checksum is wrong' {
        $release.Sha256 = '0' * 64
        { Install-Release $release @($target) } | Should -Throw '*checksum*'
        Get-Content (Join-Path $target 'BlobJager.ps1') | Should -Be 'old'
        Join-Path $target 'README.md' | Should -Not -Exist
    }
    It 'changes nothing when the version inside differs' {
        $release.Version = '99.0.1'
        { Install-Release $release @($target) } | Should -Throw '*different version*'
        Get-Content (Join-Path $target 'BlobJager.ps1') | Should -Be 'old'
    }
}
