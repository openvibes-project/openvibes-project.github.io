# OpenVIBES agent installer for Windows (https://openvibes-project.github.io/install.ps1).
#   & ([scriptblock]::Create((irm https://openvibes-project.github.io/install.ps1))) ADDRESS[:PORT] 'KEY'
# in PowerShell as administrator installs the newest agent and enrolls it with
# the platform at ADDRESS. The console's Enrollment page gives the line; KEY is
# the enrollment token (43 characters), then the platform's CA certificate
# (base64url of its DER). The CA travels in the line because the platform
# speaks TLS 1.3 only, which Windows before 11 and Server 2022 does not.
# Run as a script block, not a file, it works under every execution policy.
# Windows PowerShell 5.1 or later; stops at the first failure.
param([string]$Platform, [string]$Key)
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'   # 5.1's progress bar slows downloads
# Test hook (tests/test-install-ps1.ps1): another place for the release's files.
$releases = 'https://github.com/openvibes-project/openvibes-agent/releases/latest/download'
if ($env:OPENVIBES_RELEASES) { $releases = $env:OPENVIBES_RELEASES }

function Say([string]$text) { Write-Host "openvibes install: $text" }
function Stop-Install([string]$text) { throw "openvibes install: $text" }

if ($Platform -notmatch '^[A-Za-z0-9][A-Za-z0-9.-]*(:[0-9]{1,5})?$') {
    Stop-Install 'the first value is not an address: copy the whole line from the console again'
}
$ca = $null
if ($Key -cmatch '^([A-Za-z0-9_-]{43})([A-Za-z0-9_-]+)$') {
    $token = $Matches[1]
    $text = $Matches[2].Replace('-', '+').Replace('_', '/')
    try {
        $der = [Convert]::FromBase64String($text.PadRight($text.Length + (4 - $text.Length % 4) % 4, '='))
        $ca = New-Object Security.Cryptography.X509Certificates.X509Certificate2 -ArgumentList @(, $der)
    } catch { $ca = $null }
}
# A cut-off certificate does not parse, or is shorter than it says.
if (-not $ca -or $ca.RawData.Length -ne $der.Length) {
    Stop-Install 'the key is not complete: copy the whole line from the console again'
}
$me = New-Object Security.Principal.WindowsPrincipal ([Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $me.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Stop-Install 'open PowerShell as administrator and paste the line again'
}
if ($env:PROCESSOR_ARCHITECTURE -ne 'AMD64') { Stop-Install 'the agent is for 64-bit (x64) Windows' }
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

# Not the user's own Temp: a program without administrator rights could swap
# the MSI there between the check and the install.
$work = Join-Path $env:SystemRoot ('Temp\openvibes-' + [guid]::NewGuid())
New-Item -ItemType Directory $work | Out-Null
try {
    $sums = Join-Path $work 'SHA256SUMS'
    Invoke-WebRequest -UseBasicParsing "$releases/SHA256SUMS" -OutFile $sums
    $line = @(Get-Content $sums | Where-Object { $_ -cmatch '^[0-9a-f]{64}  openvibes-agent-[0-9][0-9.]*-x64\.msi$' })
    if ($line.Count -ne 1) { Stop-Install 'the newest agent release has no Windows installer' }
    $want, $name = $line[0] -split '  '
    $msi = Join-Path $work $name
    Say "downloading $name"
    Invoke-WebRequest -UseBasicParsing "$releases/$name" -OutFile $msi
    if ((Get-FileHash -Algorithm SHA256 $msi).Hash -ne $want) { Stop-Install "$name does not match its SHA-256" }

    # The MSI takes the CA from beside itself, only with its fingerprint.
    $pem = "-----BEGIN CERTIFICATE-----`n" + [Convert]::ToBase64String($der, 'InsertLineBreaks') + "`n-----END CERTIFICATE-----`n"
    [IO.File]::WriteAllText((Join-Path $work 'openvibes-platform-ca.crt'), $pem)
    $sha = [Security.Cryptography.SHA256]::Create()
    $fingerprint = [BitConverter]::ToString($sha.ComputeHash($der)).Replace('-', '')
    Say 'installing'
    $run = Start-Process msiexec.exe -Wait -PassThru -ArgumentList `
        "/i `"$msi`" /qn PLATFORM_URL=https://$Platform PLATFORM_CA_SHA256=$fingerprint ENROLLMENT_TOKEN=$token"
    if ($run.ExitCode -notin 0, 3010) {
        Stop-Install "the installer failed (msiexec $($run.ExitCode)); the reason is in Event Viewer, Windows Logs, Application"
    }
    Say 'done. This host appears in the console under Hosts within a minute.'
} finally {
    Remove-Item -Recurse -Force $work -ErrorAction SilentlyContinue
}
