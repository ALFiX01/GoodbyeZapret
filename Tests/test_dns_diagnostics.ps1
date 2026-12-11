$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot -Parent
$helper = Join-Path $root 'Project\tools\GetDnsDiagnostic.ps1'

function Get-NetIPConfiguration {
    @(
        [pscustomobject]@{ InterfaceIndex = 1; NetAdapter = @{ Status = 'Up' }; IPv4DefaultGateway = @{ NextHop = '192.168.0.1' } }
        [pscustomobject]@{ InterfaceIndex = 2; NetAdapter = @{ Status = 'Disconnected' }; IPv4DefaultGateway = @{ NextHop = '192.168.1.1' } }
        [pscustomobject]@{ InterfaceIndex = 3; NetAdapter = @{ Status = 'Up' }; IPv4DefaultGateway = $null }
    )
}
function Get-DnsClientServerAddress {
    param($AddressFamily, $InterfaceIndex)
    $rows = @(
        [pscustomobject]@{ InterfaceIndex = 1; ServerAddresses = $global:testActiveDns }
        [pscustomobject]@{ InterfaceIndex = 2; ServerAddresses = @('192.168.1.1') }
        [pscustomobject]@{ InterfaceIndex = 3; ServerAddresses = @('192.168.2.1') }
    )
    if ($null -ne $InterfaceIndex) { $rows | Where-Object { $_.InterfaceIndex -in $InterfaceIndex } } else { $rows }
}
function Invoke-Diagnostic {
    if (Test-Path $helper) { return (& $helper) }
    # Exercise the existing fallback before the helper is introduced.
    $source = Get-Content (Join-Path $root 'Project\Launcher.bat') -Raw -Encoding UTF8
    $command = [regex]::Match($source, '-Command "(\$ErrorActionPreference=''SilentlyContinue''; \(Get-DnsClientServerAddress[^\r\n]+?)"').Groups[1].Value
    if (-not $command) { throw 'DNS diagnostic entry point not found' }
    $addresses = @(& ([scriptblock]::Create($command)))
    if ($addresses -match '^192\.168\.') { 'Local' } elseif ($addresses.Count) { 'Ok' } else { 'Missing' }
}

$global:testActiveDns = @('8.8.8.8', '8.8.4.4')
$actual = Invoke-Diagnostic
if ($actual -ne 'Ok') { throw "Public DNS on active Ethernet: expected Ok, got $actual (inactive/virtual DNS leaked into check)" }
Write-Host 'PASS: public DNS ignores disconnected and gateway-less adapters'

$global:testActiveDns = @('192.168.0.1')
if ((Invoke-Diagnostic) -ne 'Local') { throw 'Active local DNS must still warn' }
Write-Host 'PASS: active local DNS still warns'

$global:testActiveDns = @()
if ((Invoke-Diagnostic) -ne 'Missing') { throw 'Missing active DNS must still warn' }
Write-Host 'PASS: missing active DNS still warns'

function Get-NetIPConfiguration { @() }
if ((Invoke-Diagnostic) -ne 'Unknown') { throw 'No active connection must not report missing DNS' }
Write-Host 'PASS: no active connection reports unknown'

function Get-NetIPConfiguration { throw 'Access denied' }
if ((Invoke-Diagnostic) -ne 'Unknown') { throw 'Query failure must not report missing DNS' }
Write-Host 'PASS: query failure reports unknown'

# Exercise CMD parsing and status-to-warning mapping without changing network settings.
$source = Get-Content (Join-Path $root 'Project\Launcher.bat') -Raw -Encoding UTF8
$block = $source.Substring($source.IndexOf('set "DNSCheckResult=Ok"'))
$block = $block.Substring(0, $block.IndexOf('set "IPv6CheckResult=Ok"'))
if (-not $block.Contains('%ParentDirPath%\tools\GetDnsDiagnostic.ps1')) { throw 'Invalid helper path' }
$temp = Join-Path ([IO.Path]::GetTempPath()) ([guid]::NewGuid().ToString() + '.cmd')
try {
    foreach ($status in @('Ok', 'Local', 'Missing', 'Unknown')) {
        $stub = [regex]::Replace($block, 'powershell -NoProfile[^\r\n]+?2\^>nul', "echo $status")
        $batch = "@echo off`r`nsetlocal EnableDelayedExpansion`r`n" + $stub + "`r`necho RESULT=!DNSCheckResult!`r`n"
        [IO.File]::WriteAllText($temp, $batch, [Text.UTF8Encoding]::new($false))
        $output = & cmd /d /c $temp
        $expected = if ($status -eq 'Ok') { 'Ok' } else { 'Problem' }
        if ($output -notcontains "RESULT=$expected") { throw "CMD status $status failed: $output" }
    }
    Write-Host 'PASS: launcher maps all diagnostic statuses correctly'
}
finally { Remove-Item -LiteralPath $temp -ErrorAction SilentlyContinue }
Remove-Variable testActiveDns -Scope Global
