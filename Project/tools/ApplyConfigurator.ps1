param(
    [Parameter(Mandatory = $true)][string]$Root,
    [ValidateSet('Interactive', 'RestartService', 'InstallService')][string]$Action = 'Interactive'
)

$ErrorActionPreference = 'Stop'
$Root = [IO.Path]::GetFullPath($Root)
. (Join-Path $PSScriptRoot 'PresetRunner.ps1') -LoadFunctions -ProjectDir $Root

function Set-ServiceImage($service, [string]$image) {
    $result = Invoke-CimMethod -InputObject $service -MethodName Change -Arguments @{ PathName = $image }
    if ($result.ReturnValue -ne 0) { throw "Could not configure GoodbyeZapret service: $($result.ReturnValue)" }
}

function Wait-ProjectServiceEngine {
    $controller = Get-Service -Name GoodbyeZapret
    $controller.WaitForStatus('Running', [TimeSpan]::FromSeconds(15))
    $service = Get-CimInstance Win32_Service -Filter "Name='GoodbyeZapret'"
    $expected = Join-Path $Root 'bin\winws2.exe'
    $child = Get-CimInstance Win32_Process -Filter "ParentProcessId=$($service.ProcessId)" |
        Where-Object { $_.ExecutablePath -ieq $expected } | Select-Object -First 1
    if (-not $child) { throw 'GoodbyeZapret did not start its project winws2 process.' }
    $process = Get-Process -Id $child.ProcessId
    if ($process.WaitForExit(1500)) { throw "Service engine PID $($process.Id) exited during startup." }
    return $process
}

function Install-File([string]$source, [string]$target) {
    $parent = Split-Path -Parent $target
    $null = [IO.Directory]::CreateDirectory($parent)
    $scratch = Join-Path $parent ('.gz-' + [guid]::NewGuid().ToString())
    $backup = $scratch + '.backup'
    try {
        [IO.File]::Copy($source, $scratch)
        if ([IO.File]::Exists($target)) { [IO.File]::Replace($scratch, $target, $backup) }
        else { [IO.File]::Move($scratch, $target) }
        return [pscustomobject]@{ Target = $target; Backup = $backup }
    }
    catch { throw "Could not save ${target}: $($_.Exception.Message)" }
    finally { [IO.File]::Delete($scratch) }
}

function Restore-File($change) {
    if ([IO.File]::Exists($change.Backup)) {
        $discard = $change.Backup + '.discard'
        [IO.File]::Replace($change.Backup, $change.Target, $discard)
        [IO.File]::Delete($discard)
    }
    else { [IO.File]::Delete($change.Target) }
}

$liveSettings = Join-Path $env:APPDATA 'GoodbyeZapret'
$work = Join-Path ([IO.Path]::GetTempPath()) ('GoodbyeZapret-' + [guid]::NewGuid().ToString())
$stageSettings = Join-Path $work 'GoodbyeZapret'
$candidate = Join-Path $work 'ConfiguratorFix.txt'
$destination = Join-Path $Root 'configs\Custom\ConfiguratorFix.txt'
$builder = Join-Path $Root 'tools\config_builder\builder.exe'
$serviceExe = Join-Path $Root 'tools\service\GoodbyeZapretService.exe'
$changes = [Collections.Generic.List[object]]::new()
$started = $null
$previousEngines = @()
$previousService = $null
$serviceTouched = $false
$interactiveTouched = $false
$committed = $false
$keepCandidate = $false
$switchLock = New-Object Threading.Mutex($false, 'Local\GoodbyeZapret.Configurator')
$hasLock = $false

