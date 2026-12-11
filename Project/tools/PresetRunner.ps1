param(
    [Alias("PresetFile")]
    [string]$Preset,

    [string]$ProjectDir,

    [ValidateSet("Interactive", "Service")]
    [string]$Mode = "Interactive",

    [switch]$ServiceMode,

    [switch]$ValidateOnly,

    [switch]$ValidateAll,

    [switch]$PreserveExistingProcess,

    [switch]$NoTray,

    [switch]$LoadFunctions,

    [int]$ErrorDisplaySeconds = 10,

    [switch]$Quiet
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

if ($ServiceMode) {
    $Mode = "Service"
}

function Write-RunnerMessage {
    param(
        [string]$Message,
        [string]$Level = "INFO"
    )

    if ($Quiet -or $Mode -eq "Service") {
        return
    }

    $prefix = switch ($Level) {
        "OK" { "[OK]" }
        "WARN" { "[WARN]" }
        "ERROR" { "[ERROR]" }
        default { "[INFO]" }
    }

    Write-Host (" " + $prefix + " " + $Message)
}

function Get-DefaultProjectDir {
    return [System.IO.Path]::GetFullPath((Split-Path -Parent $PSScriptRoot))
}

function Convert-ToWindowsPath {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Value
    )

    return ($Value -replace '/', '\')
}

function Resolve-ExistingPath {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Path,

        [Parameter(Mandatory = $true)]
        [string]$BaseDir,

        [string]$Description = "Path",

        [switch]$AllowCurrentDirectoryFallback
    )

    $windowsPath = Convert-ToWindowsPath $Path
    if ([System.IO.Path]::IsPathRooted($windowsPath)) {
        $resolvedPath = [System.IO.Path]::GetFullPath($windowsPath)
    }
    else {
        $resolvedPath = [System.IO.Path]::GetFullPath((Join-Path $BaseDir $windowsPath))
    }

    if (-not (Test-Path -LiteralPath $resolvedPath)) {
        if ($AllowCurrentDirectoryFallback -and -not [System.IO.Path]::IsPathRooted($windowsPath)) {
            $currentDirectoryPath = [System.IO.Path]::GetFullPath($windowsPath)
            if (Test-Path -LiteralPath $currentDirectoryPath) {
                return $currentDirectoryPath
            }
        }

        throw "$Description not found: $resolvedPath"
    }

    return $resolvedPath
}

function Get-RunnerLogPath {
    param([string]$ProjectDir)

    $commonAppData = $env:ProgramData
    if ($Mode -eq "Service" -and -not [string]::IsNullOrWhiteSpace($commonAppData)) {
        $logDir = Join-Path $commonAppData "GoodbyeZapret\logs"
    }
    else {
        $appData = $env:APPDATA
        if (-not [string]::IsNullOrWhiteSpace($appData)) {
            $logDir = Join-Path $appData "GoodbyeZapret\logs"
        }
        else {
            $logDir = Join-Path $ProjectDir "tools"
        }
    }

    if (-not (Test-Path -LiteralPath $logDir)) {
        New-Item -ItemType Directory -Path $logDir -Force | Out-Null
    }

    return (Join-Path $logDir "preset-runner.log")
}

function Write-RunnerLog {
    param(
        [Parameter(Mandatory = $true)]
        [string]$ProjectDir,

        [Parameter(Mandatory = $true)]
        [string]$Message,

        [string]$Level = "INFO"
    )

    try {
        $stamp = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
        Add-Content -LiteralPath (Get-RunnerLogPath $ProjectDir) -Encoding UTF8 -Value "[$stamp][$Level] $Message" -ErrorAction Stop
    }
    catch {
        # Logging must never prevent the bypass process from starting.
    }
}

