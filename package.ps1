<#
.SYNOPSIS
    Builds dist/BlobJager-<version>.zip, the file users download, and returns its path.
#>
[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

$source = Join-Path $PSScriptRoot 'src'
$found = Select-String -Path (Join-Path $source 'BlobJager.ps1') -Pattern "^\`$AppVersion = '(\d+\.\d+\.\d+)'"
if (@($found).Count -ne 1) { throw 'BlobJager.ps1 must set $AppVersion exactly once.' }
$version = $found.Matches[0].Groups[1].Value

$dist = Join-Path $PSScriptRoot 'dist'
$folder = Join-Path $dist 'BlobJager'
if (Test-Path $folder) { Remove-Item $folder -Recurse -Force }
$null = New-Item -ItemType Directory -Path $folder -Force
Copy-Item (Join-Path $source 'BlobJager.ps1'), (Join-Path $PSScriptRoot 'README.md') $folder
Copy-Item (Join-Path $PSScriptRoot 'LICENSE') (Join-Path $folder 'LICENSE.txt')
# cmd.exe needs Windows line endings, whatever system builds the package
$cmd = [IO.File]::ReadAllText((Join-Path $source 'Start-BlobJager.cmd')) -replace "`r?`n", "`r`n"
[IO.File]::WriteAllText((Join-Path $folder 'Start-BlobJager.cmd'), $cmd)

$zip = Join-Path $dist "BlobJager-$version.zip"
Compress-Archive -Path $folder -DestinationPath $zip -Force
Remove-Item $folder -Recurse -Force
$zip
