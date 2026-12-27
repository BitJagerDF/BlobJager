BeforeAll {
    $script:moduleRoot = Join-Path -Path $PSScriptRoot -ChildPath '../src/BlobJager'
    $script:manifestPath = Join-Path -Path $moduleRoot -ChildPath 'BlobJager.psd1'
    Import-Module -Name $manifestPath -Force
}

AfterAll {
    Remove-Module -Name BlobJager -Force -ErrorAction SilentlyContinue
}

Describe 'BlobJager module' {
    It 'has a valid manifest' {
        (Test-ModuleManifest -Path $manifestPath).Name | Should -Be 'BlobJager'
    }

    It 'supports Windows PowerShell 5.1' {
        (Test-ModuleManifest -Path $manifestPath).PowerShellVersion | Should -Be ([version]'5.1')
    }

    It 'exports exactly the functions in Public' {
        $expected = @(Get-ChildItem -Path (Join-Path $moduleRoot 'Public') -Filter '*.ps1' -File |
                ForEach-Object BaseName | Sort-Object)
        $actual = @((Get-Module -Name BlobJager).ExportedFunctions.Keys | Sort-Object)
        ($actual -join ',') | Should -Be ($expected -join ',')
    }
}