try {
    try { $hasLock = $switchLock.WaitOne(0) }
    catch [Threading.AbandonedMutexException] { $hasLock = $true }
    if (-not $hasLock) { throw 'Another configurator change is already in progress.' }
    $null = [IO.Directory]::CreateDirectory($stageSettings)
    $settings = Join-Path $liveSettings 'configurator.txt'
    if ([IO.File]::Exists($settings)) { [IO.File]::Copy($settings, (Join-Path $stageSettings 'configurator.txt')) }
    $selection = [ordered]@{
        youtube='YT'; youtubegooglevideo='YTGV'; youtubequic='YTQ'; twitch='TW'
        discordupdate='DSUPD'; discord='DS'; discordquic='DSQ'; discordmedia='DSMEDIA'
        blacklist='BL'; stun='STUN'; cdn='CDN'; cloudflarecdntcp='CFTCP'
        amazontcp='AMZTCP'; amazonudp='AMZUDP'; custom='CUSTOM'; 'cdn-level'='CDN_LVL'
    }
    $options = @(foreach ($key in $selection.Keys) {
        $value = [Environment]::GetEnvironmentVariable($selection[$key])
        if ($value) { "--$key=$value" }
    })
    $originalAppData = $env:APPDATA
    try {
        $env:APPDATA = $work
        & $builder @options --output $candidate
        if ($LASTEXITCODE -ne 0) { throw "Configurator builder failed ($LASTEXITCODE)." }
    }
    finally { $env:APPDATA = $originalAppData }
    foreach ($name in 'configurator.txt', 'ports.bat') {
        if (-not [IO.File]::Exists((Join-Path $stageSettings $name))) { throw "Missing staged settings file: $name" }
    }
    $resolved = Resolve-Preset $candidate $Root
    Test-PresetEngineArguments $resolved

    $previousService = Get-CimInstance Win32_Service -Filter "Name='GoodbyeZapret'"
    if ($Action -eq 'Interactive' -and $previousService -and $previousService.State -ne 'Stopped') {
        throw 'GoodbyeZapret service is active. Use R in the configurator to apply changes to it.'
    }
    if ($Action -eq 'RestartService' -and (-not $previousService -or
        $previousService.PathName.IndexOf($destination, [StringComparison]::OrdinalIgnoreCase) -lt 0)) {
        throw 'The GoodbyeZapret service is not configured to use ConfiguratorFix.txt. Use U to install it.'
    }

    $servicePid = if ($previousService) { $previousService.ProcessId } else { 0 }
    $previousEngines = @(Get-ProjectEngineSnapshot -ProjectDir $Root -ServicePid $servicePid)
    if ($Action -eq 'Interactive') {
        $interactiveTouched = $true
        $started = Start-PresetProcess $resolved $Root
    }
    else {
        if ($Action -eq 'InstallService') {
            & (Join-Path $PSScriptRoot 'service\BuildGoodbyeZapretService.ps1') -ProjectDir $Root
        }
        if (-not [IO.File]::Exists($serviceExe)) { throw "Service executable missing: $serviceExe" }
        $candidateImage = Join-CommandLineArguments @($serviceExe, '--preset', $candidate, '--project-dir', $Root)
        $finalImage = Join-CommandLineArguments @($serviceExe, '--preset', $destination, '--project-dir', $Root)
        $serviceTouched = $true
        if ($previousService) {
            Stop-Service GoodbyeZapret -ErrorAction Stop
            (Get-Service GoodbyeZapret).WaitForStatus('Stopped', [TimeSpan]::FromSeconds(15))
            Set-ServiceImage $previousService $candidateImage
        }
        else {
            $null = New-Service -Name GoodbyeZapret -BinaryPathName $candidateImage -StartupType Manual
        }
        $interactiveTouched = $true
        Stop-ProjectEngineProcesses -ProjectDir $Root
        Start-Service GoodbyeZapret
        $started = Wait-ProjectServiceEngine
    }

    $changes.Add((Install-File $candidate $destination))
    foreach ($name in 'configurator.txt', 'ports.bat') {
        $changes.Add((Install-File (Join-Path $stageSettings $name) (Join-Path $liveSettings $name)))
    }
    if ($serviceTouched) {
        Set-ServiceImage (Get-CimInstance Win32_Service -Filter "Name='GoodbyeZapret'") $finalImage
        if ($Action -eq 'InstallService') {
            if (-not $previousService) {
                & sc.exe failure GoodbyeZapret reset= 86400 actions= restart/5000/restart/15000/restart/60000 | Out-Null
                if ($LASTEXITCODE -ne 0) { throw 'Could not configure service recovery.' }
                & sc.exe failureflag GoodbyeZapret 1 | Out-Null
                if ($LASTEXITCODE -ne 0) { throw 'Could not enable service recovery.' }
            }
            Set-Service GoodbyeZapret -StartupType Automatic
        }
    }
    if ($started.HasExited) { throw "Engine PID $($started.Id) exited before committing the configuration." }
    $committed = $true
    Write-Host "[OK] ConfiguratorFix saved. Engine PID: $($started.Id)"
}
catch {
    [Console]::Error.WriteLine($_.Exception.Message)
    $restored = $true
    try {
        if ($serviceTouched) {
            Stop-Service GoodbyeZapret -ErrorAction SilentlyContinue
            $controller = Get-Service GoodbyeZapret -ErrorAction SilentlyContinue
            if ($controller) { $controller.WaitForStatus('Stopped', [TimeSpan]::FromSeconds(15)) }
            if ($previousService) {
                Set-ServiceImage $previousService $previousService.PathName
                if ($Action -eq 'InstallService') {
                    $startup = if ($previousService.StartMode -eq 'Auto') { 'Automatic' } else { $previousService.StartMode }
                    Set-Service GoodbyeZapret -StartupType $startup
                }
            }
            elseif ($controller) {
                & sc.exe delete GoodbyeZapret | Out-Null
                if ($LASTEXITCODE -ne 0) { throw 'Could not remove failed service installation.' }
            }
        }
        elseif ($started -and -not $started.HasExited) { Stop-Process -InputObject $started -Force }
    }
    catch {
        $restored = $false
        $keepCandidate = $serviceTouched
        [Console]::Error.WriteLine("Rollback: $($_.Exception.Message)")
        if ($keepCandidate) { [Console]::Error.WriteLine("Staged service preset preserved at $candidate") }
    }
    for ($i = $changes.Count - 1; $i -ge 0; $i--) {
        try { Restore-File $changes[$i] }
        catch {
            $restored = $false
            [Console]::Error.WriteLine("Could not restore $($changes[$i].Target). Backup: $($changes[$i].Backup). $($_.Exception.Message)")
        }
    }
    try {
        if ($restored -and $serviceTouched -and $previousService -and $previousService.State -eq 'Running') {
            Start-Service GoodbyeZapret
        }
        if ($restored -and $interactiveTouched) {
            Restore-ProjectEngineSnapshot -Snapshot $previousEngines -ProjectDir $Root
        }
    }
    catch { [Console]::Error.WriteLine("Could not restart the previous configuration: $($_.Exception.Message)") }
    exit 1
}
finally {
    if ($committed) {
        foreach ($change in $changes) { [IO.File]::Delete($change.Backup) }
    }
    if (-not $keepCandidate) { Remove-Item -LiteralPath $candidate -Force -ErrorAction SilentlyContinue }
    foreach ($temp in @((Join-Path $stageSettings 'configurator.txt'), (Join-Path $stageSettings 'ports.bat'))) {
        Remove-Item -LiteralPath $temp -Force -ErrorAction SilentlyContinue
    }
    if ([IO.Directory]::Exists($stageSettings)) { Remove-Item -LiteralPath $stageSettings -ErrorAction SilentlyContinue }
    if (-not $keepCandidate -and [IO.Directory]::Exists($work)) { Remove-Item -LiteralPath $work -ErrorAction SilentlyContinue }
    if ($hasLock) { $switchLock.ReleaseMutex() }
    $switchLock.Dispose()
}

if ($Action -eq 'InstallService' -and (Test-Path -LiteralPath (Join-Path $Root 'tools\tray\GoodbyeZapretTray.exe'))) {
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot 'RegisterTrayAutostart.ps1') -ProjectDir $Root
    if ($LASTEXITCODE -ne 0) { Write-Warning 'Configurator applied, but tray autostart setup failed.' }
}
exit 0
