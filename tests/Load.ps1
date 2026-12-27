# Dot-source this in BeforeAll: loads the functions of BlobJager.ps1 without starting it.
# Outside Windows the folders it expects don't exist, so give it harmless ones.
foreach ($name in 'ProgramFiles', 'ProgramData', 'PUBLIC', 'SystemRoot') {
    if (-not [Environment]::GetEnvironmentVariable($name)) {
        [Environment]::SetEnvironmentVariable($name, (Join-Path ([IO.Path]::GetTempPath()) "blobjager-$name"))
    }
}
if (-not $env:COMPUTERNAME) { $env:COMPUTERNAME = 'TESTPC' }
. (Join-Path $PSScriptRoot '../src/BlobJager.ps1') -DataDir (Join-Path ([IO.Path]::GetTempPath()) 'blobjager-test-data')
