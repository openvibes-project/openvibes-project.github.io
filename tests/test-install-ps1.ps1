# install.ps1 on a real Windows (CI job "Windows installer"), in Windows
# PowerShell 5.1 as administrator, the way the console's line runs it. DIR is
# an agent release's files (SHA256SUMS and the MSI), served here over HTTP.
#   powershell -ExecutionPolicy Restricted cannot run this file; the line itself can.
param([Parameter(Mandatory = $true)][string]$Dir)
$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot
$data = Join-Path $env:ProgramData 'OpenVIBES\Agent'
function Fail($text) { throw "test-install-ps1: $text" }

$web = Join-Path $env:TEMP ('ov-web-' + [guid]::NewGuid())
Copy-Item -Recurse $Dir $web
Copy-Item (Join-Path $root 'install.ps1') $web
$server = Start-Process python -ArgumentList '-m', 'http.server', '8123', '--bind', '127.0.0.1', '-d', "`"$web`"" -PassThru -WindowStyle Hidden
$env:OPENVIBES_RELEASES = 'http://127.0.0.1:8123'
try {
    foreach ($i in 1..30) {
        try { Invoke-WebRequest -UseBasicParsing "$env:OPENVIBES_RELEASES/SHA256SUMS" | Out-Null; break } catch { Start-Sleep 1 }
    }
    $cert = New-SelfSignedCertificate -DnsName 'platform.invalid' -CertStoreLocation Cert:\LocalMachine\My
    Remove-Item "Cert:\LocalMachine\My\$($cert.Thumbprint)"
    $url64 = { param($bytes) [Convert]::ToBase64String($bytes).TrimEnd('=').Replace('+', '-').Replace('/', '_') }
    # Starts with a dash, as one token in 64 does: the quotes in the line
    # keep PowerShell from reading it as a parameter's name.
    $token = '-' + ('Ab_9' * 11).Substring(0, 42)
    $key = $token + (& $url64 $cert.RawData)

    # As the console's line, in a new Windows PowerShell under the strictest policy.
    function Run-Line([string]$address, [string]$k) {
        $line = "& ([scriptblock]::Create((irm $env:OPENVIBES_RELEASES/install.ps1))) $address '$k'"
        $ErrorActionPreference = 'Continue'
        $out = & powershell.exe -NoProfile -ExecutionPolicy Restricted -Command $line 2>&1 | Out-String
        # Wrapped at the console's width.
        return ($out -replace '\s+', ' ')
    }
    function Refused([string]$what, [string]$why, [string]$address, [string]$k) {
        $out = Run-Line $address $k
        if ($out -notlike "*$why*") { Fail "${what}: $out" }
        if (Get-Service openvibes-agent -ErrorAction SilentlyContinue) { Fail "${what}: the agent was installed" }
        Write-Host "ok ${what}: refused"
    }
    Refused 'a cut key' 'the key is not complete' '192.0.2.10' $key.Substring(0, $key.Length - 9)
    Refused 'a token alone' 'the key is not complete' '192.0.2.10' $token
    Refused 'an address that is not one' 'is not an address' 'https://192.0.2.10' $key
    $sums = Join-Path $web 'SHA256SUMS'
    $good = Get-Content -Raw $sums
    $name = (Get-ChildItem $web -Filter 'openvibes-agent-*-x64.msi').Name
    [IO.File]::WriteAllText($sums, ($good -replace "[0-9a-f]{64}  $([regex]::Escape($name))", (('0' * 64) + "  $name")))
    Refused 'an MSI that is not the release''s' 'does not match its SHA-256' '192.0.2.10' $key
    [IO.File]::WriteAllText($sums, ('0' * 64) + "  openvibes-agent-install`n")
    Refused 'a release without an MSI' 'has no Windows installer' '192.0.2.10' $key
    [IO.File]::WriteAllText($sums, $good)

    $out = Run-Line '192.0.2.10:18500' $key
    if ($out -notlike '*done. This host appears*') { Fail "install: $out" }
    if ($out -like "*$token*") { Fail 'the token is shown' }
    $service = Get-Service openvibes-agent
    if ($service.Status -ne 'Running') { Fail "the service is $($service.Status)" }
    $config = Get-Content -Raw (Join-Path $data 'agent.toml')
    if ($config -notmatch 'platform_url = "https://192\.0\.2\.10:18500"') { Fail "agent.toml: $config" }
    if ((Get-Content -Raw (Join-Path $data 'token')).Trim() -cne $token) { Fail 'the token file is wrong' }
    $kept = New-Object Security.Cryptography.X509Certificates.X509Certificate2 (Join-Path $data 'platform-ca.crt')
    if ($kept.Thumbprint -ne $cert.Thumbprint) { Fail 'the CA is not the one in the key' }
    if (Get-ChildItem (Join-Path $env:SystemRoot 'Temp') -Filter 'openvibes-*') { Fail 'files left in Temp' }
    Write-Host 'ok the line installs the agent, pointed at the platform with its CA and token'
} finally {
    Stop-Process $server -Force
    Remove-Item -Recurse -Force $web
}
Write-Host 'test-install-ps1: all checks passed'
