# Dot-source this in BeforeAll, after Load.ps1 and Azurite.ps1: a folder to back up, with its own settings.
# Outside Windows the drive T: is a folder: file access goes through Get-Win32Path, which is replaced here.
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
$StateFile = Join-Path $work 'state.gz'; $JournalFile = Join-Path $work 'journal.tsv'; $StatusFile = Join-Path $work 'status.json'; $SettingsFile = Join-Path $work 'settings.json'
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
function Get-RestoredHashes([string]$To) {
    $h = @{}
    foreach ($p in $made.Keys) {
        $f = Get-Win32Path "$To\$(Get-RelativeName $p)"
        $h[$p] = if ([IO.File]::Exists($f)) { Get-Hash $f } else { 'missing' }
    }
    $h
}
function Remove-TestDrive {
    Remove-Item Env:BLOBJAGER_SAS_URL -ErrorAction SilentlyContinue
    if ($work) { [IO.Directory]::Delete($(if ($onWindows) { "\\?\$work" } else { $work }), $true) }
}
