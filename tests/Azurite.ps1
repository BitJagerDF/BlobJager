# Dot-source this in BeforeAll: makes a container in Azurite and sets $sasUrl for it.
# The emulator's fixed account and key, published by Microsoft: not a secret
$account = 'devstoreaccount1'
$devKey = 'Eby8vdM02xNOcqFlqUwJPLlmEtlCDXJ1OUzFT50uSRZ6IFsuFq2UVErCz4I6tq/K1SZFPTOtr/KBHBeksoGMGw=='
function Get-TestSas([string]$Permissions) {
    $end = [datetime]::UtcNow.AddDays(60).ToString('yyyy-MM-ddTHH:mm:ssZ')
    $text = (@($account, $Permissions, 'b', 'sco', '', $end, '', 'https,http', '2021-12-02', '') -join "`n") + "`n"
    $mac = New-Object Security.Cryptography.HMACSHA256 -ArgumentList @(, [Convert]::FromBase64String($devKey))
    $sig = [Convert]::ToBase64String($mac.ComputeHash([Text.Encoding]::UTF8.GetBytes($text)))
    "sv=2021-12-02&ss=b&srt=sco&sp=$Permissions&se=$([Uri]::EscapeDataString($end))&spr=https,http&sig=$([Uri]::EscapeDataString($sig))"
}
$container = 'test' + [guid]::NewGuid().ToString('N').Substring(0, 12)
$base = "http://127.0.0.1:10000/$account/$container"
if ($env:BLOBJAGER_TEST_AZURITE) {
    $null = Invoke-WebRequest -Method Put -Uri "$base`?restype=container&$(Get-TestSas 'rwlc')" -UseBasicParsing
}
# Same permissions as the README asks for: no delete
$sasUrl = "$base`?$(Get-TestSas 'rwlc')"
