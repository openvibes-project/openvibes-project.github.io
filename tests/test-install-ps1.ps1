# install.ps1 on a real Windows (CI job "Windows installer"), in Windows
# PowerShell 5.1 as administrator, the way the console's line runs it. DIR
# holds a released MSI, served here over HTTP beside a copy of install.ps1
# that points here and pins it, as publishing does.
#   powershell -ExecutionPolicy Restricted cannot run this file; the line itself can.
param([Parameter(Mandatory = $true)][string]$Dir)
$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot
$data = Join-Path $env:ProgramData 'OpenVIBES\Agent'
function Fail($text) { throw "test-install-ps1: $text" }

$web = Join-Path $env:TEMP ('ov-web-' + [guid]::NewGuid())
$site = 'http://127.0.0.1:8123'
New-Item -ItemType Directory $web | Out-Null
Copy-Item -Recurse $Dir (Join-Path $web 'windows')
$msi = Get-Item (Join-Path $web 'windows\openvibes-agent-*-x64.msi')
function Publish([string]$name, [string]$sha) {
    $text = (Get-Content -Raw (Join-Path $root 'install.ps1')).Replace("'https://openvibes-project.github.io'", "'$site'")
    $text = $text.Replace("`$msiName = 'unset'", "`$msiName = '$name'").Replace("`$msiSha256 = 'unset'", "`$msiSha256 = '$sha'")
    [IO.File]::WriteAllText((Join-Path $web 'install.ps1'), $text)
}
$good = (Get-FileHash -Algorithm SHA256 $msi).Hash.ToLower()
Publish $msi.Name $good
$server = Start-Job -ArgumentList $web, "$site/" {
    param($web, $prefix)
    $listener = New-Object Net.HttpListener
    $listener.Prefixes.Add($prefix)
    $listener.Start()
    while ($true) {
        $context = $listener.GetContext()
        $file = Join-Path $web $context.Request.Url.AbsolutePath.TrimStart('/')
        if (Test-Path -PathType Leaf $file) {
            $bytes = [IO.File]::ReadAllBytes($file)
            $context.Response.ContentLength64 = $bytes.Length
            $context.Response.OutputStream.Write($bytes, 0, $bytes.Length)
        } else { $context.Response.StatusCode = 404 }
        $context.Response.Close()
    }
}
try {
    foreach ($i in 1..30) {
        try { Invoke-WebRequest -UseBasicParsing "$site/install.ps1" | Out-Null; break } catch { Start-Sleep 1 }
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
        $line = "& ([scriptblock]::Create((irm $site/install.ps1))) $address '$k'"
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
    Publish $msi.Name ('0' * 64)
    Refused 'an MSI that is not the published one' 'does not match its SHA-256' '192.0.2.10' $key
    Publish 'unset' 'unset'
    Refused 'a site without an MSI' 'no Windows agent is published yet' '192.0.2.10' $key
    Publish $msi.Name $good

    # The work folder: nobody but administrators and SYSTEM.
    $sddl = [regex]::Match((Get-Content -Raw (Join-Path $root 'install.ps1')), "SddlForm\('([^']+)'\)").Groups[1].Value
    $acl = New-Object Security.AccessControl.DirectorySecurity
    $acl.SetSecurityDescriptorSddlForm($sddl)
    $probe = Join-Path $env:SystemRoot ('Temp\ov-probe-' + [guid]::NewGuid())
    [void][IO.Directory]::CreateDirectory($probe, $acl)
    $who = (Get-Acl $probe).Access | ForEach-Object { $_.IdentityReference.Translate([Security.Principal.SecurityIdentifier]).Value } | Sort-Object -Unique
    Remove-Item $probe
    if ("$who" -ne 'S-1-5-18 S-1-5-32-544') { Fail "the work folder is open to: $who" }
    Write-Host 'ok the work folder is for administrators and SYSTEM only'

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
    Remove-Job -Force $server
    Remove-Item -Recurse -Force $web
}
Write-Host 'test-install-ps1: all checks passed'
