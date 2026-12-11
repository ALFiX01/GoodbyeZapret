$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
$sandbox = Join-Path ([IO.Path]::GetTempPath()) ('gz-transaction-' + [guid]::NewGuid().ToString())
$project = Join-Path $sandbox 'project'
$env:APPDATA = Join-Path $sandbox 'appdata'
$env:ProgramData = Join-Path $sandbox 'programdata'
$env:YT = '1'
$settings = Join-Path $env:APPDATA 'GoodbyeZapret\configurator.txt'
$destination = Join-Path $project 'configs\Custom\ConfiguratorFix.txt'
$toolDir = Join-Path $project 'tools\config_builder'
foreach ($directory in $toolDir, (Join-Path $project 'bin'), (Split-Path -Parent $settings), (Split-Path -Parent $destination)) {
    $null = [IO.Directory]::CreateDirectory($directory)
}
$servicePath = Join-Path $project 'tools\service\GoodbyeZapretService.exe'
$null = [IO.Directory]::CreateDirectory((Split-Path -Parent $servicePath))
[IO.File]::WriteAllBytes($servicePath, [byte[]]@())
Copy-Item (Join-Path $repo 'Project\tools\PresetRunner.ps1') (Join-Path $project 'tools')
Copy-Item (Join-Path $repo 'Project\tools\ApplyConfigurator.ps1') (Join-Path $project 'tools')
Copy-Item (Join-Path $repo 'Project\tools\config_builder\builder.exe') $toolDir
foreach ($name in 'winws2.exe', 'cygwin1.dll', 'WinDivert.dll') {
    Copy-Item (Join-Path $repo "Project\bin\$name") (Join-Path $project 'bin')
}
'old-preset' | Set-Content -LiteralPath $destination
'YT="7"' | Set-Content -LiteralPath $settings
$catalog = Join-Path $toolDir 'strategiesZ2.json'
$mock = Join-Path $sandbox 'mock.ps1'
@'
param($Root, $FailureMode, $Trace)
$isService = $FailureMode -like 'Service*'
$global:gztServiceState = 'Running'
$savedImage = 'old-service.exe --preset "' + (Join-Path $Root 'configs\Custom\ConfiguratorFix.txt') + '"'
$global:gztImage = $savedImage
function Get-Service {
    param($Name, $ErrorAction)
    if ($isService) {
        $controller = [pscustomobject]@{ Status = $global:gztServiceState }
        $controller | Add-Member ScriptMethod WaitForStatus {
            param($status, $timeout)
            if ($this.Status -ne $status) { throw "Expected $status, got $($this.Status)" }
        }
        return $controller
    }
}
function Get-CimInstance {
    param($ClassName, $Filter)
    if (-not $isService) { return }
    if ($ClassName -eq 'Win32_Service') {
        return [pscustomobject]@{ State = $global:gztServiceState; ProcessId = 20; PathName = $global:gztImage }
    }
    if ($Filter -like 'ParentProcessId=*') {
        return [pscustomobject]@{ ProcessId = 12345; ExecutablePath = (Join-Path $Root 'bin\winws2.exe') }
    }
}
function Invoke-CimMethod {
    param($InputObject, $MethodName, $Arguments)
    $global:gztImage = $Arguments.PathName
    if ($global:gztImage -eq $savedImage) { 'service-restored' | Add-Content -LiteralPath $Trace }
    [pscustomobject]@{ ReturnValue = 0 }
}
function Stop-Service {
    param($Name, $ErrorAction)
    $global:gztServiceState = 'Stopped'
}
function Start-Service {
    param($Name)
    'started' | Add-Content -LiteralPath $Trace
    $global:gztServiceState = 'Running'
}
function Get-Process {
    param($Name, $Id, $ErrorAction)
    if ($Id -eq 12345 -and $isService) {
        $result = [pscustomobject]@{ Id = $Id; HasExited = $false; Failed = ($FailureMode -eq 'ServiceStartup') }
        $result | Add-Member ScriptMethod WaitForExit { param($timeout) $this.Failed }
        return $result
    }
}
function Stop-Process {
    param($InputObject, [switch]$Force)
    if ($InputObject.Id -ne 12345) { throw 'Unexpected PID for rollback' }
    'engine-stopped' | Add-Content -LiteralPath $Trace
}
function ipconfig {}
function Start-Process {
    param($FilePath, $ArgumentList, $WorkingDirectory, $WindowStyle, [switch]$PassThru, $RedirectStandardOutput, $RedirectStandardError)
    if ($FilePath -notlike '*\winws2.exe') { throw "Unexpected process $FilePath" }
    'started' | Add-Content -LiteralPath $Trace
    $result = [pscustomobject]@{ Id = 12345; HasExited = $false; ExitCode = 17; Failed = ($FailureMode -eq 'Startup') }
    $result | Add-Member ScriptMethod WaitForExit { param($timeout) $this.Failed }
    return $result
}
$action = if ($isService) { 'RestartService' } else { 'Interactive' }
& (Join-Path $Root 'tools\ApplyConfigurator.ps1') -Root $Root -Action $action
exit $LASTEXITCODE
'@ | Set-Content -LiteralPath $mock -Encoding UTF8

