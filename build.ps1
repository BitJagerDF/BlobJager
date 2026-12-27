<#
.SYNOPSIS
    Verifies BlobJager: lint, tests and a smoke test. Fails on the first problem.
.DESCRIPTION
    Downloads the pinned build modules to .tools, checked against their SHA-256. Nothing is installed on the machine.
    Works on Windows PowerShell 5.1 and PowerShell 7. On Linux without PowerShell, use ./verify.sh.
#>
[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

$tools = @(
    @{ Name = 'Pester'; Version = '6.3.0'; Sha256 = 'cb60972ace947c6f4ca37b4d32fef91b49bfc317bc3a66fddf74d4193fc2a3a2' }
    @{ Name = 'PSScriptAnalyzer'; Version = '1.25.0'; Sha256 = '14e634c828eb98efb9f40b2918ba90f139ed5eccdf663a2a747736d996995d60' }
)

foreach ($tool in $tools) {
    $folder = Join-Path $PSScriptRoot ".tools/modules/$($tool.Name)/$($tool.Version)"
    $manifest = Join-Path $folder "$($tool.Name).psd1"
    if (-not (Test-Path $manifest)) {
        New-Item -ItemType Directory -Path $folder -Force | Out-Null
        $zip = "$folder.zip"
        $uri = "https://www.powershellgallery.com/api/v2/package/$($tool.Name)/$($tool.Version)"
        Invoke-WebRequest -Uri $uri -OutFile $zip -UseBasicParsing
        if ((Get-FileHash -Path $zip -Algorithm SHA256).Hash -ne $tool.Sha256) {
            throw "Checksum mismatch for $($tool.Name) $($tool.Version)."
        }
        Expand-Archive -Path $zip -DestinationPath $folder -Force
        Remove-Item -Path $zip
    }
    Import-Module -Name $manifest -Force
}

Write-Output '== Lint'
$settings = Join-Path $PSScriptRoot 'PSScriptAnalyzerSettings.psd1'
$issues = @(foreach ($target in 'src', 'tests', 'build.ps1') {
        Invoke-ScriptAnalyzer -Path (Join-Path $PSScriptRoot $target) -Recurse -Settings $settings
    })
if ($issues.Count -gt 0) {
    $issues | Format-Table -AutoSize | Out-String | Write-Output
    throw "PSScriptAnalyzer found $($issues.Count) issue(s)."
}

Write-Output '== Tests'
$result = Invoke-Pester -Path (Join-Path $PSScriptRoot 'tests') -PassThru
if ($result.Result -ne 'Passed' -or $result.PassedCount -eq 0) {
    throw "Tests did not pass: $($result.FailedCount) failed, $($result.PassedCount) passed."
}

Write-Output '== Smoke test: import in a new process'
$shell = (Get-Process -Id $PID).Path
$module = Join-Path $PSScriptRoot 'src/BlobJager/BlobJager.psd1'
& $shell -NoProfile -NonInteractive -Command "`$ErrorActionPreference = 'Stop'; Import-Module '$module'; (Get-Module BlobJager).Version.ToString()"
if ($LASTEXITCODE -ne 0) { throw 'The module does not import.' }

Write-Output 'Verified.'
