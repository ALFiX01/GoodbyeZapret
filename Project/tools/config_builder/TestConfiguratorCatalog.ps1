param([string]$Root = (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)))

$ErrorActionPreference = 'Stop'
$Root = [IO.Path]::GetFullPath($Root)
. (Join-Path $Root 'tools\PresetRunner.ps1') -LoadFunctions -ProjectDir $Root

$catalog = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'strategiesZ2.json') -Raw | ConvertFrom-Json
$builder = Join-Path $PSScriptRoot 'builder.exe'
$options = [ordered]@{
    YouTube='youtube'; YouTubeGoogleVideo='youtubegooglevideo'; YouTubeQuic='youtubequic'; Twitch='twitch'
    Discord='discord'; DiscordMedia='discordmedia'; DiscordQuic='discordquic'; DiscordUpdate='discordupdate'
    STUN='stun'; Hostlists='blacklist'; CDN='cdn'; CloudflareCDNTCP='cloudflarecdntcp'
    AmazonTCP='amazontcp'; AmazonUDP='amazonudp'; Custom='custom'
}
$file = Join-Path ([IO.Path]::GetTempPath()) ('gz-catalog-' + [guid]::NewGuid().ToString() + '.txt')
$failures = [Collections.Generic.List[string]]::new()
$checked = 0

function Test-Selection([string[]]$selection) {
    & $builder @selection --no-save --no-overlap-report --output $file
    if ($LASTEXITCODE -ne 0) { throw "Builder exit code $LASTEXITCODE" }
    $resolved = Resolve-Preset $file $Root
    $dllInitFailed = [int]0xC0000142
    $maxAttempts = 3
    for ($attempt = 1; $attempt -le $maxAttempts; $attempt++) {
        try {
            # Share the CI console across dry runs instead of starting each process without it.
            Test-PresetEngineArguments $resolved -InheritConsole
            return
        }
        catch {
            if ($_.Exception.Data['WinwsExitCode'] -ne $dllInitFailed -or $attempt -eq $maxAttempts) {
                throw
            }
            Write-Warning "winws2 DLL initialization failed (0xC0000142) for $($selection -join ' '). Retrying after $attempt second(s)."
            Start-Sleep -Seconds $attempt
        }
    }
}

try {
    foreach ($service in $options.Keys) {
        Write-Host "[CHECK] $service"
        foreach ($strategy in $catalog.services.$service.PSObject.Properties) {
            $id = $strategy.Name
            $checked++
            try { Test-Selection @("--$($options[$service])=$id") }
            catch { $failures.Add("$service/$id - $($_.Exception.Message)") }
        }
    }
    $current = @{
        youtube=52; youtubegooglevideo=14; youtubequic=20; discord=42; discordmedia=20; discordupdate=47
        twitch=16; blacklist=29; stun=37; amazonudp=11; custom=27
    }
    $mixed = @{youtube=51; youtubegooglevideo=52; discord=42; discordupdate=47; blacklist=29; amazonudp=11; custom=28}
    foreach ($combination in $current, $mixed) {
        $selection = @(foreach ($key in $combination.Keys) { "--$key=$($combination[$key])" })
        $checked++
        try { Test-Selection $selection }
        catch { $failures.Add("$($selection -join ' ') - $($_.Exception.Message)") }
    }
}
finally { Remove-Item -LiteralPath $file -ErrorAction SilentlyContinue }

if ($failures.Count) {
    $failures | ForEach-Object { Write-Host "[FAIL] $_" }
    throw "$($failures.Count) of $checked configurator presets failed validation."
}
Write-Host "[OK] $checked configurator presets passed winws2 --dry-run."