try {
    $trace = Join-Path $sandbox 'starts.txt'
    $portsFile = Join-Path (Split-Path -Parent $settings) 'ports.bat'
    foreach ($case in 'DryRun', 'Startup', 'ServiceStartup', 'Commit', 'Success', 'ServiceSuccess') {
        'old-preset' | Set-Content -LiteralPath $destination
        'YT="7"' | Set-Content -LiteralPath $settings
        $argument = if ($case -eq 'DryRun') { '--invalid-for-test=1' } else { '--payload=tls_client_hello' }
        ('{"prefix_rules":[["--wf-tcp-out=443"]],"services":{"YouTube":{"1":[["--filter-tcp=443","'+$argument+'"]]}}}') |
            Set-Content -LiteralPath $catalog -Encoding ASCII
        Remove-Item -LiteralPath $trace -ErrorAction SilentlyContinue
        if ($case -eq 'Commit') { $null = [IO.Directory]::CreateDirectory($portsFile) }
        $messages = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $mock $project $case $trace 2>&1
        $code = $LASTEXITCODE
        if ($case -like '*Success') {
            if ($code -ne 0 -or -not ((Get-Content $settings -Raw).Contains('YT="1"')) -or
                -not ((Get-Content $destination -Raw).Contains('--filter-tcp=443'))) { throw "Commit failed: $messages" }
        }
        else {
            if ($code -eq 0 -or (Get-Content $destination) -ne 'old-preset' -or
                (Get-Content $settings) -ne 'YT="7"') { throw "Previous configuration was not preserved: $messages" }
            $expected = switch ($case) {
                DryRun { '--dry-run failed' }
                ServiceStartup { 'Service engine PID 12345 exited during startup' }
                Commit { 'ports.bat' }
                default { 'exited during startup with code 17' }
            }
            if (($messages -join ' ') -notlike "*$expected*") { throw "Wrong failure for ${case}: $messages" }
        }
        if ((Test-Path -LiteralPath $trace) -ne ($case -ne 'DryRun')) { throw "Unexpected launch: $messages" }
        if ($case -eq 'ServiceStartup' -and (Get-Content $trace) -notcontains 'service-restored') {
            throw "Previous service image was not restored: $messages"
        }
        if ($case -eq 'Commit') {
            if ((Get-Content $trace) -notcontains 'engine-stopped') { throw "Engine was not rolled back: $messages" }
            Remove-Item -LiteralPath $portsFile
        }
        Write-Host "[PASS] $case"
    }
}
finally {
    $target = [IO.Path]::GetFullPath($sandbox)
    $parent = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\') + '\'
    if ($target.StartsWith($parent, [StringComparison]::OrdinalIgnoreCase) -and (Split-Path $target -Leaf) -like 'gz-transaction-*') {
        Remove-Item -LiteralPath $target -Recurse -Force -ErrorAction SilentlyContinue
    }
}