function ConvertTo-CommandLineArgument {
    param([Parameter(Mandatory = $true)][AllowEmptyString()][string]$Value)

    if ($Value -notmatch '[\s"]') {
        return $Value
    }

    $builder = New-Object System.Text.StringBuilder
    [void]$builder.Append('"')
    $backslashes = 0

    foreach ($char in $Value.ToCharArray()) {
        if ($char -eq '\') {
            $backslashes++
            continue
        }

        if ($char -eq '"') {
            [void]$builder.Append('\', ($backslashes * 2) + 1)
            [void]$builder.Append('"')
            $backslashes = 0
            continue
        }

        if ($backslashes -gt 0) {
            [void]$builder.Append('\', $backslashes)
            $backslashes = 0
        }
        [void]$builder.Append($char)
    }

    if ($backslashes -gt 0) {
        [void]$builder.Append('\', $backslashes * 2)
    }

    [void]$builder.Append('"')
    return $builder.ToString()
}

function Join-CommandLineArguments {
    param([string[]]$Arguments)

    return (($Arguments | ForEach-Object { ConvertTo-CommandLineArgument -Value $_ }) -join " ")
}

function Get-ProcessNameFromExe {
    param([Parameter(Mandatory = $true)][string]$ExeName)

    return [System.IO.Path]::GetFileNameWithoutExtension($ExeName)
}

function Format-ResolvedPath {
    param(
        [Parameter(Mandatory = $true)]
        [string]$AbsolutePath,

        [switch]$UseAtPrefix
    )

    $prefix = if ($UseAtPrefix) { "@" } else { "" }
    if ($UseAtPrefix) {
        return $prefix + $AbsolutePath
    }

    return $prefix + '"' + $AbsolutePath + '"'
}

function Resolve-PresetDependencyPath {
    param(
        [Parameter(Mandatory = $true)]
        [string]$RelativePath,

        [Parameter(Mandatory = $true)]
        [string]$BaseDir
    )

    $resolvedPath = Join-Path $BaseDir (Convert-ToWindowsPath $RelativePath)
    $resolvedPath = [System.IO.Path]::GetFullPath($resolvedPath)

    if (-not (Test-Path -LiteralPath $resolvedPath)) {
        throw "Preset dependency not found: $resolvedPath"
    }

    return $resolvedPath
}

function Resolve-PresetArgument {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Value,

        [Parameter(Mandatory = $true)]
        [string]$ProjectDir
    )

    $binDir = Join-Path $ProjectDir "bin"
    $listsDir = Join-Path $ProjectDir "lists"
    $fakeDir = Join-Path $binDir "fake"
    $luaDir = Join-Path $binDir "lua"
    $windivertFilterDir = Join-Path $binDir "windivert.filter"

    $resolvedValue = $Value
    $placeholderBases = @{
        PROJECT = $ProjectDir
        BIN = $binDir
        LISTS = $listsDir
        FAKE = $fakeDir
    }

    $resolvedValue = [System.Text.RegularExpressions.Regex]::Replace(
        $resolvedValue,
        '\{\{(?<token>PROJECT|BIN|LISTS|FAKE)\}\}(?<path>[^"\s]*)',
        {
            param($match)

            $token = $match.Groups["token"].Value.ToUpperInvariant()
            $relativePath = $match.Groups["path"].Value
            $baseDir = $placeholderBases[$token]

            if ([string]::IsNullOrWhiteSpace($relativePath)) {
                return ($baseDir.TrimEnd("\") + "\")
            }

            return Resolve-PresetDependencyPath -RelativePath $relativePath -BaseDir $baseDir
        }
    )

    $patternMap = @(
        @{
            Pattern = '(?i)@lua/(?<path>[^"\s]+)'
            BaseDir = $luaDir
            UseAtPrefix = $true
        },
        @{
            Pattern = '(?i)@windivert\.filter/(?<path>[^"\s]+)'
            BaseDir = $windivertFilterDir
            UseAtPrefix = $true
        },
        @{
            Pattern = '(?i)@bin/(?<path>[^"\s]+)'
            BaseDir = $fakeDir
            UseAtPrefix = $true
        },
        @{
            Pattern = '(?i)(?<![@A-Za-z0-9_.-])lists/(?<path>[^"\s]+)'
            BaseDir = $listsDir
            UseAtPrefix = $false
        }
    )

    foreach ($mapping in $patternMap) {
        $resolvedValue = [System.Text.RegularExpressions.Regex]::Replace(
            $resolvedValue,
            $mapping.Pattern,
            {
                param($match)

                $absolutePath = Resolve-PresetDependencyPath -RelativePath $match.Groups["path"].Value -BaseDir $mapping.BaseDir
                return Format-ResolvedPath -AbsolutePath $absolutePath -UseAtPrefix:$mapping.UseAtPrefix
            }
        )
    }

    $resolvedValue = [System.Text.RegularExpressions.Regex]::Replace(
        $resolvedValue,
        '@"(?<path>[^"]+)"',
        {
            param($match)

            return "@" + $match.Groups["path"].Value
        }
    )

    $resolvedValue = [System.Text.RegularExpressions.Regex]::Replace(
        $resolvedValue,
        '="(?<path>[A-Za-z]:\\[^"]+)"',
        {
            param($match)

            return "=" + $match.Groups["path"].Value
        }
    )

    return $resolvedValue
}

function Test-EmptyPortArgument {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Value
    )

    $trimmed = $Value.Trim()
    return $trimmed -match '^(?i)--(?:wf-(?:tcp|udp)(?:-(?:in|out))?|filter-(?:tcp|udp))=(?:""|''''|\s*)$'
}

function Resolve-Preset {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Preset,

        [Parameter(Mandatory = $true)]
        [string]$ProjectDir
    )

    $presetPath = Resolve-ExistingPath -Path $Preset -BaseDir $ProjectDir -Description "Preset" -AllowCurrentDirectoryFallback
    $binDir = Join-Path $ProjectDir "bin"
    $exeName = "winws2.exe"
    $arguments = New-Object System.Collections.Generic.List[string]

    foreach ($line in Get-Content -LiteralPath $presetPath -Encoding UTF8) {
        $trimmed = $line.Trim()
        if (-not $trimmed) {
            continue
        }

        if ($trimmed.StartsWith("#")) {
            if ($trimmed -match '^(?i)#\s*Engine\s*:\s*(.+?)\s*$') {
                $exeName = $matches[1].Trim()
            }
            continue
        }

        $resolvedArgument = Resolve-PresetArgument -Value $trimmed -ProjectDir $ProjectDir
        if ($resolvedArgument -match '@"[^"]+"') {
            throw "Invalid @file argument after path resolution: $resolvedArgument"
        }
        if ($resolvedArgument -match '="[A-Za-z]:\\[^"]+"') {
            throw "Invalid quoted file argument after path resolution: $resolvedArgument"
        }

        if (Test-EmptyPortArgument -Value $resolvedArgument) {
            continue
        }

        $arguments.Add($resolvedArgument)
    }

    if ($arguments.Count -eq 0) {
        throw "Preset is empty: $presetPath"
    }

    if ($exeName -notmatch '^[A-Za-z0-9_.-]+\.exe$') {
        throw "Unsupported engine name in preset: $exeName"
    }

    $enginePath = Resolve-ExistingPath -Path $exeName -BaseDir $binDir -Description "Engine"

    return [pscustomobject]@{
        PresetPath = $presetPath
        EngineName = $exeName
        EnginePath = $enginePath
        BinDir = $binDir
        Arguments = $arguments
    }
}

function Invoke-DnsFlush {
    param([string]$ProjectDir)

    try {
        ipconfig /flushdns | Out-Null
        Write-RunnerLog -ProjectDir $ProjectDir -Message "DNS cache flushed"
    }
    catch {
        Write-RunnerLog -ProjectDir $ProjectDir -Level "WARN" -Message ("Failed to flush DNS cache: " + $_.Exception.Message)
    }
}

function Stop-ProjectEngineProcesses {
    param([Parameter(Mandatory = $true)][string]$ProjectDir)

    if ($PreserveExistingProcess) {
        return
    }

    $binDir = [System.IO.Path]::GetFullPath((Join-Path $ProjectDir "bin")).TrimEnd('\') + '\'
    foreach ($processName in @("winws", "winws2")) {
        Get-Process -Name $processName -ErrorAction SilentlyContinue | ForEach-Object {
            $process = $_
            try {
                $processPath = [System.IO.Path]::GetFullPath($process.Path)
            }
            catch {
                Write-RunnerLog -ProjectDir $ProjectDir -Level "WARN" -Message "Could not identify $processName PID $($process.Id): $($_.Exception.Message)"
                return
            }
            if (-not $processPath.StartsWith($binDir, [System.StringComparison]::OrdinalIgnoreCase)) {
                return
            }
            if (-not $process.HasExited) {
                Write-RunnerLog -ProjectDir $ProjectDir -Message "Stopping project process $processName PID $($process.Id)"
                Stop-Process -InputObject $process -Force -ErrorAction Stop
                if (-not $process.WaitForExit(3000)) { throw "$processName PID $($process.Id) did not stop." }
            }
        }
    }
}

function Start-PresetProcess {
    param(
        [Parameter(Mandatory = $true)]
        [pscustomobject]$ResolvedPreset,

        [Parameter(Mandatory = $true)]
        [string]$ProjectDir
    )

    $runningService = Get-Service -Name GoodbyeZapret -ErrorAction SilentlyContinue
    if ($runningService -and $runningService.Status -ne 'Stopped') {
        throw "GoodbyeZapret service is active. Stop it or apply the configuration through the service menu."
    }
    Stop-ProjectEngineProcesses -ProjectDir $ProjectDir
    Invoke-DnsFlush -ProjectDir $ProjectDir

    Write-RunnerLog -ProjectDir $ProjectDir -Message ("Starting preset: " + $ResolvedPreset.PresetPath)
    Write-RunnerLog -ProjectDir $ProjectDir -Message ("Engine: " + $ResolvedPreset.EnginePath)
    Write-RunnerLog -ProjectDir $ProjectDir -Message ("Mode: " + $Mode)

    $engineArguments = Join-CommandLineArguments -Arguments ([string[]]$ResolvedPreset.Arguments)
    $logDir = Split-Path -Parent (Get-RunnerLogPath $ProjectDir)
    $process = Start-Process -FilePath $ResolvedPreset.EnginePath -ArgumentList $engineArguments `
        -WorkingDirectory $ResolvedPreset.BinDir -WindowStyle Hidden -PassThru `
        -RedirectStandardOutput (Join-Path $logDir "engine.log") `
        -RedirectStandardError (Join-Path $logDir "engine-error.log")
    if ($null -eq $process) {
        throw "Failed to start engine process."
    }
    if ($process.WaitForExit(1500)) {
        $message = "Engine exited during startup with code $($process.ExitCode)."
        Write-RunnerLog -ProjectDir $ProjectDir -Level "ERROR" -Message $message
        throw $message
    }

    $enginePid = $process.Id

    Write-RunnerLog -ProjectDir $ProjectDir -Message ("Engine started with PID " + $enginePid)

    if (-not $NoTray) {
        $trayPath = Join-Path $ProjectDir "tools\tray\GoodbyeZapretTray.exe"
        if (Test-Path -LiteralPath $trayPath) {
            $trayRunning = Get-Process -Name "GoodbyeZapretTray" -ErrorAction SilentlyContinue
            if (-not $trayRunning) {
                try { Start-Process -FilePath $trayPath -WindowStyle Hidden }
                catch { Write-RunnerLog -ProjectDir $ProjectDir -Level "WARN" -Message $_.Exception.Message }
            }
        }
    }

    Write-RunnerMessage -Level "OK" -Message ("Started " + $ResolvedPreset.EngineName + " with PID " + $enginePid)
    return $process
}

function Get-ProjectEngineSnapshot {
    param([string]$ProjectDir, [uint32]$ServicePid)
    $bin = Join-Path $ProjectDir 'bin'
    Get-CimInstance Win32_Process -Filter "Name='winws.exe' OR Name='winws2.exe'" |
        Where-Object {
            $_.ExecutablePath -and (Split-Path -Parent $_.ExecutablePath) -ieq $bin -and
            (-not $ServicePid -or $_.ParentProcessId -ne $ServicePid)
        }
}

function Restore-ProjectEngineSnapshot {
    param([object[]]$Snapshot, [string]$ProjectDir)
    foreach ($old in $Snapshot) {
        if (Get-Process -Id $old.ProcessId -ErrorAction SilentlyContinue) { continue }
        $arguments = [regex]::Replace($old.CommandLine, '^\s*(?:"[^"]+"|\S+)\s*', '')
        Start-Process -FilePath $old.ExecutablePath -ArgumentList $arguments `
            -WorkingDirectory (Join-Path $ProjectDir 'bin') -WindowStyle Hidden
    }
}

function Test-PresetEngineArguments {
    param(
        [pscustomobject]$ResolvedPreset,
        [switch]$InheritConsole
    )

    if ($ResolvedPreset.EngineName -ine "winws2.exe") { return }
    $info = New-Object System.Diagnostics.ProcessStartInfo
    $info.FileName = $ResolvedPreset.EnginePath
    $info.Arguments = Join-CommandLineArguments -Arguments ([string[]](@("--dry-run") + @($ResolvedPreset.Arguments)))
    $info.WorkingDirectory = $ResolvedPreset.BinDir
    $info.UseShellExecute = $false
    $info.CreateNoWindow = -not $InheritConsole
    $info.RedirectStandardOutput = $true
    $info.RedirectStandardError = $true
    $info.EnvironmentVariables["__COMPAT_LAYER"] = "RunAsInvoker"
    $process = [System.Diagnostics.Process]::Start($info)
    try {
        $stdout = $process.StandardOutput.ReadToEndAsync()
        $stderr = $process.StandardError.ReadToEndAsync()
        if (-not $process.WaitForExit(15000)) {
            $process.Kill()
            throw "winws2 --dry-run timed out."
        }
        if ($process.ExitCode -ne 0) {
            $exitCode = $process.ExitCode
            $message = "winws2 --dry-run failed ($exitCode): $($stderr.Result.Trim()) $($stdout.Result.Trim())"
            $failure = [InvalidOperationException]::new($message)
            $failure.Data['WinwsExitCode'] = $exitCode
            throw $failure
        }
    }
    finally { $process.Dispose() }
}

function Start-PresetServiceHost {
    param(
        [Parameter(Mandatory = $true)]
        [pscustomobject]$ResolvedPreset,

        [Parameter(Mandatory = $true)]
        [string]$ProjectDir
    )

    Add-Type -ReferencedAssemblies "System.ServiceProcess" -TypeDefinition @"
using System;
using System.Diagnostics;
using System.IO;
using System.ServiceProcess;
using System.Threading;

public sealed class GoodbyeZapretPresetService : ServiceBase
{
    public static string EnginePath;
    public static string EngineArguments;
    public static string WorkingDirectory;
    public static string LogPath;

    private static Process engineProcess;
    private static bool stopping;

    public GoodbyeZapretPresetService()
    {
        ServiceName = "GoodbyeZapret";
        CanStop = true;
        CanShutdown = true;
        AutoLog = false;
    }

    protected override void OnStart(string[] args)
    {
        RequestAdditionalTime(15000);
        Log("Service start requested");
        stopping = false;

        FlushDns();
        StartEngineProcess();
    }

    protected override void OnStop()
    {
        RequestAdditionalTime(10000);
        stopping = true;
        Log("Service stop requested");
        StopEngineProcess();
    }

    protected override void OnShutdown()
    {
        stopping = true;
        Log("System shutdown requested");
        StopEngineProcess();
        base.OnShutdown();
    }

    private static void StartEngineProcess()
    {
        var startInfo = new ProcessStartInfo();
        startInfo.FileName = EnginePath;
        startInfo.Arguments = EngineArguments;
        startInfo.WorkingDirectory = WorkingDirectory;
        startInfo.UseShellExecute = false;
        startInfo.CreateNoWindow = true;

        engineProcess = Process.Start(startInfo);
        if (engineProcess == null)
        {
            throw new InvalidOperationException("Failed to start engine process.");
        }

        Thread.Sleep(700);
        if (engineProcess.HasExited)
        {
            var code = engineProcess.ExitCode;
            Log("Engine exited during startup with code " + code);
            throw new InvalidOperationException("Engine exited during startup with code " + code + ".");
        }

        Log("Engine started with PID " + engineProcess.Id);

        var monitorThread = new Thread(MonitorEngineProcess);
        monitorThread.IsBackground = true;
        monitorThread.Start();
    }

    private static void MonitorEngineProcess()
    {
        try
        {
            engineProcess.WaitForExit();
            var code = engineProcess.ExitCode;
            Log("Engine exited with code " + code);
            if (!stopping)
            {
                Environment.Exit(code);
            }
        }
        catch (Exception ex)
        {
            Log("Engine monitor failed: " + ex.Message);
            if (!stopping)
            {
                Environment.Exit(1);
            }
        }
    }

    private static void StopEngineProcess()
    {
        try
        {
            if (engineProcess != null && !engineProcess.HasExited)
            {
                Log("Stopping engine PID " + engineProcess.Id);
                engineProcess.Kill();
                engineProcess.WaitForExit(5000);
            }
        }
        catch (Exception ex)
        {
            Log("Failed to stop engine: " + ex.Message);
        }
    }

    private static void FlushDns()
    {
        try
        {
            var startInfo = new ProcessStartInfo();
            startInfo.FileName = "ipconfig.exe";
            startInfo.Arguments = "/flushdns";
            startInfo.UseShellExecute = false;
            startInfo.CreateNoWindow = true;
            using (var process = Process.Start(startInfo))
            {
                if (process != null)
                {
                    process.WaitForExit(5000);
                }
            }
            Log("DNS cache flushed");
        }
        catch (Exception ex)
        {
            Log("Failed to flush DNS cache: " + ex.Message);
        }
    }

    private static void Log(string message)
    {
        try
        {
            var directory = Path.GetDirectoryName(LogPath);
            if (!String.IsNullOrEmpty(directory))
            {
                Directory.CreateDirectory(directory);
            }
            File.AppendAllText(LogPath, "[" + DateTime.Now.ToString("yyyy-MM-dd HH:mm:ss") + "][INFO] " + message + Environment.NewLine);
        }
        catch
        {
        }
    }
}
"@

    [GoodbyeZapretPresetService]::EnginePath = $ResolvedPreset.EnginePath
    [GoodbyeZapretPresetService]::EngineArguments = Join-CommandLineArguments -Arguments ([string[]]$ResolvedPreset.Arguments)
    [GoodbyeZapretPresetService]::WorkingDirectory = $ResolvedPreset.BinDir
    [GoodbyeZapretPresetService]::LogPath = Get-RunnerLogPath -ProjectDir $ProjectDir

    Write-RunnerLog -ProjectDir $ProjectDir -Message ("Service host initialized for preset: " + $ResolvedPreset.PresetPath)
    Write-RunnerLog -ProjectDir $ProjectDir -Message ("Engine: " + $ResolvedPreset.EnginePath)

    [System.ServiceProcess.ServiceBase]::Run((New-Object GoodbyeZapretPresetService))
}

function Invoke-ValidateAll {
    param([string]$ProjectDir)

    $configRoots = @(
        Join-Path $ProjectDir "configs\preset"
        Join-Path $ProjectDir "configs\Preset"
        Join-Path $ProjectDir "configs\custom"
        Join-Path $ProjectDir "configs\Custom"
    ) | Select-Object -Unique

    $presetFiles = New-Object System.Collections.Generic.List[System.IO.FileInfo]
    foreach ($root in $configRoots) {
        if (Test-Path -LiteralPath $root -PathType Container) {
            Get-ChildItem -LiteralPath $root -Filter "*.txt" -File -Recurse -ErrorAction SilentlyContinue |
                ForEach-Object { $presetFiles.Add($_) }
        }
    }

    $seen = @{}
    $uniquePresetFiles = foreach ($file in $presetFiles) {
        $key = $file.FullName.ToLowerInvariant()
        if (-not $seen.ContainsKey($key)) {
            $seen[$key] = $true
            $file
        }
    }

    if (-not $uniquePresetFiles) {
        Write-RunnerMessage -Level "WARN" -Message "No text presets found."
        return 1
    }

    $failed = 0
    foreach ($file in $uniquePresetFiles | Sort-Object FullName) {
        try {
            $resolved = Resolve-Preset -Preset $file.FullName -ProjectDir $ProjectDir
            Test-PresetEngineArguments $resolved
            Write-Host ("OK     " + $file.FullName.Substring($ProjectDir.Length).TrimStart("\"))
        }
        catch {
            $failed++
            Write-Host ("FAIL   " + $file.FullName.Substring($ProjectDir.Length).TrimStart("\") + ": " + $_.Exception.Message)
        }
    }

    if ($failed -gt 0) {
        return 1
    }

    return 0
}

if ($LoadFunctions) { return }

try {
    if (-not $ProjectDir) {
        $ProjectDir = Get-DefaultProjectDir
    }
    else {
        $ProjectDir = [System.IO.Path]::GetFullPath($ProjectDir)
    }

    if (-not (Test-Path -LiteralPath $ProjectDir -PathType Container)) {
        throw "Project directory not found: $ProjectDir"
    }

    if ($ValidateAll) {
        exit (Invoke-ValidateAll -ProjectDir $ProjectDir)
    }

    if ([string]::IsNullOrWhiteSpace($Preset)) {
        throw "Preset file is not specified."
    }

    $resolvedPreset = Resolve-Preset -Preset $Preset -ProjectDir $ProjectDir
    Test-PresetEngineArguments $resolvedPreset

    if ($ValidateOnly) {
        Write-RunnerMessage -Level "OK" -Message ("Preset is valid: " + $resolvedPreset.PresetPath)
        Write-RunnerLog -ProjectDir $ProjectDir -Message ("Validated preset: " + $resolvedPreset.PresetPath)
        exit 0
    }

    if ($Mode -eq "Service") {
        Start-PresetServiceHost -ResolvedPreset $resolvedPreset -ProjectDir $ProjectDir
    }
    else {
        $previousEngines = @(Get-ProjectEngineSnapshot -ProjectDir $ProjectDir)
        try {
            $null = Start-PresetProcess -ResolvedPreset $resolvedPreset -ProjectDir $ProjectDir
        }
        catch {
            Restore-ProjectEngineSnapshot -Snapshot $previousEngines -ProjectDir $ProjectDir
            throw
        }
    }
    exit 0
}
catch {
    $message = $_.Exception.Message
    if ($ProjectDir -and (Test-Path -LiteralPath $ProjectDir -PathType Container)) {
        Write-RunnerLog -ProjectDir $ProjectDir -Level "ERROR" -Message $message
    }
    Write-RunnerMessage -Level "ERROR" -Message $message
    if ($Mode -eq "Interactive" -and -not $Quiet -and $ErrorDisplaySeconds -gt 0) {
        Start-Sleep -Seconds $ErrorDisplaySeconds
    }
    exit 1
}
