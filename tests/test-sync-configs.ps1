# Smoke test for Sync-Configs: a fake engine checkout whose tools\basalt\ holds
# the launcher + bundled configs, with no <repo>\configs\ yet.
# Run: powershell -NoProfile -File tests\test-sync-configs.ps1
$ErrorActionPreference = 'Stop'
$LauncherRoot = Split-Path -Parent $PSScriptRoot
$Root = Join-Path $env:TEMP ("basalt-launcher-sync-test\" + [guid]::NewGuid().ToString('N'))
$Repo = Join-Path $Root 'repo'
$Installed = Join-Path $Repo 'tools\basalt'
$Bundled = Join-Path $Installed 'configs'
$failures = 0

function Assert($Ok, $Name) {
    if ($Ok) { Write-Host "PASS: $Name" } else { Write-Host "FAIL: $Name"; $script:failures++ }
}

function Get-SafeHash($Path) {
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return '' }
    return (Get-FileHash -LiteralPath $Path).Hash
}

function Write-Fixture($Path, $Model, $Context) {
    $cfg = [ordered]@{ version = 2; models = @([ordered]@{ model = "../models/$Model"; gpu = '0'; 'max-context' = $Context }); server = [ordered]@{ port = 8080 } }
    ($cfg | ConvertTo-Json -Depth 5) | Set-Content -LiteralPath $Path -Encoding UTF8
}

try {
    New-Item -ItemType Directory -Path $Bundled -Force | Out-Null
    New-Item -ItemType Directory -Path (Join-Path $Repo 'bin') -Force | Out-Null
    Copy-Item -LiteralPath (Join-Path $LauncherRoot 'basalt.ps1') -Destination (Join-Path $Installed 'basalt.ps1') -Force
    Write-Fixture (Join-Path $Bundled 'dual-muse-qwen4-400k.json') 'Muse-Glimmer-1.5-30B-NVFP4.basalt' 400000
    Write-Fixture (Join-Path $Bundled 'muse-gpu0-400k.json') 'Muse-Glimmer-1.5-30B-NVFP4.basalt' 400000

    $savedEnv = $env:BASALT_CONFIGS
    $env:BASALT_CONFIGS = $null
    function Invoke-List {
        $out = & powershell -NoProfile -File (Join-Path $Installed 'basalt.ps1') list 2>&1
        return @{ Code = $LASTEXITCODE; Text = ($out -join "`n") }
    }

    # 1+2: first run materialises configs and lists profiles
    $r = Invoke-List
    $destDual = Join-Path $Repo 'configs\dual-muse-qwen4-400k.json'
    $destSingle = Join-Path $Repo 'configs\muse-gpu0-400k.json'
    Assert ($r.Code -eq 0 -and (Test-Path -LiteralPath $destDual) -and (Test-Path -LiteralPath $destSingle)) 'first run materialises both configs'
    Assert ((Test-Path -LiteralPath $destDual) -and (Get-FileHash $destDual).Hash -eq (Get-FileHash (Join-Path $Bundled 'dual-muse-qwen4-400k.json')).Hash) 'materialised dual config is byte-identical'
    Assert ($r.Text -match 'muse' -and $r.Text -match '400k') 'list shows profiles after sync'

    # 3: second run rewrites nothing
    $before = @{ Hash = Get-SafeHash $destDual; Time = if (Test-Path -LiteralPath $destDual) { (Get-Item $destDual).LastWriteTimeUtc } else { [datetime]::MinValue } }
    Start-Sleep -Milliseconds 1100
    $r = Invoke-List
    Assert ((Test-Path -LiteralPath $destDual) -and $r.Code -eq 0 -and (Get-SafeHash $destDual) -eq $before.Hash -and (Get-Item $destDual).LastWriteTimeUtc -eq $before.Time) 'second run is a no-op'

    # 4: editing the source refreshes the destination
    Write-Fixture (Join-Path $Bundled 'dual-muse-qwen4-400k.json') 'Muse-Glimmer-1.5-30B-NVFP4.basalt' 300000
    $r = Invoke-List
    Assert ((Test-Path -LiteralPath $destDual) -and ((Get-Content -LiteralPath $destDual -Raw) -match '300000')) 'changed source config is re-synced'

    # 8: a newer same-name local edit is kept, not clobbered by the source
    Start-Sleep -Milliseconds 1100
    Write-Fixture $destDual 'Muse-Glimmer-1.5-30B-NVFP4.basalt' 250000
    $r = Invoke-List
    Assert ((Test-Path -LiteralPath $destDual) -and ((Get-Content -LiteralPath $destDual -Raw) -match '250000')) 'newer local edit survives sync'

    # 5: destination-only files survive (local experiment + runtime totals)
    New-Item -ItemType Directory -Path (Join-Path $Repo 'configs') -Force | Out-Null
    Write-Fixture (Join-Path $Repo 'configs\local-only.json') 'Local-1B-NVFP4.basalt' 8192
    Set-Content -LiteralPath (Join-Path $Repo 'configs\dual-muse-qwen4-400k.json.totals.json') -Value '{"requests": 1}' -Encoding UTF8
    $localHash = Get-SafeHash (Join-Path $Repo 'configs\local-only.json')
    $r = Invoke-List
    Assert ($localHash -ne '' -and (Test-Path -LiteralPath (Join-Path $Repo 'configs\local-only.json')) -and (Get-SafeHash (Join-Path $Repo 'configs\local-only.json')) -eq $localHash) 'local-only config survives sync'
    Assert (Test-Path -LiteralPath (Join-Path $Repo 'configs\dual-muse-qwen4-400k.json.totals.json')) 'runtime totals file survives sync'

    # 6: BASALT_CONFIGS overrides the bundled source
    $alt = Join-Path $Root 'alt'
    New-Item -ItemType Directory -Path $alt -Force | Out-Null
    Write-Fixture (Join-Path $alt 'alt-400k.json') 'Alt-1B-NVFP4.basalt' 400000
    $env:BASALT_CONFIGS = $alt
    $r = Invoke-List
    Assert ((Test-Path -LiteralPath (Join-Path $Repo 'configs\alt-400k.json')) -and $r.Text -match 'alt') 'BASALT_CONFIGS source wins'
    $env:BASALT_CONFIGS = $null

    # 7: no source at all still works from an existing <repo>\configs
    Remove-Item -LiteralPath $Bundled -Recurse -Force
    $r = Invoke-List
    Assert ($r.Code -eq 0 -and $r.Text -match 'muse') 'no source: falls back to existing configs'

    $env:BASALT_CONFIGS = $savedEnv
} finally {
    Remove-Item -LiteralPath $Root -Recurse -Force -ErrorAction SilentlyContinue
}
if ($failures -gt 0) { Write-Host "$failures assertion(s) failed"; exit 1 }
Write-Host 'All sync-config assertions passed'
exit 0
