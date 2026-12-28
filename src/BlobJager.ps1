<#
.SYNOPSIS
  Backs up the files of one Windows PC to Azure Blob Storage with a SAS token. Files only, not Windows itself.
  Monthly full backup, daily backup of changes only, small GUI, restore included.

.DESCRIPTION
  No arguments          opens the window (paths, exclusions, SAS, schedule, restore)
  -Action Backup        runs a backup (-Mode Auto | Full | Diff)
  -Action Resume        continues an unfinished backup, does nothing if there is none
  -Action Preview       shows what would be uploaded, uploads nothing
  -Action ListRuns      lists the backups in Azure
  -Action Restore       -RestoreTo D:\Restore [-RunId id] [-Filter '*\Documents\*'] [-Computer NAME]
  -Action TestRestore   downloads a few files from the newest backup and compares them with the originals
  -Action Schedule      (re)creates the daily scheduled task
  -Action Unschedule    removes the scheduled task
  -Action EnableEncryption   asks for a password and encrypts everything from the next backup on
  -Action DisableEncryption  stops encrypting from the next backup on
  -Action CheckUpdate   says whether GitHub has a newer release, changes nothing
  -Action Update        installs the newest release from GitHub
  -Action Version       prints the version

  Settings are in C:\ProgramData\BlobJager:
    paths.txt        what to back up, one file or folder per line
    exclusions.txt   what to skip, one pattern per line
    settings.json    container, tier, time, encrypted SAS URL

  Exit codes: 0 = ok, 1 = finished but some files were skipped or the restore test failed, 2 = failed

  Runs on Windows PowerShell 5.1 (built into Windows) and PowerShell 7.

.NOTES
  Copyright (c) 2026 BitJager. MIT License, see LICENSE.txt.
  https://github.com/BitJagerDF/BlobJager
#>
[CmdletBinding()]
param(
    [ValidateSet('Gui', 'Backup', 'Resume', 'Preview', 'ListRuns', 'Restore', 'TestRestore', 'Schedule', 'Unschedule', 'CheckUpdate', 'Update', 'Version', 'EnableEncryption', 'DisableEncryption')]
    [string]$Action = 'Gui',
    [ValidateSet('Auto', 'Full', 'Diff')]
    [string]$Mode = 'Auto',
    [string]$RunId,
    [string]$RestoreTo,
    [string]$Filter = '*',
    [string]$Computer = $env:COMPUTERNAME,
    [string]$DataDir,
    [switch]$Pause
)

# Anything that goes wrong during start-up stays readable instead of closing the window
trap {
    Write-Host "`nBlobJager could not start:" -ForegroundColor Red
    Write-Host $_.Exception.Message -ForegroundColor Red
    Write-Host "$($_.InvocationInfo.PositionMessage)`nPowerShell $($PSVersionTable.PSVersion), language mode $($ExecutionContext.SessionState.LanguageMode)"
    if ($Action -eq 'Gui' -or $Pause) { $null = Read-Host "`nPress Enter to close" }
    exit 2
}

Set-StrictMode -Version 2
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'Continue'

# The release workflow refuses a tag that differs from this version
$AppVersion = '1.3.0'
if ($Action -eq 'Version') { $AppVersion; exit 0 }

# ---------------------------------------------------------------- constants
$Repository = 'BitJagerDF/BlobJager'
$AppName = 'BlobJager'
$InstallDir = Join-Path $env:ProgramFiles $AppName
if (-not $DataDir) { $DataDir = Join-Path $env:ProgramData $AppName }
$PathsFile = Join-Path $DataDir 'paths.txt'
$ExcludeFile = Join-Path $DataDir 'exclusions.txt'
$SettingsFile = Join-Path $DataDir 'settings.json'
$StateFile = Join-Path $DataDir 'state.tsv.gz'      # manifest of the last finished run
$JournalFile = Join-Path $DataDir 'inprogress.tsv'  # uploads of an unfinished run, used to resume
$StatusFile = Join-Path $DataDir 'status.json'
$VssFile = Join-Path $DataDir 'snapshots.txt'
$LogDir = Join-Path $DataDir 'logs'
$AlertFile = Join-Path $env:PUBLIC 'Desktop\BACKUP PROBLEM - read me.txt'

$BlockSize = 8MB
$Parallel = 8
$MaxAttempts = 8
$TestEvery = 30           # days between restore tests
$TestCount = 10           # files in a restore test
$TestMaxSize = 100MB      # larger files are not picked: a test must stay quick and cheap
$Utf8 = New-Object Text.UTF8Encoding($false)

$DefaultPaths = @'
C:\Users
'@

$DefaultExclusions = @'
# One pattern per line. Lines starting with # are ignored.
#   name.ext          a file or folder with this name, anywhere
#   *.iso             everything that ends in .iso, anywhere
#   C:\path\*\name    a full path;  * = within one folder level, ** = any depth
#   C:\path\**\*.iso  everything that ends in .iso in C:\path and the folders below it
# Exclusions apply to what is INSIDE the paths you list. So AppData is skipped below,
# but you can still add C:\Users\you\AppData\Roaming\Microsoft\Signatures as a path.

# --- App and machine configuration inside user profiles
AppData
Application Data
Local Settings
NTUSER.*
ntuser.ini
?:\Users\*\.*
?:\Users\*\Searches
?:\Users\*\IntelGraphicsProfiles
?:\Users\*\MicrosoftEdgeBackups
?:\Users\*\scoop
?:\Users\*\anaconda3
?:\Users\*\miniconda3
?:\Users\Default
?:\Users\Default User
?:\Users\defaultuser0
?:\Users\All Users
?:\Users\WDAGUtilityAccount
?:\Users\Public\Desktop\BACKUP PROBLEM - read me.txt

# --- Windows itself (only matters if you add a whole drive)
$RECYCLE.BIN
System Volume Information
?:\Windows
?:\Windows.old
?:\Program Files
?:\Program Files (x86)
?:\ProgramData
?:\Recovery
?:\PerfLogs
?:\$WinREAgent
pagefile.sys
hiberfil.sys
swapfile.sys
DumpStack.log*

# --- Temporary files and caches
~$*
*.tmp
*.temp
*.crdownload
*.partial
*.ost
Thumbs.db
desktop.ini
.DS_Store

# --- Developer folders that can be rebuilt
node_modules
__pycache__
.venv
venv
.vs
.gradle
.nuget
.terraform
'@

# ---------------------------------------------------------------- .NET setup
Add-Type -AssemblyName System.Net.Http
if ($PSVersionTable.PSVersion.Major -lt 6) {
    Add-Type -AssemblyName System.Security
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    [Net.ServicePointManager]::DefaultConnectionLimit = 32
    [Net.ServicePointManager]::Expect100Continue = $false
    # Allow paths over 260 characters in Windows PowerShell
    try {
        $sw = [Type]::GetType('System.AppContextSwitches')
        foreach ($n in '_useLegacyPathHandling', '_blockLongPaths') {
            $f = $sw.GetField($n, [Reflection.BindingFlags]'NonPublic,Static')
            if ($f) { $f.SetValue($null, -1) }
        }
    } catch { Write-Verbose 'Long path switches not available' }
}

if (-not ('BlobJagerNative' -as [type])) {
    Add-Type -IgnoreWarnings -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class BlobJagerNative {
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    public struct FindData {
        public uint Attributes;
        public System.Runtime.InteropServices.ComTypes.FILETIME Created, Accessed, Written;
        public uint SizeHigh, SizeLow, ReparseTag, Reserved;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 260)] public string Name;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 14)] public string AltName;
    }
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern IntPtr FindFirstFileW(string path, out FindData data);
    [DllImport("kernel32.dll")] static extern bool FindClose(IntPtr h);
    [DllImport("kernel32.dll")] static extern uint SetThreadExecutionState(uint flags);

    // Junctions and symlinks have the "name surrogate" bit; OneDrive folders do not.
    public static bool IsLink(string path) {
        FindData d;
        IntPtr h = FindFirstFileW(path, out d);
        if (h == new IntPtr(-1)) return true;
        FindClose(h);
        return (d.ReparseTag & 0x20000000) != 0;
    }
    [DllImport("kernel32.dll")] static extern IntPtr GetConsoleWindow();
    [DllImport("user32.dll")] static extern bool ShowWindow(IntPtr h, int cmd);
    public static void ShowConsole(bool on) {
        IntPtr h = GetConsoleWindow();
        if (h != IntPtr.Zero) ShowWindow(h, on ? 5 : 0);
    }
    public static void KeepAwake(bool on) { SetThreadExecutionState(on ? 0x80000001u : 0x80000000u); }
}
'@
}

