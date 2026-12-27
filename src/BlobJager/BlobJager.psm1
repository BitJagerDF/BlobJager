Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# One function per file, named after the function. The manifest decides what is exported.
foreach ($folder in 'Private', 'Public') {
    $path = Join-Path -Path $PSScriptRoot -ChildPath $folder
    if (Test-Path -Path $path) {
        foreach ($file in Get-ChildItem -Path $path -Filter '*.ps1' -File) {
            . $file.FullName
        }
    }
}