$LongPrefix = ''
if ([IO.Directory]::Exists('\\?\' + $env:SystemRoot)) { $LongPrefix = '\\?\' }

# ---------------------------------------------------------------- small helpers
$script:LogFile = $null
function Write-Log([string]$Message, [string]$Level = 'INFO') {
    $line = '{0:yyyy-MM-dd HH:mm:ss} {1,-5} {2}' -f (Get-Date), $Level, $Message
    $color = 'Gray'
    if ($Level -eq 'WARN') { $color = 'Yellow' } elseif ($Level -eq 'ERROR') { $color = 'Red' } elseif ($Level -eq 'OK') { $color = 'Green' }
    Write-Host $line -ForegroundColor $color
    if ($script:LogFile) { [IO.File]::AppendAllText($script:LogFile, $line + "`r`n", $Utf8) }
}

function Format-Size([double]$Bytes) {
    foreach ($u in 'B', 'KB', 'MB', 'GB') {
        if ($Bytes -lt 1024) { return ('{0:0.#} {1}' -f $Bytes, $u) }
        $Bytes /= 1024
    }
    '{0:0.##} TB' -f $Bytes
}

function Get-Win32Path([string]$Path) {
    if (-not $LongPrefix -or $Path.StartsWith('\\?\')) { return $Path }
    if ($Path.StartsWith('\\')) { return '\\?\UNC\' + $Path.Substring(2) }
    $LongPrefix + $Path
}

# Replaces a file in one step, after it has really reached the disk: a power cut leaves the old or the new one
function Complete-File([string]$New, [string]$File) {
    $fs = [IO.File]::Open($New, 'Open', 'ReadWrite')
    try { $fs.Flush($true) } finally { $fs.Dispose() }
    if ([IO.File]::Exists($File)) { [IO.File]::Replace($New, $File, [NullString]::Value) } else { [IO.File]::Move($New, $File) }
}
function Write-FileSafely([string]$File, [string]$Text) {
    [IO.File]::WriteAllText("$File.new", $Text, $Utf8)
    Complete-File "$File.new" $File
}

# C:\Users\me\a.txt -> C\Users\me\a.txt
function Get-RelativeName([string]$Path) { $Path.Replace(':', '').TrimStart('\') }

# NTFS allows names that are not valid Unicode (half of a surrogate pair), and UTF-8 cannot store those.
# They are written as ?XXXX. No Windows name contains a question mark, so this is never ambiguous.
$BadChars = [regex]'[\uD800-\uDBFF](?![\uDC00-\uDFFF])|(?<![\uD800-\uDBFF])[\uDC00-\uDFFF]|[\x00-\x1F]'
function ConvertTo-SafeText([string]$Text) {
    if (-not $BadChars.IsMatch($Text)) { return $Text }
    $BadChars.Replace($Text, [Text.RegularExpressions.MatchEvaluator] { param($m) '?{0:X4}' -f [int]$m.Value[0] })
}
function ConvertFrom-SafeText([string]$Text) {
    if ($Text.IndexOf('?') -lt 0) { return $Text }
    [regex]::Replace($Text, '\?([0-9A-F]{4})', [Text.RegularExpressions.MatchEvaluator] { param($m) [string][char][Convert]::ToInt32($m.Groups[1].Value, 16) })
}

# Where a file goes in Azure. Normally its own path. Azure refuses or changes some names: over 1024 characters,
# over 254 folders deep, parts ending in a dot or space, control characters. Those are stored under a hash;
# the manifest holds the real path, so restore does not notice.
function Get-BlobName([string]$RunName, [string]$Path) {
    $prefix = "$env:COMPUTERNAME/$RunName/"
    if ($script:Key) { return $prefix + '_encrypted/' + (ConvertTo-Hex (Get-Hmac $script:Key.Master "name`0$(ConvertTo-SafeText $Path)")) }
    $name = $prefix + (Get-RelativeName $Path).Replace('\', '/')
    if ($name.Length -le 1024 -and $name.Split('/').Count -le 250 -and $name -notmatch '[. ](/|$)|[\x00-\x1F\x7F-\x9F\uFFFE\uFFFF]' -and -not $BadChars.IsMatch($name)) { return $name }
    $sha = [Security.Cryptography.SHA256]::Create()
    $hash = [BitConverter]::ToString($sha.ComputeHash($Utf8.GetBytes((ConvertTo-SafeText $Path)))).Replace('-', '').ToLowerInvariant()
    $sha.Dispose()
    $prefix + '_renamed/' + $hash
}

function Set-KeepAwake([bool]$On) { [BlobJagerNative]::KeepAwake($On) }

function Test-Admin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    (New-Object Security.Principal.WindowsPrincipal($id)).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Get-RootException($ErrorRecord) {
    $e = $ErrorRecord.Exception
    while ($e.InnerException) { $e = $e.InnerException }
    $e
}

# ---------------------------------------------------------------- settings
function Initialize-DataDir {
    $isNew = -not [IO.Directory]::Exists($DataDir)
    if ($isNew -or $Action -in 'Gui', 'Schedule', 'Update', 'EnableEncryption', 'DisableEncryption') {
        # Only Administrators and SYSTEM may read the settings (they hold the encrypted SAS)
        $null = [IO.Directory]::CreateDirectory($DataDir)
        $null = & icacls.exe $DataDir /setowner '*S-1-5-32-544' /q
        $null = & icacls.exe $DataDir /inheritance:r /grant:r '*S-1-5-32-544:(OI)(CI)F' '*S-1-5-18:(OI)(CI)F' /q
        if ($LASTEXITCODE -ne 0) {
            if ($isNew) { [IO.Directory]::Delete($DataDir) }
            throw "Could not protect $DataDir. Run this as administrator."
        }
    }
    $null = [IO.Directory]::CreateDirectory($LogDir)
    if (-not [IO.File]::Exists($PathsFile)) { [IO.File]::WriteAllText($PathsFile, $DefaultPaths, $Utf8) }
    if (-not [IO.File]::Exists($ExcludeFile)) { [IO.File]::WriteAllText($ExcludeFile, $DefaultExclusions, $Utf8) }
}

function Get-Lines([string]$File) {
    $out = New-Object Collections.Generic.List[string]
    foreach ($l in [IO.File]::ReadAllLines($File)) {
        $t = $l.Trim().Trim('"')
        if ($t -and -not $t.StartsWith('#')) { $out.Add($t) }
    }
    , $out.ToArray()
}

function Protect-Text([string]$Text) {
    $b = [Security.Cryptography.ProtectedData]::Protect($Utf8.GetBytes($Text), $null, 'LocalMachine')
    [Convert]::ToBase64String($b)
}
function Unprotect-Text([string]$Text) {
    $b = [Security.Cryptography.ProtectedData]::Unprotect([Convert]::FromBase64String($Text), $null, 'LocalMachine')
    $Utf8.GetString($b)
}

function Get-Settings {
    $s = @{ Container = ''; SasUrl = ''; Tier = 'Default'; Time = '20:00'; Heartbeat = ''; Key = $null; KeyLost = $false }
    if ([IO.File]::Exists($SettingsFile)) {
        $j = [IO.File]::ReadAllText($SettingsFile) | ConvertFrom-Json
        foreach ($k in 'Container', 'Tier', 'Time', 'Heartbeat') { if ($j.PSObject.Properties[$k]) { $s[$k] = [string]$j.$k } }
        if ($j.PSObject.Properties['Sas'] -and $j.Sas) {
            try { $s.SasUrl = Unprotect-Text $j.Sas }
            catch { Write-Log 'The saved SAS URL cannot be decrypted (was it copied from another PC?). Enter it again.' 'WARN' }
        }
    }
    $raw = Get-SavedKeyText
    if ($raw) {
        try { $s.Key = ConvertFrom-KeyText (Unprotect-Text $raw) } catch { $s.KeyLost = $true }
    }
    if ($env:BLOBJAGER_SAS_URL) { $s.SasUrl = $env:BLOBJAGER_SAS_URL }
    $s
}

function Get-SavedKeyText {
    if (-not [IO.File]::Exists($SettingsFile)) { return '' }
    $j = [IO.File]::ReadAllText($SettingsFile) | ConvertFrom-Json
    if ($j.PSObject.Properties['Key']) { [string]$j.Key } else { '' }
}

# Leaves the encryption key as it is, unless $KeyText is given ('' = no encryption)
function Save-Settings($S, $KeyText = $null) {
    if ($null -eq $KeyText) { $KeyText = Get-SavedKeyText }
    # Without a value the saved alarm stays
    $beat = $(if ($S.ContainsKey('Heartbeat')) { $S.Heartbeat } else { (Get-Settings).Heartbeat })
    $o = [ordered]@{ Container = $S.Container; Tier = $S.Tier; Time = $S.Time; Heartbeat = $beat; Sas = ''; Key = $KeyText }
    if ($S.SasUrl) { $o.Sas = Protect-Text $S.SasUrl }
    Write-FileSafely $SettingsFile ($o | ConvertTo-Json)
}

# Splits the SAS URL into a container address and a token, and reads the expiry date
function Get-Destination($S) {
    if (-not $S.SasUrl) { throw 'Paste the URL from Azure first (step 1).' }
    $uri = $null
    if (-not [Uri]::TryCreate($S.SasUrl.Trim(), [UriKind]::Absolute, [ref]$uri) -or $uri.Query.Length -lt 2) {
        throw 'The SAS URL should look like https://ACCOUNT.blob.core.windows.net/...?sv=...&sig=...'
    }
    if ($uri.Scheme -ne 'https' -and -not $uri.IsLoopback) { throw 'The SAS URL must start with https://' }
    if ($uri.Query -notmatch '[?&]sig=') { throw 'The SAS URL has no signature (sig=...). Copy the complete Blob SAS URL.' }
    $path = $uri.AbsolutePath.Trim('/')
    $c = $S.Container.Trim().Trim('/')
    if ($c -and ($path -split '/')[-1] -ne $c) { $path = ($path + '/' + $c).Trim('/') }
    if (-not $path) { throw 'Enter the container name, or use a SAS URL that includes the container.' }
    $exp = $null
    if ($uri.Query -match '[?&]se=([^&]+)') {
        $d = [DateTimeOffset]::MinValue
        $ci = [Globalization.CultureInfo]::InvariantCulture
        if ([DateTimeOffset]::TryParse([Uri]::UnescapeDataString($Matches[1]), $ci, [Globalization.DateTimeStyles]::AssumeUniversal, [ref]$d)) { $exp = $d.LocalDateTime }
    }
    @{ Base = $uri.GetLeftPart([UriPartial]::Authority) + '/' + $path; Sas = $uri.Query.Substring(1); Expires = $exp; Tier = $S.Tier }
}

# ---------------------------------------------------------------- encryption (optional)
# Password + random salt -> master key (PBKDF2). Every blob has its own two keys, made from the master key and its name.
# A blob is a row of pieces: length (4) | IV (16) | AES-256-CBC | HMAC-SHA256 (32) of piece number, last-piece mark and
# all before it. So a changed, swapped, missing or cut-off piece is always noticed.
# A list of files starts with BJE1 | salt (16) | rounds (4), so the password alone is enough to restore anywhere.
$KeyRounds = 600000

function New-RandomBytes([int]$Count) {
    $b = New-Object byte[] $Count
    $g = [Security.Cryptography.RandomNumberGenerator]::Create(); $g.GetBytes($b); $g.Dispose()
    , $b
}
function Get-Hmac([byte[]]$Key, [string]$Text) {
    $h = New-Object Security.Cryptography.HMACSHA256 -ArgumentList @(, $Key)
    try { , $h.ComputeHash($Utf8.GetBytes($Text)) } finally { $h.Dispose() }
}
function ConvertTo-Hex([byte[]]$Bytes) { [BitConverter]::ToString($Bytes).Replace('-', '').ToLowerInvariant() }

function New-Key {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingPlainTextForPassword', 'Password', Justification = 'PBKDF2 needs the text itself')]
    param([string]$Password, [byte[]]$Salt, [int]$Rounds = $KeyRounds)
    try {
        $k = New-Object Security.Cryptography.Rfc2898DeriveBytes -ArgumentList $Utf8.GetBytes($Password.Normalize()), $Salt, $Rounds, ([Security.Cryptography.HashAlgorithmName]::SHA256)
    } catch { throw 'Encryption needs .NET Framework 4.7.2 or newer. Install it with Windows Update.' }
    $master = $k.GetBytes(32); $k.Dispose()
    New-KeyObject $master $Salt $Rounds
}
function New-KeyObject([byte[]]$Master, [byte[]]$Salt, [int]$Rounds) {
    @{ Master = $Master; Salt = $Salt; Rounds = $Rounds; Id = (ConvertTo-Hex (Get-Hmac $Master "id`0")).Substring(0, 16) }
}
function ConvertTo-KeyText($Key) { '{0}|{1}|{2}' -f [Convert]::ToBase64String($Key.Master), [Convert]::ToBase64String($Key.Salt), $Key.Rounds }
function ConvertFrom-KeyText([string]$Text) {
    $p = $Text.Split('|')
    if ($p.Count -ne 3) { throw 'The saved key is damaged' }
    New-KeyObject ([Convert]::FromBase64String($p[0])) ([Convert]::FromBase64String($p[1])) ([int]$p[2])
}
function Get-BlobKeys($Key, [string]$Blob) { @{ Enc = (Get-Hmac $Key.Master "enc`0$Blob"); Mac = (Get-Hmac $Key.Master "mac`0$Blob") } }
function Test-EncryptedName([string]$Blob) { $Blob -match '^[^/]+/[^/]+/_encrypted/[0-9a-f]{64}$' }

function Get-SealedSize([long]$Plain) { 4 + 16 + ([Math]::Floor([decimal]$Plain / 16) + 1) * 16 + 32 }

function Get-PieceMac($Keys, [byte[]]$Piece, [long]$Index, [bool]$Last) {
    $h = New-Object Security.Cryptography.HMACSHA256 -ArgumentList @(, $Keys.Mac)
    try {
        $head = [byte[]]([BitConverter]::GetBytes($Index) + [byte]$Last)
        $null = $h.TransformBlock($head, 0, $head.Length, $null, 0)
        $null = $h.TransformFinalBlock($Piece, 0, $Piece.Length - 32)
        , $h.Hash
    } finally { $h.Dispose() }
}
function Protect-Piece($Keys, [byte[]]$Plain, [long]$Index, [bool]$Last) {
    $aes = New-Object Security.Cryptography.AesCryptoServiceProvider
    try {
        $aes.Key = $Keys.Enc; $aes.IV = New-RandomBytes 16   # CBC with PKCS7 padding is the default
        $t = $aes.CreateEncryptor()
        $c = $t.TransformFinalBlock($Plain, 0, $Plain.Length); $t.Dispose()
        $out = New-Object byte[] (20 + $c.Length + 32)
        [BitConverter]::GetBytes([int]$Plain.Length).CopyTo($out, 0)
        $aes.IV.CopyTo($out, 4)
        [Buffer]::BlockCopy($c, 0, $out, 20, $c.Length)
        (Get-PieceMac $Keys $out $Index $Last).CopyTo($out, $out.Length - 32)
        , $out
    } finally { $aes.Dispose() }
}
function Unprotect-Piece($Keys, [byte[]]$Piece, [long]$Index, [bool]$Last) {
    $mac = Get-PieceMac $Keys $Piece $Index $Last
    $diff = 0
    for ($i = 0; $i -lt 32; $i++) { $diff = $diff -bor ($mac[$i] -bxor $Piece[$Piece.Length - 32 + $i]) }
    if ($diff) { throw 'the encrypted data is damaged or was changed' }
    $aes = New-Object Security.Cryptography.AesCryptoServiceProvider
    try {
        $iv = New-Object byte[] 16; [Buffer]::BlockCopy($Piece, 4, $iv, 0, 16)
        $aes.Key = $Keys.Enc; $aes.IV = $iv
        $t = $aes.CreateDecryptor()
        $p = $t.TransformFinalBlock($Piece, 20, $Piece.Length - 52); $t.Dispose()
        , $p
    } finally { $aes.Dispose() }
}

# Takes downloaded bytes in any portion, writes the decrypted file
function New-Opener($Keys, [long]$PlainSize) {
    @{ Keys = $Keys; Size = $PlainSize; Plain = [long]0; Index = [long]0; Piece = (New-Object byte[] 4); Have = 0; Done = $false }
}
function Add-SealedBytes($O, [byte[]]$Data, [int]$Count, $Out) {
    $at = 0
    while ($at -lt $Count) {
        if ($O.Done) { throw 'there is extra data after the end' }
        $take = [Math]::Min($Count - $at, $O.Piece.Length - $O.Have)
        [Buffer]::BlockCopy($Data, $at, $O.Piece, $O.Have, $take)
        $O.Have += $take; $at += $take
        if ($O.Have -lt $O.Piece.Length) { return }
        if ($O.Piece.Length -eq 4) {
            $len = [BitConverter]::ToInt32($O.Piece, 0)
            if ($len -lt 0 -or $len -gt $O.Size - $O.Plain) { throw 'the encrypted data is damaged or was changed' }
            $whole = New-Object byte[] ([int](Get-SealedSize $len))
            [Buffer]::BlockCopy($O.Piece, 0, $whole, 0, 4)
            $O.Piece = $whole
            continue
        }
        $len = [BitConverter]::ToInt32($O.Piece, 0)
        $last = ($O.Plain + $len) -eq $O.Size
        $p = Unprotect-Piece $O.Keys $O.Piece $O.Index $last
        $Out.Write($p, 0, $p.Length)
        $O.Plain += $p.Length; $O.Index++; $O.Done = $last
        $O.Piece = New-Object byte[] 4; $O.Have = 0
    }
}

function Protect-Manifest($Key, [string]$Blob, [byte[]]$Bytes) {
    $piece = Protect-Piece (Get-BlobKeys $Key $Blob) $Bytes 0 $true
    , [byte[]]([Text.Encoding]::ASCII.GetBytes('BJE1') + $Key.Salt + [BitConverter]::GetBytes([int]$Key.Rounds) + $piece)
}
# Uses the saved key when it fits, otherwise the password from BLOBJAGER_PASSWORD or the keyboard
function Unprotect-Manifest($Key, [string]$Blob, [byte[]]$Bytes, [switch]$Ask) {
    if ($Bytes.Length -lt 76 -or [Text.Encoding]::ASCII.GetString($Bytes, 0, 4) -ne 'BJE1') { throw 'The encrypted list of files is damaged.' }
    $salt = [byte[]]$Bytes[4..19]
    $rounds = [BitConverter]::ToInt32($Bytes, 20)
    if ($rounds -lt 100000 -or $rounds -gt 10000000) { throw 'The encrypted list of files is damaged.' }
    $piece = New-Object byte[] ($Bytes.Length - 24); [Buffer]::BlockCopy($Bytes, 24, $piece, 0, $piece.Length)
    if (-not $Key -or [Convert]::ToBase64String($Key.Salt) -ne [Convert]::ToBase64String($salt)) {
        if (-not $Ask) { throw 'it is encrypted with another password' }
        $pw = $env:BLOBJAGER_PASSWORD
        if (-not $pw) { $pw = Read-Password 'Password of this backup' }
        $Key = New-Key $pw $salt $rounds
    }
    try { $plain = Unprotect-Piece (Get-BlobKeys $Key $Blob) $piece 0 $true }
    catch { throw 'The password is wrong, or the list of files is damaged.' }
    @{ Key = $Key; Bytes = $plain }
}

function Read-Password([string]$Prompt) {
    $secure = Read-Host $Prompt -AsSecureString
    (New-Object Net.NetworkCredential('', $secure)).Password
}
function Enable-Encryption {
    if (-not (Test-Admin)) { throw 'Changing the encryption needs administrator rights.' }
    $pw = $env:BLOBJAGER_PASSWORD
    if (-not $pw) {
        Write-Host "`nFrom the next backup on, files and their names are encrypted before they leave this computer.`n"
        Write-Host 'IF YOU LOSE THE PASSWORD, YOUR BACKUPS ARE LOST.' -ForegroundColor Yellow
        Write-Host 'Nobody can recover it: not BlobJager, not Microsoft. There is no reset.' -ForegroundColor Yellow
        Write-Host "This computer remembers the key, but you need the password when this computer is broken, stolen or reinstalled."
        Write-Host "Save the password NOW, somewhere that is not on this computer: a password manager, or paper in a safe place.`n"
        $pw = Read-Password 'New password (at least 12 characters)'
        if ((Read-Password 'The same password again') -cne $pw) { throw 'The passwords are not the same. Nothing was changed.' }
        if ($pw.Length -ge 12 -and (Read-Host "`nType SAVED when the password is stored outside this computer") -cne 'SAVED') { throw 'Encryption was not turned on. Save the password first.' }
    }
    if ($pw.Length -lt 12) { throw 'The password needs at least 12 characters. Nothing was changed.' }
    $key = New-Key $pw (New-RandomBytes 16)
    Save-Settings (Get-Settings) (Protect-Text (ConvertTo-KeyText $key))
    Write-Log 'Encryption is on. The next backup is a new full backup. Backups already in Azure stay as they are, unencrypted.' 'OK'
    Write-Log 'Test it: restore one file on another computer with the password.' 'WARN'
}
function Disable-Encryption {
    if (-not (Test-Admin)) { throw 'Changing the encryption needs administrator rights.' }
    Save-Settings (Get-Settings) ''
    Write-Log 'Encryption is off. The next backup is a new full backup. Encrypted backups still need their password.' 'OK'
}

# ---------------------------------------------------------------- Azure Blob REST
$script:Http = $null
$script:Key = $null     # encryption key, or $null when backups are not encrypted
$script:Dest = $null
$script:Fatal = $false   # set when Azure itself is the problem, so going on with the next file is pointless

function Connect-Destination($S) {
    $script:Key = $null
    if ($S.ContainsKey('Key')) { $script:Key = $S.Key }
    $script:Dest = Get-Destination $S
    if (-not $script:Http) {
        $script:Http = New-Object Net.Http.HttpClient
        $script:Http.Timeout = [TimeSpan]::FromMinutes(30)
    }
}

function Get-BlobUrl([string]$Name, [string]$Query) {
    $enc = (@($Name.Split('/') | ForEach-Object { [Uri]::EscapeDataString($_) }) -join '/')
    $u = $script:Dest.Base
    if ($enc) { $u += '/' + $enc }
    $u += '?'
    if ($Query) { $u += $Query + '&' }
    $u + $script:Dest.Sas
}

function Start-Request($Job) {
    $Job.Attempt++
    $m = New-Object Net.Http.HttpRequestMessage((New-Object Net.Http.HttpMethod($Job.Method)), $Job.Url)
    $m.Headers.Add('x-ms-version', '2021-12-02')
    foreach ($k in $Job.Headers.Keys) { $m.Headers.Add($k, [string]$Job.Headers[$k]) }
    if ($null -ne $Job.Body) {
        $m.Content = New-Object Net.Http.ByteArrayContent -ArgumentList @(, $Job.Body)
        if ($Job.Md5) { $m.Content.Headers.ContentMD5 = $Job.Md5 }
    }
    $Job.Task = $script:Http.SendAsync($m, [Net.Http.HttpCompletionOption]$Job.Completion)
}

function New-Job([string]$Method, [string]$Url, $Body, $Headers, $Tag, [string]$Completion = 'ResponseContentRead') {
    if (-not $Headers) { $Headers = @{} }
    $j = @{ Method = $Method; Url = $Url; Body = $Body; Headers = $Headers; Tag = $Tag; Attempt = 0; Task = $null; Md5 = $null; Completion = $Completion }
    if ($Body -and $Body.Length) {
        $h = [Security.Cryptography.MD5]::Create(); $j.Md5 = $h.ComputeHash($Body); $h.Dispose()
    }
    $j
}

# Checks a finished request. Returns a response, or $null when it was started again.
# Throws when continuing makes no sense (bad SAS, no network).
function Receive-Job2($Job) {
    $why = ''; $code = 0; $res = $null
    if ($Job.Task.Status -eq 'RanToCompletion') {
        $res = $Job.Task.Result
        $code = [int]$res.StatusCode
        if ($res.IsSuccessStatusCode) { return @{ Ok = $true; Code = $code; Response = $res; Error = '' } }
        $x = ''
        $v = $null
        if ($res.Headers.TryGetValues('x-ms-error-code', [ref]$v)) { $x = @($v)[0] }
        $why = "HTTP $code $x".Trim()
        $res.Dispose()
        if ($code -eq 401 -or $code -eq 403) {
            $script:Fatal = $true
            throw "Azure refused the SAS token ($why). It may have expired, been replaced by a newer one, lack permissions (needs Read, Create, Write, List), or be limited to another IP address."
        }
        if ($x -eq 'ContainerNotFound') { $script:Fatal = $true; throw 'The container does not exist. Create it in the Azure portal first.' }
        if ($code -ne 408 -and $code -ne 429 -and $code -lt 500) { return @{ Ok = $false; Code = $code; Response = $null; Error = $why } }
    } elseif ($Job.Task.IsFaulted) {
        $e = $Job.Task.Exception
        while ($e.InnerException) { $e = $e.InnerException }
        $why = $e.Message
    } else { $why = 'timed out' }
    if ($Job.Attempt -ge $MaxAttempts) { $script:Fatal = $true; throw "Cannot reach Azure: $why" }
    $wait = [Math]::Min(60, [Math]::Pow(2, $Job.Attempt))
    Write-Log "Upload/download interrupted ($why), retrying in $wait s" 'WARN'
    Start-Sleep -Seconds $wait
    Start-Request $Job
    $null
}

function Invoke-Azure([string]$Method, [string]$Url, $Body, $Headers, [string]$Completion = 'ResponseContentRead') {
    $j = New-Job $Method $Url $Body $Headers $null $Completion
    Start-Request $j
    while ($true) {
        while (-not $j.Task.IsCompleted) { Start-Sleep -Milliseconds 15 }
        $r = Receive-Job2 $j
        if ($r) { return $r }
    }
}

# Waits until fewer than $Limit requests are running; calls $OnDone for each finished one
function Wait-Pool($Pool, [int]$Limit, [scriptblock]$OnDone) {
    while ($Pool.Count -gt 0 -and $Pool.Count -ge $Limit) {
        $tasks = [Threading.Tasks.Task[]]@($Pool | ForEach-Object { $_.Task })
        $i = [Threading.Tasks.Task]::WaitAny($tasks, 500)
        if ($i -lt 0) { continue }
        $job = $Pool[$i]
        $r = Receive-Job2 $job
        if ($r) { $Pool.RemoveAt($i); & $OnDone $job $r }
    }
}

function Get-UploadHeaders {
    $h = @{ 'x-ms-blob-type' = 'BlockBlob' }
    if ($script:Dest.Tier -and $script:Dest.Tier -ne 'Default') { $h['x-ms-access-tier'] = $script:Dest.Tier }
    $h
}

function Get-BlobNames([string]$Prefix) {
    $names = New-Object Collections.Generic.List[string]
    $marker = ''
    do {
        $q = 'restype=container&comp=list&prefix=' + [Uri]::EscapeDataString($Prefix)
        if ($marker) { $q += '&marker=' + [Uri]::EscapeDataString($marker) }
        $r = Invoke-Azure 'GET' (Get-BlobUrl '' $q) $null $null
        if (-not $r.Ok) { throw "Cannot list the container: $($r.Error)" }
        $text = $Utf8.GetString($r.Response.Content.ReadAsByteArrayAsync().Result).TrimStart([char]0xFEFF)
        $xml = New-Object Xml.XmlDocument
        $xml.LoadXml($text)
        foreach ($n in $xml.SelectNodes('//Blob/Name')) { $names.Add($n.InnerText) }
        $m = $xml.SelectSingleNode('//NextMarker')
        $marker = ''
        if ($m) { $marker = $m.InnerText }
    } while ($marker)
    , $names.ToArray()
}

function Test-Destination($S) {
    Connect-Destination $S
    $n = "$env:COMPUTERNAME/_connection-test.txt"
    $r = Invoke-Azure 'PUT' (Get-BlobUrl $n '') $Utf8.GetBytes("ok $(Get-Date -Format s)") (Get-UploadHeaders)
    if (-not $r.Ok) { throw "Writing a test file failed: $($r.Error)" }
    $r = Invoke-Azure 'GET' (Get-BlobUrl $n '') $null $null
    if (-not $r.Ok) { throw "Reading the test file back failed: $($r.Error)" }
    $null = Get-BlobNames "$env:COMPUTERNAME/_manifests/"
}

# ---------------------------------------------------------------- manifest files
# One line per file: blob name, size, last-write ticks, original path.
# Every run stores the complete list, so any day can be restored from its manifest alone.
function New-FileMap { New-Object 'Collections.Generic.Dictionary[string,object]' ([StringComparer]::OrdinalIgnoreCase) }

function Read-ManifestStream($Stream) {
    $m = @{ Dest = ''; Id = ''; FullId = ''; Files = (New-FileMap) }
    $r = New-Object IO.StreamReader($Stream, $Utf8)
    try {
        while ($null -ne ($line = $r.ReadLine())) {
            $p = $line.Split("`t")
            if ($p.Count -ne 4) { continue }   # also skips a half-written last line
            if ($p[0] -eq '#') { $m.Dest = $p[1]; $m.Id = $p[2]; $m.FullId = $p[3]; continue }
            $m.Files[(ConvertFrom-SafeText $p[3])] = @($p[0], [long]$p[1], [long]$p[2])
        }
    } finally { $r.Dispose() }
    $m
}

function Read-ManifestGz($Stream) {
    Read-ManifestStream (New-Object IO.Compression.GZipStream($Stream, [IO.Compression.CompressionMode]::Decompress))
}

function Write-ManifestGz([string]$File, $M) {
    $gz = New-Object IO.Compression.GZipStream([IO.File]::Create($File), [IO.Compression.CompressionMode]::Compress)
    $w = New-Object IO.StreamWriter($gz, $Utf8)
    try {
        $w.WriteLine("#`t$($M.Dest)`t$($M.Id)`t$($M.FullId)")
        foreach ($k in $M.Files.Keys) { $v = $M.Files[$k]; $w.WriteLine("$($v[0])`t$($v[1])`t$($v[2])`t$(ConvertTo-SafeText $k)") }
    } finally { $w.Dispose() }
}

# ---------------------------------------------------------------- scanning
function ConvertTo-ExclusionRules($Patterns) {
    $names = @(); $paths = @()
    foreach ($p in $Patterns) {
        $p = $p.TrimEnd('\')
        # \**\ also matches no folder in between: C:\Data\**\*.iso includes C:\Data\a.iso
        $rx = [regex]::Escape($p).Replace('\\\*\*\\', '\\(?:.*\\)?').Replace('\*\*', '.*').Replace('\*', '[^\\]*').Replace('\?', '[^\\]')
        if ($p.Contains('\')) { $paths += $rx } else { $names += $rx }
    }
    $o = [Text.RegularExpressions.RegexOptions]'IgnoreCase, CultureInvariant, Compiled'
    $r = @{ Name = $null; Path = $null }
    if ($names) { $r.Name = New-Object regex(('^(?:' + ($names -join '|') + ')$'), $o) }
    if ($paths) { $r.Path = New-Object regex(('^(?:' + ($paths -join '|') + ')$'), $o) }
    $r
}

# 'iso, .mp4 *.bak' -> *.iso *.mp4 *.bak, or only below one folder: C:\Data\**\*.iso
function Get-TypePatterns([string]$Text, [string]$Folder) {
    $out = @()
    foreach ($t in ($Text -split '[\s,;]+')) {
        if (-not $t) { continue }
        $e = $t -replace '^\*?\.?', ''
        if (-not $e -or $e -match '[\\/:*?"<>|]') { throw "This is not a file type: $t`nType the end of the file name, for example: iso, mp4" }
        $out += $(if ($Folder) { $Folder.TrimEnd('\') + '\**\' }) + "*.$e"
    }
    if (-not $out) { throw 'Type at least one file type, for example: iso, mp4' }
    , $out
}
# The paths as the backup will use them
function Get-CleanPaths([string]$Text) {
    $out = @()
    foreach ($l in ($Text -split "`r?`n")) {
        $t = [Environment]::ExpandEnvironmentVariables($l.Trim().Trim('"')).Replace('/', '\').TrimEnd('\')
        if ($t -and -not $t.StartsWith('#')) { $out += $t }
    }
    , $out
}
# Skipping only works inside a chosen path; says so instead of adding a line that does nothing
function Assert-CanSkip([string]$Folder, $Paths) {
    $f = $Folder.TrimEnd('\')
    if ($Paths -contains $f) { throw "$Folder is in the list of step 2. Remove it there if you don't want to back it up." }
    foreach ($p in $Paths) { if ($f.StartsWith("$p\", [StringComparison]::OrdinalIgnoreCase)) { return } }
    throw "$Folder is not inside a folder you back up (step 2), so there is nothing to skip."
}
function Add-Lines([string]$Text, $Lines) {
    $have = @($Text -split "`r?`n" | ForEach-Object { $_.Trim() })
    $new = @($Lines | Where-Object { $have -notcontains $_ } | Select-Object -Unique)
    $t = $Text.TrimEnd()
    if ($t) { $t += "`r`n" }
    if ($new) { $t += ($new -join "`r`n") + "`r`n" }
    $t
}

# Damaged files can have a date .NET cannot represent; 0 means unknown
function Get-WriteTicks($File) { try { $File.LastWriteTimeUtc.Ticks } catch { [long]0 } }

function Get-SourceFiles($Roots, $Rules) {
    $res = @{
        Files     = New-FileMap                                  # path -> @(size, ticks)
        Missing   = New-Object Collections.Generic.List[string]  # roots/folders that could not be read
        CloudOnly = New-Object Collections.Generic.List[string]  # OneDrive files not on this disk
        Skipped   = 0                                            # files that cannot be backed up
    }
    $stack = New-Object Collections.Generic.Stack[string]
    $started = [Diagnostics.Stopwatch]::StartNew(); $last = 0
    foreach ($root in $Roots) {
        $root = $root.Replace('/', '\').TrimEnd('\')
        if ($root.EndsWith(':')) { $root += '\' }
        $w = Get-Win32Path $root
        if ([IO.Directory]::Exists($w)) { $stack.Push($root) }
        elseif ([IO.File]::Exists($w)) {
            $fi = New-Object IO.FileInfo($w)
            $res.Files[$root] = @($fi.Length, (Get-WriteTicks $fi))
        } else {
            Write-Log "Not found, skipped: $root" 'WARN'
            $res.Missing.Add($root)
        }
        while ($stack.Count) {
            $dir = $stack.Pop()
            try { $items = (New-Object IO.DirectoryInfo((Get-Win32Path $dir))).GetFileSystemInfos() }
            catch {
                Write-Log "Cannot open folder ${dir}: $((Get-RootException $_).Message)" 'WARN'
                $res.Missing.Add($dir)
                continue
            }
            $base = $dir.TrimEnd('\') + '\'
            $seen = New-Object 'Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
            foreach ($it in $items) {
                $name = $it.Name
                if ($Rules.Name -and $Rules.Name.IsMatch($name)) { continue }
                $full = $base + $name
                if ($Rules.Path -and $Rules.Path.IsMatch($full)) { continue }
                try { $a = [int]$it.Attributes; $size = [long]0; if (-not ($a -band 0x10)) { $size = $it.Length } }
                catch { Write-Log "Cannot read ${full}: $((Get-RootException $_).Message)" 'WARN'; $res.Missing.Add($full); $res.Skipped++; continue }
                if (($a -band 0x400) -and [BlobJagerNative]::IsLink((Get-Win32Path $full))) { continue }
                if ($a -band 0x10) { $stack.Push($full); continue }
                # Offline / recall flags: opening the file would download it from OneDrive
                if ($a -band 0x441000) { $res.CloudOnly.Add($full); continue }
                # A folder can be case-sensitive (WSL, Git); elsewhere Windows cannot hold both names
                if ($res.Files.ContainsKey($full) -and -not $seen.Add($full)) {
                    Write-Log "Skipped ${full}: another file has the same name apart from upper and lower case" 'WARN'
                    $res.Skipped++
                    continue
                }
                $null = $seen.Add($full)
                $res.Files[$full] = @($size, (Get-WriteTicks $it))
            }
            if ($started.ElapsedMilliseconds - $last -gt 1000) {
                $last = $started.ElapsedMilliseconds
                Write-Progress -Activity 'Scanning' -Status "$($res.Files.Count) files" -CurrentOperation $dir
            }
        }
    }
    Write-Progress -Activity 'Scanning' -Completed
    $res
}

# ---------------------------------------------------------------- shadow copies (open/locked files)
$script:Vss = @{}
function New-Snapshots($Roots) {
    Remove-Snapshots
    foreach ($d in @($Roots | Where-Object { $_ -match '^[A-Za-z]:' } | ForEach-Object { $_.Substring(0, 2).ToUpper() } | Sort-Object -Unique)) {
        try {
            $r = Invoke-CimMethod -ClassName Win32_ShadowCopy -MethodName Create -Arguments @{ Volume = "$d\"; Context = 'ClientAccessible' }
            if ($r.ReturnValue -ne 0) { throw "code $($r.ReturnValue)" }
            $link = Join-Path $DataDir ('vss-' + $d.Substring(0, 1))
            [IO.File]::AppendAllText($VssFile, "$($r.ShadowID)`t$link`r`n")
            $sc = Get-CimInstance Win32_ShadowCopy -Filter "ID='$($r.ShadowID)'"
            $null = & cmd.exe /c mklink /d "$link" "$($sc.DeviceObject)\" 2>&1
            if (-not [IO.Directory]::Exists("$link\")) { throw 'could not mount it' }
            $script:Vss[$d] = $link
        } catch {
            Write-Log "No snapshot for $d ($((Get-RootException $_).Message)). Files that are open in an app may be skipped." 'WARN'
        }
    }
}
function Remove-Snapshots {
    $script:Vss = @{}
    if (-not [IO.File]::Exists($VssFile)) { return }
    foreach ($l in [IO.File]::ReadAllLines($VssFile)) {
        $p = $l.Split("`t")
        if ($p.Count -ne 2) { continue }
        try { [IO.Directory]::Delete($p[1]) } catch { Write-Verbose 'Snapshot link already gone' }   # removes the link only
        try { Get-CimInstance Win32_ShadowCopy -Filter "ID='$($p[0])'" | Remove-CimInstance } catch { Write-Verbose 'Snapshot already gone' }
    }
    [IO.File]::Delete($VssFile)
}

# Opens the snapshot version if there is one, otherwise the live file
function Open-Source([string]$Path) {
    $try = @()
    if ($Path.Length -gt 2 -and $script:Vss.ContainsKey($Path.Substring(0, 2).ToUpper())) {
        $try += $script:Vss[$Path.Substring(0, 2).ToUpper()] + $Path.Substring(2)
    }
    $try += $Path
    foreach ($p in $try) {
        try {
            $w = Get-Win32Path $p
            $ticks = Get-WriteTicks (New-Object IO.FileInfo($w))
            $fs = New-Object IO.FileStream($w, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]'ReadWrite, Delete')
            return @{ Stream = $fs; Size = $fs.Length; Ticks = $ticks }
        } catch { $err = $_ }
    }
    throw $err
}

function Read-Block($Stream, [long]$Count) {
    $buf = New-Object byte[] $Count
    $at = 0
    while ($at -lt $Count) {
        $n = $Stream.Read($buf, $at, $Count - $at)
        if ($n -le 0) { throw 'The file became shorter while it was being read' }
        $at += $n
    }
    , $buf
}

# Blocks of a large file that an interrupted run already uploaded: id -> size
function Get-UploadedBlocks([string]$Blob) {
    $have = @{}
    $r = Invoke-Azure 'GET' (Get-BlobUrl $Blob 'comp=blocklist&blocklisttype=uncommitted') $null $null
    if ($r.Ok) {
        $xml = New-Object Xml.XmlDocument
        $xml.LoadXml($Utf8.GetString($r.Response.Content.ReadAsByteArrayAsync().Result).TrimStart([char]0xFEFF))
        $r.Response.Dispose()
        foreach ($b in $xml.SelectNodes('//UncommittedBlocks/Block')) { $have[$b.SelectSingleNode('Name').InnerText] = [long]$b.SelectSingleNode('Size').InnerText }
        if ($have.Count) { Write-Log "Continuing a large file, $($have.Count) blocks are already in Azure" }
    }
    $have
}

# ---------------------------------------------------------------- backup
# The key is part of it: with another password, or without one, nothing from earlier backups can be reused
function Get-DestId([string]$Base, $Key) {
    $d = "$Base/$env:COMPUTERNAME"
    if ($Key) { $d += "#$($Key.Id)" }
    $d
}

function Get-Plan($Prev, $DestId, $ModeWanted) {
    $month = (Get-Date).ToString('yyyy-MM')
    $usable = $Prev -and $Prev.Dest -eq $DestId -and $Prev.FullId
    if ($ModeWanted -eq 'Full') { return @{ Kind = 'FULL'; Why = 'requested' } }
    if (-not $usable) { return @{ Kind = 'FULL'; Why = 'no earlier backup in this container' } }
    if ($ModeWanted -eq 'Auto' -and $Prev.FullId.Substring(0, 7) -ne $month) { return @{ Kind = 'FULL'; Why = 'first backup of this month' } }
    @{ Kind = 'DIFF'; Why = "changes since $($Prev.Id)" }
}

function Read-RemoteManifest([string]$Name, [string]$Id, [switch]$Ask) {
    $blob = "$Name/_manifests/$Id.tsv.gz.enc"
    $r = Invoke-Azure 'GET' (Get-BlobUrl $blob '') $null $null
    if ($r.Ok) {
        $u = Unprotect-Manifest $script:Key $blob ($r.Response.Content.ReadAsByteArrayAsync().Result) -Ask:$Ask
        $m = Read-ManifestGz (New-Object IO.MemoryStream -ArgumentList @(, $u.Bytes))
        $m.Key = $u.Key
        return $m
    }
    $r = Invoke-Azure 'GET' (Get-BlobUrl "$Name/_manifests/$Id.tsv.gz" '') $null $null
    if (-not $r.Ok) { throw "Backup '$Id' was not found ($($r.Error))." }
    $m = Read-ManifestGz ($r.Response.Content.ReadAsStreamAsync().Result)
    $m.Key = $null
    $m
}

# The list of the last finished backup: from this computer, or from Azure when that copy is lost or damaged
function Read-State([string]$DestId) {
    if ([IO.File]::Exists($StateFile)) {
        try {
            $m = Read-ManifestGz ([IO.File]::OpenRead($StateFile))
            if ($m.FullId) { return $m }
            throw 'it is incomplete'
        } catch { Write-Log "The local file list is damaged: $((Get-RootException $_).Message)" 'WARN' }
    }
    if (-not $DestId) { return $null }
    $runs = Get-Runs $env:COMPUTERNAME
    foreach ($id in @($runs | Select-Object -First 3)) {
        try {
            $m = Read-RemoteManifest $env:COMPUTERNAME $id
            if ($m.Dest -ne $DestId -or -not $m.FullId) { throw 'it belongs to another container' }
            Write-Log "Using the file list of backup $id from Azure"
            return $m
        } catch { if ($script:Fatal) { throw }; Write-Log "Cannot use the file list of $id from Azure: $((Get-RootException $_).Message)" 'WARN' }
    }
    $null
}

# LastProven: when a restore test last succeeded. TestBad: files that failed the last test, one per line
function New-Status { @{ LastSuccess = ''; LastRun = ''; Result = ''; Message = ''; LastProven = ''; TestMessage = ''; TestBad = '' } }
function Set-Status($Values) {
    $s = Get-Status
    if (-not $s) { $s = New-Status }
    foreach ($k in $Values.Keys) { $s[$k] = $Values[$k] }
    Write-FileSafely $StatusFile ($s | ConvertTo-Json)
}
function Get-Status {
    if (-not [IO.File]::Exists($StatusFile)) { return $null }
    try {
        $j = [IO.File]::ReadAllText($StatusFile) | ConvertFrom-Json
        $s = New-Status
        # A file from an older version doesn't have every value
        foreach ($k in @($s.Keys)) { if ($j.PSObject.Properties[$k]) { $s[$k] = [string]$j.$k } }
        $s
    } catch { $null }
}

# ---------------------------------------------------------------- alarm
# Tells a monitoring service that all is well, or (/fail) that it isn't. When the service hears nothing for too long it
# warns the user, so the alarm also works when this computer is dead. Nothing about the backup is sent.
function Invoke-Heartbeat([string]$Url, [bool]$Good) {
    $u = New-Object UriBuilder $Url
    if (-not $Good) { $u.Path = $u.Path.TrimEnd('/') + '/fail' }
    for ($try = 1; ; $try++) {
        try { $null = Invoke-WebRequest -Uri $u.Uri.AbsoluteUri -UserAgent $AppName -TimeoutSec 15 -UseBasicParsing; return }
        catch { if ($try -ge 3) { throw }; Start-Sleep -Seconds 3 }
    }
}
# A problem with the alarm must never fail the backup: the service then warns by itself
function Send-Heartbeat([string]$Url, [bool]$Good) {
    if (-not $Url) { return }
    try { Invoke-Heartbeat $Url $Good } catch { Write-Log "Could not reach the alarm service: $((Get-RootException $_).Message)" 'WARN' }
}
function Assert-HeartbeatUrl([string]$Url) {
    $u = $null
    if (-not [Uri]::TryCreate($Url, [UriKind]::Absolute, [ref]$u) -or $u.Scheme -notin 'https', 'http') { throw 'This is not a web address. Copy the ping URL of your check, for example https://hc-ping.com/...' }
}

# ---------------------------------------------------------------- restore test
function Get-StreamHash($Stream) {
    $sha = [Security.Cryptography.SHA256]::Create()
    try { [BitConverter]::ToString($sha.ComputeHash($Stream)) } finally { $sha.Dispose() }
}

# Downloads some files of a backup and compares them with the originals, as far as those did not change since. Azure's own
# checksum is not enough: it is calculated again when somebody overwrites a file there.
function Test-Backup([string]$Id, $First) {
    $res = @{ Good = 0; Same = 0; Bad = New-Object Collections.Generic.List[string] }
    $m = Read-RemoteManifest $env:COMPUTERNAME $Id
    $pick = New-Object 'Collections.Generic.HashSet[string]' ([StringComparer]::Ordinal)
    foreach ($p in $First) { if ($m.Files.ContainsKey($p)) { $null = $pick.Add($p) } }
    $can = @($m.Files.Keys | Where-Object { $m.Files[$_][1] -le $TestMaxSize })
    if ($can.Count) { foreach ($p in @(Get-Random -InputObject $can -Count $TestCount)) { $null = $pick.Add($p) } }
    $dir = "$DataDir\restore-test"
    try {
        foreach ($p in $pick) {
            $e = $m.Files[$p]; $why = ''
            $url = Get-BlobUrl $e[0] ''
            $r = Invoke-Azure 'GET' $url $null $null 'ResponseHeadersRead'
            if (-not $r.Ok) { $why = "it cannot be downloaded ($($r.Error))" }
            else {
                $keys = $null
                if ($m.Key -and (Test-EncryptedName $e[0])) { $keys = Get-BlobKeys $m.Key $e[0] }
                $size = $r.Response.Content.Headers.ContentLength
                try {
                    # Checked first: a file that is too short looks like a lost connection later
                    if (-not $keys -and $size -ne $e[1]) { $r.Response.Dispose(); throw "size in Azure is $size, expected $($e[1])" }
                    Save-Download $r.Response "$dir\file" $e $url $keys
                } catch {
                    $why = (Get-RootException $_).Message
                    if ($script:Fatal -or $why -like 'stopped at *' -or $why -eq 'the disk is full') { throw }   # says nothing about the backup
                }
            }
            if (-not $why) {
                $src = $null; $copy = $null
                try { $src = Open-Source $p } catch { Write-Verbose 'No longer on this computer, or in use' }
                try {
                    if ($src -and $src.Size -eq $e[1] -and $src.Ticks -eq $e[2]) {
                        $copy = [IO.File]::OpenRead((Get-Win32Path "$dir\file"))
                        if ((Get-StreamHash $src.Stream) -eq (Get-StreamHash $copy)) { $res.Same++ }
                        else { $why = 'the backup is not the same as the file on this computer, although its date and size are' }
                    }
                } finally { if ($src) { $src.Stream.Dispose() }; if ($copy) { $copy.Dispose() } }
            }
            if ($why) { $res.Bad.Add($p); Write-Log "Restore test, $p : $why" 'ERROR' } else { $res.Good++ }
        }
    } finally { if ([IO.Directory]::Exists((Get-Win32Path $dir))) { [IO.Directory]::Delete((Get-Win32Path $dir), $true) } }
    $res
}

# Runs once in $TestEvery days, and after every backup while files are bad. Returns $false only when a file is bad: a test that
# could not finish is tried again after the next backup.
function Invoke-RestoreTest([switch]$Now) {
    try {
        $s = Get-Status
        if (-not $s) { $s = New-Status }
        $first = @($s.TestBad -split "`n" | Where-Object { $_ })
        if (-not $Now -and -not $first -and $s.LastProven -and ([datetime]$s.LastProven) -gt (Get-Date).AddDays(-$TestEvery)) { return $true }
        $runs = Get-Runs $env:COMPUTERNAME
        if (-not $runs) { throw 'there is no finished backup yet' }
        Write-Log "Testing if files from $($runs[0]) can be restored"
        $t = Test-Backup $runs[0] $first
        if ($t.Bad.Count) {
            $text = "$($t.Bad.Count) of $($t.Good + $t.Bad.Count) files could not be restored correctly"
            Set-Status @{ TestMessage = "FAILED: $text"; TestBad = ($t.Bad -join "`n") }
            Set-Alert "The restore test failed: $text.`r`n$($t.Bad -join "`r`n")`r`n`r`nThe reason is in the log. To upload everything again, open BlobJager and click 'Full backup now'. If you did not expect this, first find out if somebody changed your files or your backups."
            return $false
        }
        $text = "$($t.Good) files restored correctly, $($t.Same) compared with the originals"
        Write-Log "Restore test: $text" 'OK'
        Set-Status @{ LastProven = (Get-Date -Format s); TestMessage = $text; TestBad = '' }
    } catch {
        Write-Log "The restore test could not be done; it is tried again after the next backup: $((Get-RootException $_).Message)" 'WARN'
    }
    $true
}

# The task runs as SYSTEM and cannot show a message, so it puts a note on the desktop
function Set-Alert([string]$Text) {
    try {
        if ($Text) { [IO.File]::WriteAllText($AlertFile, "$(Get-Date -Format 'yyyy-MM-dd HH:mm')`r`n$Text`r`n`r`nLogs: $LogDir`r`n", $Utf8) }
        elseif ([IO.File]::Exists($AlertFile)) { [IO.File]::Delete($AlertFile) }
    } catch { Write-Log 'Could not update the note on the desktop' 'WARN' }
}

function Invoke-Backup {
    $roots = Get-Lines $PathsFile
    if (-not $roots) { throw "Nothing to back up: $PathsFile is empty." }
    $rules = ConvertTo-ExclusionRules (Get-Lines $ExcludeFile)
    $settings = Get-Settings
    if ($settings.KeyLost) { throw 'Encryption is on, but its key cannot be read on this computer. Turn encryption on again, or turn it off.' }
    Connect-Destination $settings
    $destId = Get-DestId $script:Dest.Base $settings.Key
    $prev = Read-State $destId
    $plan = Get-Plan $prev $destId $Mode
    $id = (Get-Date).ToString('yyyy-MM-dd_HHmmss') + '-' + $plan.Kind
    $done = New-FileMap

    # Continue an interrupted run instead of uploading everything again
    if ([IO.File]::Exists($JournalFile)) {
        $j = Read-ManifestStream ([IO.File]::OpenRead($JournalFile))
        $began = [datetime]::MinValue
        $null = [datetime]::TryParseExact($j.Id.Split('-_'.ToCharArray())[0..2] -join '-', 'yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::None, [ref]$began)
        # An unfinished full backup is always finished first, also by the daily task
        if ($Mode -eq 'Auto' -and $j.Dest -eq $destId -and $j.Id.EndsWith('FULL') -and $began -gt (Get-Date).AddDays(-14) -and $plan.Kind -ne 'FULL') {
            $plan = @{ Kind = 'FULL'; Why = 'finishing the interrupted full backup' }
            $id = (Get-Date).ToString('yyyy-MM-dd_HHmmss') + '-FULL'
        }
        if ($j.Dest -eq $destId -and $j.Id.EndsWith($plan.Kind) -and $began -gt (Get-Date).AddDays(-14)) {
            $done = $j.Files
            Write-Log "Continuing interrupted backup $($j.Id) ($($done.Count) files already uploaded)"
            if ($j.Id.StartsWith((Get-Date).ToString('yyyy-MM'))) { $id = $j.Id }
            # A run that crosses into a new month finishes as this month's backup and reuses what was uploaded
            [IO.File]::AppendAllText($JournalFile, "`r`n#`t$destId`t$id`t-`r`n", $Utf8)
        } else { [IO.File]::Delete($JournalFile) }
    }
    Write-Log "Backup $id to $($script:Dest.Base) ($($plan.Why))"
    Set-Status @{ LastRun = (Get-Date -Format s); Result = 'RUNNING'; Message = "$id started" }
    if (-not [IO.File]::Exists($JournalFile)) { [IO.File]::WriteAllText($JournalFile, "#`t$destId`t$id`t-`r`n", $Utf8) }

    New-Snapshots $roots
    $scan = Get-SourceFiles $roots $rules
    if ($scan.Files.Count -eq 0) { throw 'No files were found in the listed paths.' }

    $new = @{ Dest = $destId; Id = $id; FullId = $id; Files = (New-FileMap) }
    $old = New-FileMap
    if ($plan.Kind -eq 'DIFF') { $new.FullId = $prev.FullId; $old = $prev.Files }

    $small = New-Object Collections.Generic.List[string]
    $large = New-Object Collections.Generic.List[string]
    [long]$todo = 0
    foreach ($p in $scan.Files.Keys) {
        $f = $scan.Files[$p]
        $known = $null
        if (-not $done.TryGetValue($p, [ref]$known)) { $null = $old.TryGetValue($p, [ref]$known) }
        if ($known -and $known[1] -eq $f[0] -and $known[2] -eq $f[1]) { $new.Files[$p] = $known; continue }
        $todo += $f[0]
        if ($f[0] -le $BlockSize) { $small.Add($p) } else { $large.Add($p) }
    }
    $count = $small.Count + $large.Count
    Write-Log "$($scan.Files.Count) files found, $count to upload ($(Format-Size $todo))"

    $st = @{ Files = 0; Bytes = [long]0; Failed = $scan.Skipped; Gone = 0; Clock = [Diagnostics.Stopwatch]::StartNew(); Last = 0 }
    $journalStream = New-Object IO.FileStream($JournalFile, [IO.FileMode]::Append, [IO.FileAccess]::Write, [IO.FileShare]::Read)
    $journal = New-Object IO.StreamWriter($journalStream, $Utf8)
    $journal.AutoFlush = $true

    $fail = {
        param($p, $why)
        $st.Failed++
        Write-Log "Skipped $p : $why" 'WARN'
        $o = $null
        # Keep the previous version in the list; the file is tried again next time
        if ($old.TryGetValue($p, [ref]$o)) { $new.Files[$p] = $o }
    }
    $ok = {
        param($p, $blob, $size, $ticks)
        $new.Files[$p] = @($blob, $size, $ticks)
        $journal.WriteLine("$blob`t$size`t$ticks`t$(ConvertTo-SafeText $p)")
        $st.Files++; $st.Bytes += $size
    }
    $progress = {
        if ($st.Clock.ElapsedMilliseconds - $st.Last -gt 1000) {
            $st.Last = $st.Clock.ElapsedMilliseconds
            $journalStream.Flush($true)   # survives a power cut
            $pct = 100
            if ($todo -gt 0) { $pct = [int][Math]::Min(100.0, 100.0 * $st.Bytes / $todo) }
            Write-Progress -Activity "Backup $id" -Status "$($st.Files) of $count files, $(Format-Size $st.Bytes) of $(Format-Size $todo)" -PercentComplete $pct
        }
    }
    $smallDone = {
        param($job, $r)
        $t = $job.Tag
        if ($r.Ok) { $r.Response.Dispose(); & $ok $t.Path $t.Blob $t.Size $t.Ticks } else { & $fail $t.Path $r.Error }
        & $progress
    }

    try {
        $pool = New-Object Collections.Generic.List[object]
        foreach ($p in $small) {
            $src = $null
            try {
                $src = Open-Source $p
                if ($src.Size -gt $BlockSize) { $large.Add($p); continue }   # grew since the scan
                $bytes = Read-Block $src.Stream $src.Size
            } catch {
                $e = Get-RootException $_
                if ($e -is [IO.FileNotFoundException] -or $e -is [IO.DirectoryNotFoundException]) { $st.Gone++ } else { & $fail $p $e.Message }
                continue
            } finally { if ($src) { $src.Stream.Dispose() } }
            $blob = Get-BlobName $id $p
            if ($script:Key) { $bytes = Protect-Piece (Get-BlobKeys $script:Key $blob) $bytes 0 $true }
            $job = New-Job 'PUT' (Get-BlobUrl $blob '') $bytes (Get-UploadHeaders) @{ Path = $p; Blob = $blob; Size = $src.Size; Ticks = $src.Ticks }
            Start-Request $job
            $pool.Add($job)
            Wait-Pool $pool $Parallel $smallDone
        }
        Wait-Pool $pool 1 $smallDone

        foreach ($p in $large) {
            $src = $null; $md5 = $null
            try {
                $src = Open-Source $p
                $blob = Get-BlobName $id $p
                $bs = [long][Math]::Max([double]$BlockSize, [Math]::Ceiling([double]$src.Size / 50000))
                $md5 = [Security.Cryptography.MD5]::Create()
                $ids = New-Object Text.StringBuilder
                $blockErr = @{ Text = '' }
                $blockDone = { param($job, $r) if ($r.Ok) { $r.Response.Dispose() } else { $blockErr.Text = $r.Error } }
                # The block name holds the file's date and size, so blocks of an interrupted upload are only
                # reused for exactly the same version of the file. Azure keeps them for a week.
                $have = Get-UploadedBlocks $blob
                $keys = $null
                if ($script:Key) { $keys = Get-BlobKeys $script:Key $blob }
                [long]$at = 0; $n = 0
                while ($at -lt $src.Size -and -not $blockErr.Text) {
                    $len = [Math]::Min([long]$bs, [long]($src.Size - $at))
                    try { $bytes = Read-Block $src.Stream $len } catch { $blockErr.Text = (Get-RootException $_).Message; break }
                    if (-not $keys) { $null = $md5.TransformBlock($bytes, 0, $bytes.Length, $null, 0) }
                    $bid = [Convert]::ToBase64String([Text.Encoding]::ASCII.GetBytes(('{0:x16}{1:x12}{2:D6}' -f $src.Ticks, $src.Size, $n)))
                    $null = $ids.Append("<Latest>$bid</Latest>")
                    $sent = $len
                    if ($keys) { $sent = [long](Get-SealedSize $len) }
                    if ($have[$bid] -ne $sent) {
                        if ($keys) { $bytes = Protect-Piece $keys $bytes $n (($at + $len) -eq $src.Size) }
                        $job = New-Job 'PUT' (Get-BlobUrl $blob ('comp=block&blockid=' + [Uri]::EscapeDataString($bid))) $bytes $null $null
                        Start-Request $job
                        $pool.Add($job)
                        Wait-Pool $pool $Parallel $blockDone
                    }
                    $at += $len; $n++
                    if ($st.Clock.ElapsedMilliseconds - $st.Last -gt 1000) {
                        $st.Last = $st.Clock.ElapsedMilliseconds
                        Write-Progress -Activity "Backup $id" -Status "$(Format-Size ($st.Bytes + $at)) of $(Format-Size $todo)" -CurrentOperation $p -PercentComplete ([int][Math]::Min(100.0, 100.0 * ($st.Bytes + $at) / [Math]::Max([long]1, $todo)))
                    }
                }
                Wait-Pool $pool 1 $blockDone
                if ($blockErr.Text) { & $fail $p $blockErr.Text; continue }
                $null = $md5.TransformFinalBlock((New-Object byte[] 0), 0, 0)
                $h = Get-UploadHeaders
                $h.Remove('x-ms-blob-type')
                if (-not $keys) { $h['x-ms-blob-content-md5'] = [Convert]::ToBase64String($md5.Hash) }   # encrypted pieces have their own check
                $r = Invoke-Azure 'PUT' (Get-BlobUrl $blob 'comp=blocklist') $Utf8.GetBytes("<?xml version=""1.0"" encoding=""utf-8""?><BlockList>$ids</BlockList>") $h
                if ($r.Ok) { $r.Response.Dispose(); & $ok $p $blob $src.Size $src.Ticks } else { & $fail $p $r.Error }
            } catch {
                if ($script:Fatal) { throw }
                # One problem file must not stop the whole backup
                $why = (Get-RootException $_).Message
                foreach ($job in $pool) { try { $job.Task.Wait() } catch { Write-Verbose 'Block abandoned' } }
                $pool.Clear()
                & $fail $p $why
            } finally {
                if ($src) { $src.Stream.Dispose() }
                if ($md5) { $md5.Dispose() }
            }
        }
    } finally { $journal.Dispose(); Write-Progress -Activity "Backup $id" -Completed }

    # Files we could not look at today (unplugged drive, blocked folder, moved to OneDrive-only)
    # stay in the list with their last known version
    if ($plan.Kind -eq 'DIFF') {
        foreach ($p in $scan.CloudOnly) { $o = $null; if ($old.TryGetValue($p, [ref]$o)) { $new.Files[$p] = $o } }
        foreach ($m in $scan.Missing) {
            $under = $m.TrimEnd('\') + '\'
            foreach ($p in $old.Keys) {
                if (($p -eq $m -or $p.StartsWith($under, [StringComparison]::OrdinalIgnoreCase)) -and -not $new.Files.ContainsKey($p)) { $new.Files[$p] = $old[$p] }
            }
        }
    }

    # The manifest goes last: a run without one is unfinished and never offered for restore
    $tmp = "$StateFile.new"
    Write-ManifestGz $tmp $new
    $listBlob = "$env:COMPUTERNAME/_manifests/$id.tsv.gz"
    $bytes = [IO.File]::ReadAllBytes($tmp)
    if ($script:Key) { $listBlob += '.enc'; $bytes = Protect-Manifest $script:Key $listBlob $bytes }
    $r = Invoke-Azure 'PUT' (Get-BlobUrl $listBlob '') $bytes (Get-UploadHeaders)
    if (-not $r.Ok) { throw "Could not store the file list: $($r.Error)" }
    Complete-File $tmp $StateFile
    [IO.File]::Delete($JournalFile)

    if ($scan.CloudOnly.Count) { Write-Log "$($scan.CloudOnly.Count) OneDrive files are online-only (not on this disk) and were not copied" }
    $msg = "$id finished: $($st.Files) files, $(Format-Size $st.Bytes) uploaded in $($st.Clock.Elapsed.ToString('hh\:mm\:ss')), $($st.Failed) skipped"
    Write-Log $msg 'OK'
    Set-Status @{ LastSuccess = (Get-Date -Format s); LastRun = (Get-Date -Format s); Result = $(if ($st.Failed) { 'WARNING' } else { 'OK' }); Message = $msg }
    $exp = $script:Dest.Expires
    if ($exp -and $exp -lt (Get-Date).AddDays(14)) {
        Set-Alert "The Azure SAS token expires on $($exp.ToString('yyyy-MM-dd HH:mm')). Create a new one and paste it into BlobJager, otherwise backups will stop."
    } else { Set-Alert '' }
    if ($st.Failed) { 1 } else { 0 }
}

# Runs from its own task, every hour and after a restart of the computer
function Start-Resume {
    if (-not [IO.File]::Exists($JournalFile)) { return 0 }
    Start-BackupWithGuard -Quiet
}

function Start-BackupWithGuard([switch]$Quiet) {
    $script:LogFile = Join-Path $LogDir ((Get-Date).ToString('yyyy-MM') + '.log')
    Get-ChildItem $LogDir -Filter *.log | Where-Object { $_.LastWriteTime -lt (Get-Date).AddDays(-180) } | Remove-Item
    $mutex = New-Object Threading.Mutex($false, 'Global\BlobJager')
    $mine = $false
    try { $mine = $mutex.WaitOne(0) } catch [Threading.AbandonedMutexException] { $mine = $true }
    if (-not $mine) {
        $mutex.Dispose()
        if ($Quiet) { return 0 }
        Write-Log 'Another backup is already running' 'WARN'
        return 2
    }
    try {
        # Nobody else holds the lock, so a backup that still says RUNNING was cut off
        $s = Get-Status
        if ($s -and $s.Result -eq 'RUNNING') { Write-Log "The backup of $(([datetime]$s.LastRun).ToString('yyyy-MM-dd HH:mm')) was cut off (restart, power cut, or its window was closed)" 'WARN' }
        Set-KeepAwake $true
        $code = @(Invoke-Backup)[-1]
        $proven = Invoke-RestoreTest
        if (-not $proven -and $code -eq 0) { $code = 1 }
        Send-Heartbeat (Get-Settings).Heartbeat $proven
        $code
    } catch {
        $m = (Get-RootException $_).Message
        Write-Log $m 'ERROR'
        Write-Verbose $_.ScriptStackTrace
        $s = Get-Status
        Set-Status @{ LastRun = (Get-Date -Format s); Result = 'FAILED'; Message = $m }
        # A single night without network is not worth an alarm; a bad SAS or 3 days without backup is
        $recent = $s -and $s.LastSuccess -and ([datetime]$s.LastSuccess) -gt (Get-Date).AddDays(-3)
        if (-not $recent -or $m -like 'Azure refused*') {
            Set-Alert "The backup to Azure is not working:`r`n$m"
            Send-Heartbeat (Get-Settings).Heartbeat $false
        }
        2
    } finally {
        Set-KeepAwake $false
        try { Remove-Snapshots } catch { Write-Log 'Snapshot cleanup failed; it is tried again next time' 'WARN' }
        $mutex.ReleaseMutex(); $mutex.Dispose()
    }
}

function Show-Preview {
    $roots = Get-Lines $PathsFile
    $scan = Get-SourceFiles $roots (ConvertTo-ExclusionRules (Get-Lines $ExcludeFile))
    $sum = @{}; [long]$total = 0
    foreach ($p in $scan.Files.Keys) {
        $size = $scan.Files[$p][0]; $total += $size
        $parts = $p.Split('\')
        $n = [Math]::Min(4, $parts.Count - 1)
        $k = $parts[0..($n - 1)] -join '\'
        if (-not $sum.ContainsKey($k)) { $sum[$k] = @([long]0, 0) }
        $sum[$k][0] += $size; $sum[$k][1]++
    }
    Write-Host "`nLargest folders" -ForegroundColor Cyan
    $sum.GetEnumerator() | Sort-Object { $_.Value[0] } -Descending | Select-Object -First 25 |
        ForEach-Object { Write-Host ('{0,10}  {1,8} files  {2}' -f (Format-Size $_.Value[0]), $_.Value[1], $_.Key) }
    Write-Host "`nLargest files" -ForegroundColor Cyan
    $scan.Files.GetEnumerator() | Sort-Object { $_.Value[0] } -Descending | Select-Object -First 15 |
        ForEach-Object { Write-Host ('{0,10}  {1}' -f (Format-Size $_.Value[0]), $_.Key) }
    Write-Host "`nTotal: $($scan.Files.Count) files, $(Format-Size $total)" -ForegroundColor Green
    if ($scan.CloudOnly.Count) { Write-Host "$($scan.CloudOnly.Count) OneDrive files are online-only and would not be copied" -ForegroundColor Yellow }
    try {
        $settings = Get-Settings
        $destId = Get-DestId (Get-Destination $settings).Base $settings.Key
        $prev = Read-State
        $plan = Get-Plan $prev $destId $Mode
        Write-Host "Next backup: $($plan.Kind) ($($plan.Why))"
        if ($plan.Kind -eq 'DIFF') {
            $c = 0; [long]$b = 0
            foreach ($p in $scan.Files.Keys) {
                $o = $null; $f = $scan.Files[$p]
                if (-not $prev.Files.TryGetValue($p, [ref]$o) -or $o[1] -ne $f[0] -or $o[2] -ne $f[1]) { $c++; $b += $f[0] }
            }
            Write-Host "Would upload $c files, $(Format-Size $b)"
        }
    } catch { Write-Host "Next backup: $((Get-RootException $_).Message)" -ForegroundColor Yellow }
}

# ---------------------------------------------------------------- restore
function Get-Runs([string]$Name) {
    $prefix = "$Name/_manifests/"
    $r = @((Get-BlobNames $prefix) | ForEach-Object { $_.Substring($prefix.Length) -replace '\.tsv\.gz(\.enc)?$', '' } | Sort-Object -Descending)
    , $r
}

# Writes a download to disk and checks it. When the connection drops it goes on from where it stopped.
function Save-Download($Response, [string]$Target, $Entry, [string]$Url, $Keys = $null) {
    $null = [IO.Directory]::CreateDirectory((Get-Win32Path $Target.Substring(0, $Target.LastIndexOf('\'))))
    $w = Get-Win32Path $Target
    $want = $Response.Content.Headers.ContentMD5
    [long]$total = $Entry[1]
    $opener = $null
    if ($Keys) { $opener = New-Opener $Keys $Entry[1]; $total = $Response.Content.Headers.ContentLength; $want = $null }
    $md5 = [Security.Cryptography.MD5]::Create()
    $buf = New-Object byte[] 1MB
    [long]$n = 0
    $drops = 0
    $out = [IO.File]::Create($w)
    try {
        while ($true) {
            $why = 'the connection closed early'
            $in = $null; $broken = $false
            [long]$before = $n
            try {
                $in = $Response.Content.ReadAsStreamAsync().Result
                while ($true) {
                    $read = $in.ReadAsync($buf, 0, $buf.Length)
                    if (-not $read.Wait(300000)) { throw 'no data for 5 minutes' }
                    $c = $read.Result
                    if ($c -le 0) { break }
                    if ($n + $c -gt $total) { $n += $c; break }
                    if ($opener) {
                        try { Add-SealedBytes $opener $buf $c $out } catch { $broken = $true; throw }
                    } else {
                        $null = $md5.TransformBlock($buf, 0, $c, $null, 0)
                        $out.Write($buf, 0, $c)
                    }
                    $n += $c
                }
            } catch {
                $e = Get-RootException $_
                if ($e -is [IO.IOException] -and ($e.HResult -band 0xFFFF) -in 39, 112) { throw 'the disk is full' }
                if ($broken) { throw $e.Message }   # trying again would give the same bytes
                $why = $e.Message
            } finally { if ($in) { $in.Dispose() }; $Response.Dispose() }
            if ($n -ge $total) { break }
            if ($n -gt $before) { $drops = 0 }
            $drops++
            if ($drops -gt 4) { throw "stopped at $n of $total bytes: $why" }
            Start-Sleep -Seconds 1
            $r = Invoke-Azure 'GET' $Url $null @{ 'x-ms-range' = "bytes=$n-" } 'ResponseHeadersRead'
            if (-not $r.Ok) { throw $r.Error }
            $Response = $r.Response
        }
        $null = $md5.TransformFinalBlock($buf, 0, 0)
        if ($n -ne $total) { throw "size is $n, expected $total" }
        if ($opener -and -not $opener.Done) { throw 'the encrypted data is not complete' }
        if ($want -and [Convert]::ToBase64String($want) -ne [Convert]::ToBase64String($md5.Hash)) { throw 'checksum does not match' }
    } finally { $out.Dispose(); $md5.Dispose() }
    if ($Entry[2] -gt 0) { [IO.File]::SetLastWriteTimeUtc($w, (New-Object datetime($Entry[2], [DateTimeKind]::Utc))) }
}

function Invoke-Restore {
    if (-not $RestoreTo) { throw 'Use -RestoreTo to say where the files should go.' }
    Connect-Destination (Get-Settings)
    $rid = $RunId
    if (-not $rid) {
        $runs = Get-Runs $Computer
        if (-not $runs) { throw "No backups found for computer '$Computer'." }
        $rid = $runs[0]
    }
    $m = Read-RemoteManifest $Computer $rid -Ask
    $dest = [IO.Path]::GetFullPath($RestoreTo).TrimEnd('\')
    # Only * and ? are wildcards; square brackets are common in file names
    $like = $Filter.Replace('`', '``').Replace('[', '`[').Replace(']', '`]')
    $list = @($m.Files.Keys | Where-Object { $_ -like $like } | Sort-Object { $m.Files[$_][1] })
    Write-Log "Restoring $($list.Count) files from $rid to $dest"
    $st = @{ Ok = 0; Bad = 0; Seen = 0; Had = 0 }
    $bad = { param($p, $why) $st.Bad++; Write-Log "Not restored $p : $why" 'WARN' }
    $finish = {
        param($job, $r)
        $st.Seen++
        $t = $job.Tag
        if (-not $r.Ok) { & $bad $t.Path $r.Error }
        else {
            $keys = $null
            if ($m.Key -and (Test-EncryptedName $t.Entry[0])) { $keys = Get-BlobKeys $m.Key $t.Entry[0] }
            try { Save-Download $r.Response $t.Target $t.Entry $job.Url $keys; $st.Ok++ }
            catch {
                if ($script:Fatal) { throw }
                & $bad $t.Path (Get-RootException $_).Message
            }
        }
        if ($st.Seen % 25 -eq 0) { Write-Progress -Activity "Restoring $rid" -Status "$($st.Seen) of $($list.Count) files" -PercentComplete ([int](100 * $st.Seen / $list.Count)) }
    }
    $pool = New-Object Collections.Generic.List[object]
    foreach ($p in $list) {
        $rel = Get-RelativeName $p
        if ($rel.Split('\') -contains '..') { & $bad $p 'unsafe path'; continue }
        $e = $m.Files[$p]
        # A file gets its date only after its checksum was right, so this one is complete: an earlier restore was cut off
        $there = New-Object IO.FileInfo((Get-Win32Path "$dest\$rel"))
        if ($e[2] -gt 0 -and $there.Exists -and $there.Length -eq $e[1] -and (Get-WriteTicks $there) -eq $e[2]) { $st.Had++; $st.Seen++; continue }
        $limit = $Parallel; $how = 'ResponseContentRead'
        if ($e[1] -gt $BlockSize) { $limit = 1; $how = 'ResponseHeadersRead' }   # stream large files one by one
        $job = New-Job 'GET' (Get-BlobUrl $e[0] '') $null $null @{ Path = $p; Target = "$dest\$rel"; Entry = $e } $how
        Start-Request $job
        $pool.Add($job)
        Wait-Pool $pool $limit $finish
    }
    Wait-Pool $pool 1 $finish
    Write-Progress -Activity "Restoring $rid" -Completed
    Write-Log "Restored $($st.Ok) files to $dest, $($st.Had) were already there, $($st.Bad) problems" 'OK'
    if ($st.Bad) { 1 } else { 0 }
}

# ---------------------------------------------------------------- scheduled task
function Install-Schedule {
    if (-not (Test-Admin)) { throw 'Creating the scheduled task needs administrator rights.' }
    $s = Get-Settings
    # The task runs as SYSTEM, so its script must be where only administrators can change it
    $null = [IO.Directory]::CreateDirectory($InstallDir)
    $target = Join-Path $InstallDir 'BlobJager.ps1'
    if ($PSCommandPath -ne $target) {
        Copy-Item -LiteralPath $PSCommandPath -Destination $target -Force
        foreach ($n in 'Start-BlobJager.cmd', 'LICENSE.txt', 'README.md') {
            $extra = Join-Path $PSScriptRoot $n
            if (Test-Path -LiteralPath $extra) { Copy-Item -LiteralPath $extra -Destination $InstallDir -Force }
        }
    }
    $exe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $p = New-ScheduledTaskPrincipal -UserId 'S-1-5-18' -LogonType ServiceAccount -RunLevel Highest
    $o = New-ScheduledTaskSettingsSet -StartWhenAvailable -RunOnlyIfNetworkAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
        -MultipleInstances IgnoreNew -ExecutionTimeLimit ([TimeSpan]::Zero)
    $daily = New-ScheduledTaskTrigger -Daily -At ([datetime]::ParseExact($s.Time, 'HH:mm', [Globalization.CultureInfo]::InvariantCulture))
    $boot = New-ScheduledTaskTrigger -AtStartup
    $boot.Delay = 'PT5M'
    $hourly = New-ScheduledTaskTrigger -Once -At ([datetime]::Today) -RepetitionInterval (New-TimeSpan -Hours 1)
    foreach ($t in @(
            @{ Name = $AppName; Do = 'Backup'; When = $daily; Text = 'Backs up files to Azure: full on the first run of each month, changes only on other days.' }
            @{ Name = "$AppName resume"; Do = 'Resume'; When = @($boot, $hourly); Text = 'Continues a backup that was cut off. Does nothing if there is none.' }
        )) {
        $a = New-ScheduledTaskAction -Execute $exe -Argument "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File ""$target"" -Action $($t.Do)"
        $null = Register-ScheduledTask -TaskName $t.Name -Action $a -Trigger $t.When -Principal $p -Settings $o -Force -Description $t.Text
    }
    Write-Log "Scheduled daily at $($s.Time)" 'OK'
}
function Uninstall-Schedule {
    if (-not (Test-Admin)) { throw 'Removing the scheduled task needs administrator rights.' }
    foreach ($n in $AppName, "$AppName resume") { Get-ScheduledTask -TaskName $n -ErrorAction SilentlyContinue | Unregister-ScheduledTask -Confirm:$false }
    Write-Log 'Scheduled task removed' 'OK'
}

# ---------------------------------------------------------------- updates from GitHub releases
# Nothing contacts GitHub on its own: only the button in the window, CheckUpdate and Update do.
function Get-LatestRelease {
    try {
        $r = Invoke-RestMethod -Uri "https://api.github.com/repos/$Repository/releases/latest" -UserAgent $AppName -TimeoutSec 30 -UseBasicParsing `
            -Headers @{ Accept = 'application/vnd.github+json' }
    } catch { throw "Could not ask GitHub for the newest release: $((Get-RootException $_).Message)" }
    if ($r.tag_name -notmatch '^v(\d+\.\d+\.\d+)$') { throw "The newest release has an unexpected version: $($r.tag_name)" }
    $version = $Matches[1]
    $name = "$AppName-$version.zip"
    $asset = @($r.assets | Where-Object { $_.name -eq $name })
    if ($asset.Count -ne 1) { throw "Release $version has no $name." }
    $url = "https://github.com/$Repository/releases/download/v$version/$name"
    if ($asset[0].browser_download_url -ne $url) { throw "Release $version has an unexpected download address." }
    if ([string]$asset[0].digest -notmatch '^sha256:([0-9a-fA-F]{64})$') { throw "Release $version has no SHA-256 checksum." }
    @{ Version = $version; Url = $url; Sha256 = $Matches[1]; IsNewer = ([version]$version -gt [version]$AppVersion) }
}

# The copy the scheduled task uses, and the copy that is running now
function Get-UpdateTargets {
    $dirs = @()
    if (Test-Path -LiteralPath (Join-Path $InstallDir 'BlobJager.ps1')) { $dirs += $InstallDir }
    if ($PSScriptRoot -ne $InstallDir -and -not (Test-Path -LiteralPath (Join-Path (Split-Path -Parent $PSScriptRoot) '.git'))) { $dirs += $PSScriptRoot }
    , $dirs
}

function Install-Release($Release, $Targets) {
    $work = Join-Path $DataDir 'update'   # DataDir is writable for administrators only
    if (Test-Path -LiteralPath $work) { Remove-Item -LiteralPath $work -Recurse -Force }
    $null = [IO.Directory]::CreateDirectory($work)
    try {
        $zip = Join-Path $work 'release.zip'
        Invoke-WebRequest -Uri $Release.Url -OutFile $zip -UserAgent $AppName -TimeoutSec 300 -UseBasicParsing
        if ((Get-FileHash -LiteralPath $zip -Algorithm SHA256).Hash -ne $Release.Sha256) { throw 'The download does not match its checksum. Nothing was changed.' }
        Expand-Archive -LiteralPath $zip -DestinationPath $work
        $from = Join-Path $work $AppName
        $script = Join-Path $from 'BlobJager.ps1'
        $errors = $null
        $null = [Management.Automation.Language.Parser]::ParseFile($script, [ref]$null, [ref]$errors)
        if ($errors) { throw 'The new version contains errors. Nothing was changed.' }
        if ([IO.File]::ReadAllText($script) -notmatch "(?m)^\`$AppVersion = '$([regex]::Escape($Release.Version))'") { throw 'The download holds a different version than the release says. Nothing was changed.' }

        foreach ($dir in $Targets) {
            # The script goes last and is swapped in one step, so there is always a complete one
            foreach ($n in 'LICENSE.txt', 'README.md', 'Start-BlobJager.cmd', 'BlobJager.ps1') {
                $new = Join-Path $from $n; $old = Join-Path $dir $n
                if ((Test-Path -LiteralPath $old) -and (Get-FileHash -LiteralPath $old).Hash -eq (Get-FileHash -LiteralPath $new).Hash) { continue }
                if ($n -eq 'BlobJager.ps1') { Copy-Item -LiteralPath $old -Destination "$old.previous" -Force }
                Copy-Item -LiteralPath $new -Destination "$old.new" -Force
                Move-Item -LiteralPath "$old.new" -Destination $old -Force
            }
            Write-Log "Updated $dir to $($Release.Version)" 'OK'
        }
    } finally { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue }
}

function Show-UpdateCheck {
    $r = Get-LatestRelease
    if ($r.IsNewer) { Write-Host "Version $($r.Version) is available; this is $AppVersion. Install it with -Action Update." }
    else { Write-Host "BlobJager $AppVersion is up to date (newest release: $($r.Version))." }
}

function Update-BlobJager {
    if (-not (Test-Admin)) { throw 'Updating needs administrator rights.' }
    $r = Get-LatestRelease
    if (-not $r.IsNewer) { Write-Log "BlobJager $AppVersion is up to date (newest release: $($r.Version))" 'OK'; return }
    $targets = Get-UpdateTargets
    if (-not $targets) { throw 'This is a source checkout. Update it with git.' }
    $mutex = New-Object Threading.Mutex($false, 'Global\BlobJager')
    $mine = $false
    try { $mine = $mutex.WaitOne(0) } catch [Threading.AbandonedMutexException] { $mine = $true }
    if (-not $mine) { $mutex.Dispose(); throw 'A backup is running. Update when it has finished.' }
    try { Install-Release $r $targets } finally { $mutex.ReleaseMutex(); $mutex.Dispose() }
}

# ---------------------------------------------------------------- window
function Start-Console([string]$Arguments) {
    $exe = (Get-Process -Id $PID).Path
    $dd = ''
    if ($DataDir -ne (Join-Path $env:ProgramData $AppName)) { $dd = " -DataDir ""$DataDir""" }
    Start-Process $exe -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File ""$PSCommandPath"" $Arguments$dd -Pause"
}

$TierInfo = @{
    Default = 'Default: the setting of your storage account, normally Hot. Fine if you are not sure.'
    Hot     = 'Hot: costs the most to store and the least to upload and restore. For backups you keep less than a month.'
    Cool    = 'Cool: cheaper to store, but uploading and restoring cost more. You pay at least 30 days for every file. For backups you keep for months.'
    Cold    = 'Cold: the cheapest to store and the most expensive to upload and restore. You pay at least 90 days for every file. For backups you hope never to need.'
}

# Colours of the window
function Get-Colors {
    $c = @{}
    $hex = @{ Ink = '#0d1117'; Orange = '#e98324'; Blue = '#2f6fb8'; BlueDark = '#245a98'; BlueSoft = '#eaf2fb'; Page = '#f6f8fb'; White = '#ffffff'
        Line = '#c9d1dc'; Text = '#1b222c'; TextSoft = '#4a5563'; OnDark = '#f3f6fa'; OnDarkSoft = '#aeb9c7'
    }
    foreach ($k in $hex.Keys) { $c[$k] = [Drawing.ColorTranslator]::FromHtml($hex[$k]) }
    $c
}
function Set-ButtonLook($Button, $Colors, [switch]$Primary) {
    $Button.FlatStyle = 'Flat'
    $Button.UseVisualStyleBackColor = $false
    $Button.BackColor = $Colors.White; $Button.ForeColor = $Colors.BlueDark
    $Button.FlatAppearance.BorderColor = $Colors.Line
    $Button.FlatAppearance.MouseOverBackColor = $Colors.BlueSoft
    if ($Primary) {
        $Button.BackColor = $Colors.Blue; $Button.ForeColor = $Colors.White
        $Button.FlatAppearance.BorderColor = $Colors.Blue
        $Button.FlatAppearance.MouseOverBackColor = $Colors.BlueDark
    }
}
# Dark bar with an orange line. Returns the area below it, where everything else goes
function Add-Header($Form, $Colors, [string]$Title, [string]$Text) {
    $Form.BackColor = $Colors.Page; $Form.ForeColor = $Colors.Text
    $w = $Form.ClientSize.Width
    $bar = New-Object Windows.Forms.Panel
    $bar.Size = New-Object Drawing.Size($w, 53); $bar.BackColor = $Colors.Ink; $bar.Anchor = 'Top, Left, Right'
    $line = New-Object Windows.Forms.Panel
    $line.Location = New-Object Drawing.Point(0, 53); $line.Size = New-Object Drawing.Size($w, 3); $line.BackColor = $Colors.Orange; $line.Anchor = 'Top, Left, Right'
    $t1 = New-Object Windows.Forms.Label
    $t1.AutoSize = $true; $t1.Location = New-Object Drawing.Point(12, 11); $t1.Text = $Title; $t1.ForeColor = $Colors.OnDark
    $t1.Font = New-Object Drawing.Font('Segoe UI Semibold', 15)
    $bar.Controls.Add($t1)
    if ($Text) {
        $half = [int]($w / 2)
        $t2 = New-Object Windows.Forms.Label
        $t2.Location = New-Object Drawing.Point(($w - $half - 16), 17); $t2.Size = New-Object Drawing.Size($half, 20); $t2.Anchor = 'Top, Right'
        $t2.TextAlign = 'MiddleRight'; $t2.Text = $Text; $t2.ForeColor = $Colors.OnDarkSoft
        $bar.Controls.Add($t2)
    }
    $body = New-Object Windows.Forms.Panel
    $body.Location = New-Object Drawing.Point(0, 56); $body.Size = New-Object Drawing.Size($w, ($Form.ClientSize.Height - 56))
    $body.Anchor = 'Top, Bottom, Left, Right'
    foreach ($p in $bar, $line, $body) { $Form.Controls.Add($p) }
    $body
}
function Save-Picture($Form, [string]$File) {
    $bmp = New-Object Drawing.Bitmap($Form.Width, $Form.Height)
    $Form.DrawToBitmap($bmp, (New-Object Drawing.Rectangle(0, 0, $Form.Width, $Form.Height)))
    $bmp.Save($File); $bmp.Dispose()
}

# With $Picture it only saves a picture of the window: the tests use that
function Show-Gui([string]$Picture) {
    Add-Type -AssemblyName System.Windows.Forms, System.Drawing
    [Windows.Forms.Application]::EnableVisualStyles()
    $s = Get-Settings

    $form = New-Object Windows.Forms.Form
    $form.Text = "BlobJager $AppVersion - $env:COMPUTERNAME"
    $form.Font = New-Object Drawing.Font('Segoe UI', 9)
    $form.ClientSize = New-Object Drawing.Size(860, 646)
    $form.MinimumSize = New-Object Drawing.Size(876, 685)
    $form.StartPosition = 'CenterScreen'
    $colors = Get-Colors
    $body = Add-Header $form $colors 'BlobJager' "$env:COMPUTERNAME  |  version $AppVersion"

    # New-Control type x y w h text anchor
    $add = {
        param($type, $x, $y, $w, $h, $text, $anchor = 'Top, Left', $parent = $body)
        $c = New-Object "Windows.Forms.$type"
        $c.Location = New-Object Drawing.Point($x, $y)
        $c.Size = New-Object Drawing.Size($w, $h)
        if ($text) { $c.Text = $text }
        $c.Anchor = $anchor
        if ($type -eq 'Button') { Set-ButtonLook $c $colors } elseif ($type -in 'TextBox', 'ListBox') { $c.BorderStyle = 'FixedSingle' }
        $parent.Controls.Add($c)
        $c
    }
    $say = { param($text, $icon = 'Information') $null = [Windows.Forms.MessageBox]::Show($form, $text, 'BlobJager', 'OK', $icon) }
    $crlf = { param($t) ($t -replace "`r?`n", "`r`n").TrimEnd() + "`r`n" }

    $bold = New-Object Drawing.Font('Segoe UI', 9, [Drawing.FontStyle]::Bold)
    $l1 = & $add 'Label' 16 14 690 18 '1. Paste the URL from Azure (Blob SAS URL)'
    $tbSas = & $add 'TextBox' 16 34 690 24 $s.SasUrl 'Top, Left, Right'
    $tbSas.UseSystemPasswordChar = $true
    $btTest = & $add 'Button' 716 32 128 28 'Test connection' 'Top, Right'
    $l2 = & $add 'Label' 16 70 690 18 '2. Choose what to back up (one file or folder per line)'
    $tbPaths = & $add 'TextBox' 16 90 690 92 '' 'Top, Left, Right'
    $btFolder = & $add 'Button' 716 90 128 28 'Add folder...' 'Top, Right'
    $btFiles = & $add 'Button' 716 122 128 28 'Add files...' 'Top, Right'
    $btUser = & $add 'Button' 716 154 128 28 'Add all users' 'Top, Right'
    $null = & $add 'Label' 16 194 690 18 'Options: the defaults are fine. Skip these (one pattern per line, # = comment)'
    $tbEx = & $add 'TextBox' 16 214 690 124 '' 'Top, Bottom, Left, Right'
    $btSkipDir = & $add 'Button' 716 214 128 28 'Skip folder...' 'Top, Right'
    $btSkipType = & $add 'Button' 716 246 128 28 'Skip file types...' 'Top, Right'
    $btDef = & $add 'Button' 716 278 128 28 'Reset to defaults' 'Top, Right'
    $btPreview = & $add 'Button' 716 310 128 28 'Preview' 'Top, Right'
    foreach ($t in $tbPaths, $tbEx) { $t.Multiline = $true; $t.ScrollBars = 'Both'; $t.WordWrap = $false; $t.AcceptsReturn = $true }
    $tbPaths.Text = & $crlf ([IO.File]::ReadAllText($PathsFile))
    $tbEx.Text = & $crlf ([IO.File]::ReadAllText($ExcludeFile))

    $b = 'Bottom, Left'
    $null = & $add 'Label' 16 355 90 20 'Run daily at' $b
    $dtTime = & $add 'DateTimePicker' 110 352 70 24 '' $b
    $dtTime.Format = 'Custom'; $dtTime.CustomFormat = 'HH:mm'; $dtTime.ShowUpDown = $true
    $dtTime.Value = [datetime]::Today.Add([TimeSpan]::Parse($s.Time))
    $null = & $add 'Label' 200 355 80 20 'Storage tier' $b
    $cbTier = & $add 'ComboBox' 282 352 90 24 '' $b
    $cbTier.DropDownStyle = 'DropDownList'
    $cbTier.Items.AddRange(@('Default', 'Hot', 'Cool', 'Cold'))
    $cbTier.SelectedItem = $s.Tier
    if ($cbTier.SelectedIndex -lt 0) { $cbTier.SelectedIndex = 0 }
    $null = & $add 'Label' 392 355 200 20 'Container (if not in the URL)' $b
    $tbCont = & $add 'TextBox' 594 352 112 24 $s.Container $b
    $btCrypt = & $add 'Button' 716 350 128 28 'Encryption...' 'Bottom, Right'

    $btAlarm = & $add 'Button' 716 382 128 28 'Alarm...' 'Bottom, Right'
    $lbTier = & $add 'Label' 16 382 690 36 '' 'Bottom, Left, Right'
    $lbTier.ForeColor = $colors.TextSoft
    $showTier = { $lbTier.Text = $TierInfo[[string]$cbTier.SelectedItem] + ' Only new uploads change.' }
    $cbTier.Add_SelectedIndexChanged({ & $showTier })
    & $showTier

    $l3 = & $add 'Label' 16 424 690 18 '3. Start' $b
    foreach ($l in $l1, $l2, $l3) { $l.Font = $bold }
    $btStart = & $add 'Button' 16 446 200 40 'Start backing up' $b
    $btStart.Font = $bold
    Set-ButtonLook $btStart $colors -Primary
    $btNow = & $add 'Button' 226 446 120 40 'Back up now' $b
    $btFull = & $add 'Button' 356 446 130 40 'Full backup now' $b
    $btUnsched = & $add 'Button' 496 446 130 40 'Stop daily backups' $b
    $btRestore = & $add 'Button' 716 446 128 40 'Restore...' 'Bottom, Right'
    $lbStatus = & $add 'Label' 16 500 690 82 '' 'Bottom, Left, Right'
    $btUpdate = & $add 'Button' 716 500 128 28 'Check for updates' 'Bottom, Right'

    $refresh = {
        $x = @()
        try {
            $task = Get-ScheduledTask -TaskName $AppName -ErrorAction Stop
            $next = ($task | Get-ScheduledTaskInfo).NextRunTime
            if ($next) { $x += "Backs up every day. Next: $($next.ToString('g'))." } else { $x += 'Backs up every day.' }
            $btStart.Text = 'Save changes'; $ready = $true
        } catch { $x += 'Not started yet.'; $btStart.Text = 'Start backing up'; $ready = $false }
        foreach ($c in $btNow, $btFull, $btUnsched) { $c.Enabled = $ready }
        $k = Get-Settings
        if ($k.KeyLost) { $x[0] += ' Encryption: THE KEY CANNOT BE READ.' } elseif ($k.Key) { $x[0] += ' Encryption is on: without your password the backups cannot be restored.' } else { $x[0] += ' Encryption is off.' }
        if (-not $k.Heartbeat) { $x[0] += ' No alarm is set.' }
        $st = Get-Status
        if ($st -and $st.LastRun) { $x += "Last run $(([datetime]$st.LastRun).ToString('g')): $($st.Result) - $($st.Message)" } else { $x += 'No backup has run yet.' }
        if ([IO.File]::Exists($JournalFile)) { $x[-1] += ' (unfinished: it continues by itself within an hour)' }
        try {
            $e = (Get-Destination @{ SasUrl = $tbSas.Text; Container = $tbCont.Text; Tier = '' }).Expires
            if ($e) { $x += "SAS token expires $($e.ToString('g'))" }
        } catch { Write-Verbose 'No valid SAS yet' }
        if ($st -and $st.TestBad) { $x += "Restore test $($st.TestMessage)" }
        elseif ($st -and $st.LastProven) { $x += "Last restore test $(([datetime]$st.LastProven).ToString('d')): $($st.TestMessage)" }
        $lbStatus.Text = $x -join "`r`n"
    }
    $current = { @{ SasUrl = $tbSas.Text.Trim(); Container = $tbCont.Text.Trim(); Tier = [string]$cbTier.SelectedItem; Time = $dtTime.Value.ToString('HH:mm') } }
    $save = {
        [IO.File]::WriteAllText($PathsFile, [Environment]::ExpandEnvironmentVariables($tbPaths.Text), $Utf8)
        [IO.File]::WriteAllText($ExcludeFile, $tbEx.Text, $Utf8)
        Save-Settings (& $current)
        & $refresh
    }
    # Runs an action with a wait cursor and shows any error in a message box
    $guard = {
        param([scriptblock]$what)
        $form.Cursor = 'WaitCursor'
        try { & $what } catch { & $say (Get-RootException $_).Message 'Warning' } finally { $form.Cursor = 'Default' }
    }
    $append = { param($items) $t = $tbPaths.Text.TrimEnd(); if ($t) { $t += "`r`n" }; $tbPaths.Text = $t + ($items -join "`r`n") + "`r`n" }

    $btFolder.Add_Click({
            $d = New-Object Windows.Forms.FolderBrowserDialog
            if ($d.ShowDialog($form) -eq 'OK') { & $append @($d.SelectedPath) }
        })
    $btFiles.Add_Click({
            $d = New-Object Windows.Forms.OpenFileDialog
            $d.Multiselect = $true
            if ($d.ShowDialog($form) -eq 'OK') { & $append $d.FileNames }
        })
    $btUser.Add_Click({ & $append @((Split-Path -Parent $env:PUBLIC)) })
    # Adds to the end of the list and shows it there
    $skip = { param($lines) $tbEx.Text = Add-Lines $tbEx.Text $lines; $tbEx.SelectionStart = $tbEx.TextLength; $tbEx.ScrollToCaret() }
    $btSkipDir.Add_Click({ & $guard {
                $paths = Get-CleanPaths $tbPaths.Text
                $d = New-Object Windows.Forms.FolderBrowserDialog
                $d.Description = 'Choose a folder that should not be backed up'
                if ($paths) { $d.SelectedPath = $paths[0] }
                if ($d.ShowDialog($form) -eq 'OK') { Assert-CanSkip $d.SelectedPath $paths; & $skip @($d.SelectedPath) }
            } })
    $btSkipType.Add_Click({ & $guard { Show-SkipTypesWindow $form $add $skip $guard (Get-CleanPaths $tbPaths.Text) } })
    $btDef.Add_Click({ $tbEx.Text = & $crlf $DefaultExclusions })
    $btPreview.Add_Click({ & $guard { & $save; Start-Console '-Action Preview' } })
    $btTest.Add_Click({ & $guard { Test-Destination (& $current); & $say 'Connection works: writing, reading and listing all succeeded.' } })
    # One button for everything: check, save, schedule, and the first backup
    $btStart.Add_Click({ & $guard {
                & $save
                if (-not (Get-Lines $PathsFile)) { throw 'Choose at least one file or folder first (step 2).' }
                Test-Destination (& $current)
                Install-Schedule
                & $refresh
                $done = "Backups run every day at $($dtTime.Value.ToString('HH:mm')). If the computer is off then, they run when it is back on."
                if ([IO.File]::Exists($StateFile)) { & $say "Saved. $done" }
                else { Start-Console '-Action Backup'; & $say "$done`n`nThe first backup has started in its own window. It can take hours. If it is cut off, it continues by itself." }
            } })
    $btUnsched.Add_Click({ & $guard { Uninstall-Schedule; & $refresh; & $say 'Daily backups have stopped. Your backups in Azure are untouched.' } })
    $btNow.Add_Click({ & $guard { & $save; Start-Console '-Action Backup' } })
    $btFull.Add_Click({ & $guard { & $save; Start-Console '-Action Backup -Mode Full' } })
    $btRestore.Add_Click({ & $guard { & $save; Show-RestoreWindow $form $add $say $guard } })
    $btAlarm.Add_Click({ & $guard { Show-AlarmWindow $form $add $say $guard; & $refresh } })
    $btCrypt.Add_Click({ & $guard {
                & $save
                $on = [bool](Get-SavedKeyText)
                $q = "Encryption is off. Do you want to turn it on?`n`nFiles and their names are then encrypted with your password before they are uploaded.`n`nIF YOU LOSE THE PASSWORD, YOUR BACKUPS ARE LOST. Nobody can recover it. You need it when this computer is broken, stolen or reinstalled, so keep it somewhere else, such as a password manager.`n`nThe next backup is a new full backup."
                $do = 'EnableEncryption'
                if ($on) { $q = "Encryption is on. Do you want to turn it off?`n`nEncrypted backups in Azure still need their password. The next backup is a new full backup."; $do = 'DisableEncryption' }
                if ([Windows.Forms.MessageBox]::Show($form, $q, 'BlobJager', 'YesNo', 'Warning', 'Button2') -eq 'Yes') { Start-Console "-Action $do" }
            } })
    $btUpdate.Add_Click({ & $guard {
                $r = Get-LatestRelease
                if (-not $r.IsNewer) { & $say "BlobJager $AppVersion is up to date."; return }
                $q = "Version $($r.Version) is available. You have $AppVersion.`n`nInstall it now? This window closes. Changes you have not saved are lost."
                if ([Windows.Forms.MessageBox]::Show($form, $q, 'BlobJager', 'YesNo', 'Question') -eq 'Yes') { Start-Console '-Action Update'; $form.Close() }
            } })
    $form.Add_Activated({ & $refresh })
    # The console is only hidden once the window is really there
    $form.Add_Shown({ $tbPaths.SelectionLength = 0; & $refresh;
            if ($Picture) {
                Save-Picture $form $Picture
                Show-SkipTypesWindow $form $add $skip $guard (Get-CleanPaths $tbPaths.Text) ($Picture -replace '\.png$', '-types.png')
                Save-Picture $form ($Picture -replace '\.png$', '-skipped.png')
                & $save
                Show-AlarmWindow $form $add $say $guard ($Picture -replace '\.png$', '-alarm.png')
                Show-RestoreWindow $form $add $say $guard ($Picture -replace '\.png$', '-restore.png')
                $form.Close()
            } else { [BlobJagerNative]::ShowConsole($false) }
        })
    $null = $form.ShowDialog()
}

# With $Picture it fills in an example, saves a picture and clicks the button
function Show-SkipTypesWindow($Owner, $add, $skip, $guard, $Paths, [string]$Picture) {
    $w = New-Object Windows.Forms.Form
    $w.Text = 'Skip file types'
    $w.Font = $Owner.Font
    $w.ClientSize = New-Object Drawing.Size(560, 262)
    $w.FormBorderStyle = 'FixedDialog'; $w.MaximizeBox = $false; $w.MinimizeBox = $false; $w.StartPosition = 'CenterParent'
    $colors = Get-Colors
    $area = Add-Header $w $colors 'Skip file types' ''
    $a = 'Top, Left'
    $null = & $add 'Label' 16 18 110 20 'File types' $a $area
    $tbT = & $add 'TextBox' 130 15 414 24 '' $a $area
    $null = & $add 'Label' 130 42 414 20 'Example: iso, mp4, bak' $a $area
    $null = & $add 'Label' 16 75 110 20 'Skip them in' $a $area
    $cbIn = & $add 'ComboBox' 130 72 414 24 '' $a $area
    $cbIn.DropDownStyle = 'DropDownList'
    $null = $cbIn.Items.Add('Everything I back up')
    foreach ($p in $Paths) { if (-not [IO.File]::Exists((Get-Win32Path $p))) { $null = $cbIn.Items.Add($p) } }
    $cbIn.SelectedIndex = 0
    $note = & $add 'Label' 130 104 414 36 'A folder whose name ends like this is skipped too. Files you added one by one in step 2 are always backed up.' $a $area
    $note.ForeColor = $colors.TextSoft
    $btOk = & $add 'Button' 414 156 130 32 'Skip these' $a $area
    Set-ButtonLook $btOk $colors -Primary
    $w.AcceptButton = $btOk
    $btOk.Add_Click({ & $guard {
                $in = ''
                if ($cbIn.SelectedIndex -gt 0) { $in = [string]$cbIn.SelectedItem }
                & $skip (Get-TypePatterns $tbT.Text $in)
                $w.Close()
            } })
    if ($Picture) {
        $w.Add_Shown({
                $tbT.Text = 'iso, .mp4'; $cbIn.SelectedIndex = $cbIn.Items.Count - 1
                Save-Picture $w $Picture
                $btOk.PerformClick()
            })
    }
    $null = $w.ShowDialog($Owner)
}

function Show-AlarmWindow($Owner, $add, $say, $guard, [string]$Picture) {
    $w = New-Object Windows.Forms.Form
    $w.Text = 'Alarm'
    $w.Font = $Owner.Font
    $w.ClientSize = New-Object Drawing.Size(560, 330)
    $w.FormBorderStyle = 'FixedDialog'; $w.MaximizeBox = $false; $w.MinimizeBox = $false; $w.StartPosition = 'CenterParent'
    $colors = Get-Colors
    $area = Add-Header $w $colors 'Get a message when backups stop' ''
    $a = 'Top, Left'
    $null = & $add 'Label' 16 14 528 36 'BlobJager reports every good backup to a monitoring service. If the service hears nothing, it sends you an email. So it also works when this computer is broken.' $a $area
    $null = & $add 'Label' 16 62 528 72 "1. Make a free account at healthchecks.io and add a check.`r`n2. Set Period to 1 day and Grace Time to 3 days.`r`n3. Copy its ping URL and paste it here." $a $area
    $tb = & $add 'TextBox' 16 138 528 24 (Get-Settings).Heartbeat $a $area
    $note = & $add 'Label' 16 170 528 36 'The service sees the time and your internet address, nothing about your files. Leave it empty for no alarm.' $a $area
    $note.ForeColor = $colors.TextSoft
    $btOk = & $add 'Button' 414 224 130 32 'Test and save' $a $area
    Set-ButtonLook $btOk $colors -Primary
    $w.AcceptButton = $btOk
    $btOk.Add_Click({ & $guard {
                $url = $tb.Text.Trim()
                if ($url) { Assert-HeartbeatUrl $url; Invoke-Heartbeat $url $true }
                $s = Get-Settings; $s.Heartbeat = $url
                Save-Settings $s
                & $say $(if ($url) { 'Saved. The service received the test: check that it says so on its page.' } else { 'Saved. Nobody is warned when backups stop.' })
                $w.Close()
            } })
    if ($Picture) { $w.Add_Shown({ Save-Picture $w $Picture; $w.Close() }) }
    $null = $w.ShowDialog($Owner)
}

function Show-RestoreWindow($Owner, $add, $say, $guard, [string]$Picture) {
    $w = New-Object Windows.Forms.Form
    $w.Text = 'Restore from Azure'
    $w.Font = $Owner.Font
    $w.ClientSize = New-Object Drawing.Size(560, 496)
    $w.FormBorderStyle = 'FixedDialog'; $w.MaximizeBox = $false; $w.StartPosition = 'CenterParent'
    $colors = Get-Colors
    $area = Add-Header $w $colors 'Restore from Azure' ''
    $a = 'Top, Left'
    $null = & $add 'Label' 16 18 110 20 'Computer' $a $area
    $tbPc = & $add 'TextBox' 130 15 220 24 $env:COMPUTERNAME $a $area
    $btLoad = & $add 'Button' 360 13 184 28 'List backups' $a $area
    $lb = & $add 'ListBox' 16 52 528 230 '' $a $area
    $null = & $add 'Label' 16 297 110 20 'Only files like' $a $area
    $tbF = & $add 'TextBox' 130 294 414 24 '*' $a $area
    $null = & $add 'Label' 130 321 414 20 '* = everything.  Example: *\Documents\*.docx' $a $area
    $null = & $add 'Label' 16 351 110 20 'Restore into' $a $area
    $tbT = & $add 'TextBox' 130 348 320 24 'C:\Restore' $a $area
    $btB = & $add 'Button' 456 346 88 28 'Browse...' $a $area
    $btGo = & $add 'Button' 414 392 130 32 'Restore' $a $area
    Set-ButtonLook $btGo $colors -Primary
    $btLoad.Add_Click({ & $guard {
                $lb.Items.Clear()
                Connect-Destination (Get-Settings)
                foreach ($r in (Get-Runs $tbPc.Text.Trim())) { $null = $lb.Items.Add($r) }
                if ($lb.Items.Count) { $lb.SelectedIndex = 0 } else { throw 'No finished backups were found for this computer.' }
            } })
    $btB.Add_Click({
            $d = New-Object Windows.Forms.FolderBrowserDialog
            if ($d.ShowDialog($w) -eq 'OK') { $tbT.Text = $d.SelectedPath }
        })
    $btGo.Add_Click({ & $guard {
                if (-not $lb.SelectedItem) { throw 'Click "List backups" and choose one first.' }
                $t = $tbT.Text.Trim()
                if (-not $t) { throw 'Choose a folder to restore into.' }
                if (($t + $tbF.Text + $tbPc.Text).Contains('"')) { throw 'Quotes are not allowed here.' }
                if ($t.EndsWith('\')) { $t += '\' }
                $f = $tbF.Text.Trim()
                if (-not $f) { $f = '*' }
                if ($f.EndsWith('\')) { $f += '*' }
                Start-Console "-Action Restore -Computer ""$($tbPc.Text.Trim())"" -RunId ""$($lb.SelectedItem)"" -Filter ""$f"" -RestoreTo ""$t"""
                $w.Close()
            } })
    if ($Picture) { $w.Add_Shown({ Save-Picture $w $Picture; $w.Close() }) }
    $null = $w.ShowDialog($Owner)
}

# Dot-sourced by the tests: only the functions are wanted
if ($MyInvocation.InvocationName -eq '.') { return }

# ---------------------------------------------------------------- start
$code = 0
try {
    if ($Action -in 'Gui', 'Schedule', 'Unschedule', 'Update', 'EnableEncryption', 'DisableEncryption' -and -not (Test-Admin)) {
        # Ask Windows for administrator rights (needed for the task and for other users' files)
        Start-Process (Get-Process -Id $PID).Path -Verb RunAs -ArgumentList "-NoProfile -STA -ExecutionPolicy Bypass -File ""$PSCommandPath"" -Action $Action$(if ($Action -in 'Update', 'EnableEncryption', 'DisableEncryption') { ' -Pause' })"
        exit 0
    }
    if ($Action -eq 'CheckUpdate') { Show-UpdateCheck; exit 0 }
    Initialize-DataDir
    switch ($Action) {
        'Gui' { Show-Gui }
        'Backup' { $code = @(Start-BackupWithGuard)[-1] }
        'Resume' { $code = @(Start-Resume)[-1] }
        'Preview' { Show-Preview }
        'ListRuns' { Connect-Destination (Get-Settings); Get-Runs $Computer | ForEach-Object { $_ } }
        'Restore' { $code = @(Invoke-Restore)[-1] }
        'TestRestore' { Connect-Destination (Get-Settings); if (-not (Invoke-RestoreTest -Now)) { $code = 1 } }
        'Schedule' { Install-Schedule }
        'Unschedule' { Uninstall-Schedule }
        'Update' { Update-BlobJager }
        'EnableEncryption' { Enable-Encryption }
        'DisableEncryption' { Disable-Encryption }
    }
} catch {
    $code = 2
    $m = (Get-RootException $_).Message
    Write-Host $m -ForegroundColor Red
    Write-Verbose $_.ScriptStackTrace
    if ($Action -in 'Gui', 'Schedule', 'Unschedule') {
        [BlobJagerNative]::ShowConsole($true)
        Write-Host $_.InvocationInfo.PositionMessage
        $Pause = $true
    }
}
if ($Pause) { $null = Read-Host "`nPress Enter to close" }
exit $code
