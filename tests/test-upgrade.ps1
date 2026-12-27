# Smoke test for `basalt upgrade`: report-only checks against local bare
# "remotes" (no network). Fixture: an engine checkout (branch ampere-sm86,
# remote dunkman) with the launcher installed in tools\basalt, and a sibling
# basalt-launcher repo (branch main, remote origin).
# Run: powershell -NoProfile -File tests\test-upgrade.ps1
$ErrorActionPreference = 'Stop'
$LauncherRoot = Split-Path -Parent $PSScriptRoot
$Root = Join-Path $env:TEMP ("basalt-launcher-upgrade-test\" + [guid]::NewGuid().ToString('N'))
$failures = 0

function Assert($Ok, $Name) {
    if ($Ok) { Write-Host "PASS: $Name" } else { Write-Host "FAIL: $Name"; $script:failures++ }
}

function GitOut($Repo, [string[]]$Args) {
    $out = & git -C $Repo @Args 2>&1
    return ($out | ForEach-Object { [string]$_ }) -join "`n"
}

function New-GitRepo($Path, $Branch) {
    New-Item -ItemType Directory -Path $Path -Force | Out-Null
    & git init -q $Path
    & git -C $Path symbolic-ref HEAD "refs/heads/$Branch"
    & git -C $Path config user.email 'test@example.com'
    & git -C $Path config user.name 'Upgrade Test'
    Set-Content -LiteralPath (Join-Path $Path 'README.md') -Value "fixture $Branch" -Encoding UTF8
    & git -C $Path add README.md
    & git -C $Path commit -q -m 'initial commit'
}

function Push-SecondCommit($Bare, $Branch, $Message) {
    $clone = Join-Path $env:TEMP ("basalt-upgrade-push-" + [guid]::NewGuid().ToString('N'))
    & git clone -q -b $Branch $Bare $clone
    Set-Content -LiteralPath (Join-Path $clone 'extra.txt') -Value $Message -Encoding UTF8
    & git -C $clone add extra.txt
    & git -C $clone commit -q -m $Message
    & git -C $clone push -q origin $Branch
    Remove-Item -LiteralPath $clone -Recurse -Force -ErrorAction SilentlyContinue
}

try {
    $engine = Join-Path $Root 'repo'
    $launcher = Join-Path $Root 'basalt-launcher'
    $originBare = Join-Path $Root 'origin.git'
    $dunkmanBare = Join-Path $Root 'dunkman.git'
    $installed = Join-Path $engine 'tools\basalt'

    & git init -q --bare $originBare
    & git init -q --bare $dunkmanBare

    New-GitRepo $launcher 'main'
    & git -C $launcher remote add origin $originBare
    & git -C $launcher push -q -u origin main

    New-GitRepo $engine 'ampere-sm86'
    & git -C $engine remote add dunkman $dunkmanBare
    & git -C $engine push -q -u dunkman ampere-sm86

    New-Item -ItemType Directory -Path $installed -Force | Out-Null
    Copy-Item -LiteralPath (Join-Path $LauncherRoot 'basalt.ps1') -Destination (Join-Path $installed 'basalt.ps1') -Force

    Push-SecondCommit $originBare 'main' 'launcher: new remote commit'
    Push-SecondCommit $dunkmanBare 'ampere-sm86' 'engine: new remote commit'

    $savedEnv = $env:BASALT_CONFIGS
    $env:BASALT_CONFIGS = $null
    function Invoke-Upgrade([string[]]$ExtraArgs) {
        # The child may exit non-zero; keep its stderr from terminating this
        # harness (EAP=Stop turns native stderr into a fatal error).
        $prev = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        try { $out = & powershell -NoProfile -File (Join-Path $installed 'basalt.ps1') upgrade @ExtraArgs 2>&1 } finally { $ErrorActionPreference = $prev }
        return @{ Code = $LASTEXITCODE; Text = ($out -join "`n") }
    }

    # 1: check-only reports both repos, applies nothing
    $headL = (& git -C $launcher rev-parse HEAD).Trim()
    $headE = (& git -C $engine rev-parse HEAD).Trim()
    $r = Invoke-Upgrade @('--check-only')
    Assert ($r.Code -eq 0) 'check-only exits 0'
    Assert ($r.Text -match 'behind 1' -and $r.Text -match 'launcher: new remote commit' -and $r.Text -match 'engine: new remote commit') 'check-only summarizes both repos'
    Assert ((& git -C $launcher rev-parse HEAD).Trim() -eq $headL -and (& git -C $engine rev-parse HEAD).Trim() -eq $headE) 'check-only applies nothing'

    # 2: no upstream is reported, engine still checked
    & git -C $launcher branch --unset-upstream main 2>$null
    $r = Invoke-Upgrade @('--check-only')
    Assert ($r.Code -eq 0 -and $r.Text -match 'no upstream' -and $r.Text -match 'engine: new remote commit') 'no upstream reported, engine still checked'
    & git -C $launcher branch --set-upstream-to=origin/main main 2>$null

    # 3: fetch failure warns, other repo still reported
    & git -C $launcher remote set-url origin (Join-Path $Root 'missing.git')
    $r = Invoke-Upgrade @('--check-only')
    Assert ($r.Code -eq 0 -and $r.Text -match 'fetch' -and $r.Text -match 'engine: new remote commit') 'fetch failure warns, engine still checked'
    & git -C $launcher remote set-url origin $originBare

    # 4: git missing from PATH exits 2 cleanly (launch via -File: exit codes
    # do not propagate through -Command "& ...")
    $emptyDir = Join-Path $Root 'empty-path'
    New-Item -ItemType Directory -Path $emptyDir -Force | Out-Null
    $psExe = (Get-Command powershell).Source
    $savedPath = $env:Path
    try {
        $env:Path = $emptyDir
        $prev = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        try { $out = & $psExe -NoProfile -File (Join-Path $installed 'basalt.ps1') upgrade --check-only 2>&1 } finally { $ErrorActionPreference = $prev }
    } finally { $env:Path = $savedPath }
    Assert ($LASTEXITCODE -eq 2 -and ($out -join "`n") -match 'git') 'git missing exits 2 with a git message'

    # --- Task 2: launcher apply (ff + drift reinstall) ---
    # Baseline: both repos up to date, basalt.ps1 tracked in the launcher repo.
    & git -C $launcher merge --ff-only -q origin/main
    & git -C $engine merge --ff-only -q dunkman/ampere-sm86
    Copy-Item -LiteralPath (Join-Path $LauncherRoot 'basalt.ps1') -Destination (Join-Path $launcher 'basalt.ps1') -Force
    & git -C $launcher add basalt.ps1
    & git -C $launcher commit -q -m 'track basalt.ps1'
    & git -C $launcher push -q origin main

    function Invoke-UpgradeInteractive([string[]]$Answers) {
        $prev = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        try { $out = $Answers | & powershell -NoProfile -File (Join-Path $installed 'basalt.ps1') upgrade 2>&1 } finally { $ErrorActionPreference = $prev }
        return @{ Code = $LASTEXITCODE; Text = ($out -join "`n") }
    }

    # 5: drift is detected and reinstalled on yes
    Add-Content -LiteralPath (Join-Path $launcher 'basalt.ps1') -Value '# fixture marker'
    $r = Invoke-UpgradeInteractive @('y')
    Assert ($r.Code -eq 0 -and (Get-FileHash (Join-Path $launcher 'basalt.ps1')).Hash -eq (Get-FileHash (Join-Path $installed 'basalt.ps1')).Hash) 'drift reinstalls on yes'
    # Commit the marker so later tests start from a clean, up-to-date repo.
    & git -C $launcher add basalt.ps1
    & git -C $launcher commit -q -m 'fixture marker'
    & git -C $launcher push -q origin main

    # 6: no drift -> no reinstall prompt, nothing changes
    $before = (Get-FileHash (Join-Path $installed 'basalt.ps1')).Hash
    $r = Invoke-UpgradeInteractive @()
    Assert ($r.Code -eq 0 -and (Get-FileHash (Join-Path $installed 'basalt.ps1')).Hash -eq $before -and $r.Text -notmatch 'Reinstall') 'no drift: no reinstall prompt'

    # 7: behind + clean -> ff + reinstall on yes
    Push-SecondCommit $originBare 'main' 'launcher: third remote commit'
    $r = Invoke-UpgradeInteractive @('y')
    Assert ($r.Code -eq 0 -and (& git -C $launcher rev-parse HEAD).Trim() -eq (& git -C $launcher rev-parse origin/main).Trim()) 'behind + clean fast-forwards on yes'
    Assert ((Get-FileHash (Join-Path $launcher 'basalt.ps1')).Hash -eq (Get-FileHash (Join-Path $installed 'basalt.ps1')).Hash) 'ff reinstalls the installed script'

    # 8: behind + dirty -> cancel keeps HEAD, drift still offered
    Push-SecondCommit $originBare 'main' 'launcher: fourth remote commit'
    Add-Content -LiteralPath (Join-Path $launcher 'README.md') -Value 'dirty edit'
    Add-Content -LiteralPath (Join-Path $launcher 'basalt.ps1') -Value '# fixture marker 2'
    $headBefore = (& git -C $launcher rev-parse HEAD).Trim()
    $r = Invoke-UpgradeInteractive @('c', 'y')
    Assert ((& git -C $launcher rev-parse HEAD).Trim() -eq $headBefore) 'behind + dirty: cancel keeps HEAD'
    Assert ((Get-FileHash (Join-Path $launcher 'basalt.ps1')).Hash -eq (Get-FileHash (Join-Path $installed 'basalt.ps1')).Hash) 'behind + dirty: cancel still reinstalls on drift'

    # 9: running from the repo itself does not crash
    $null = powershell -NoProfile -File (Join-Path $launcher 'basalt.ps1') upgrade --check-only 2>&1
    Assert ($LASTEXITCODE -eq 0) 'run from the repo itself exits 0'

    # --- Task 3: engine apply (ff + rebuild hint) ---
    # Clean baseline for the engine tests: discard Task 2's dirty edits.
    & git -C $launcher checkout -- README.md basalt.ps1
    Copy-Item -LiteralPath (Join-Path $launcher 'basalt.ps1') -Destination (Join-Path $installed 'basalt.ps1') -Force
    & git -C $launcher merge --ff-only -q origin/main

    function Push-EngineCommit($Bare, $Branch, $RelativePath, $Message) {
        $clone = Join-Path $env:TEMP ("basalt-upgrade-eng-" + [guid]::NewGuid().ToString('N'))
        & git clone -q -b $Branch $Bare $clone
        $dest = Join-Path $clone $RelativePath
        $parent = Split-Path -Parent $dest
        if ($parent -and -not (Test-Path -LiteralPath $parent -PathType Container)) { New-Item -ItemType Directory -Path $parent -Force | Out-Null }
        Set-Content -LiteralPath $dest -Value $Message -Encoding UTF8
        & git -C $clone add $RelativePath
        & git -C $clone commit -q -m $Message
        & git -C $clone push -q origin $Branch
        Remove-Item -LiteralPath $clone -Recurse -Force -ErrorAction SilentlyContinue
    }

    # 10: src/ change -> check-only prints the build block, applies nothing
    Push-EngineCommit $dunkmanBare 'ampere-sm86' 'src/foo.cpp' 'engine: kernel tweak'
    $headE = (& git -C $engine rev-parse HEAD).Trim()
    $r = Invoke-Upgrade @('--check-only')
    Assert ($r.Code -eq 0 -and $r.Text -match 'rebuild' -and $r.Text -match 'cmake -S \. -B build' -and $r.Text -match 'cmake --build build -j\d+') 'engine src change: check-only prints rebuild block'
    Assert ((& git -C $engine rev-parse HEAD).Trim() -eq $headE) 'engine check-only applies nothing'
    $threads = [Environment]::ProcessorCount
    $jobs = [Math]::Max(1, [Math]::Min($threads - 2, [Math]::Floor($threads * 0.75)))
    Assert ($r.Text -match "cmake --build build -j$jobs") "build -j follows the thread-count formula ($jobs of $threads)"

    # 11: piped y fast-forwards the engine
    $r = Invoke-UpgradeInteractive @('y')
    Assert ($r.Code -eq 0 -and (& git -C $engine rev-parse HEAD).Trim() -eq (& git -C $engine rev-parse dunkman/ampere-sm86).Trim()) 'engine behind + clean fast-forwards on yes'

    # 12: serve/-only change -> restart hint, no build block
    Push-EngineCommit $dunkmanBare 'ampere-sm86' 'serve/api.py' 'engine: python tweak'
    $r = Invoke-Upgrade @('--check-only')
    Assert ($r.Text -match 'restart' -and $r.Text -notmatch 'cmake --build') 'serve-only change: restart hint, no build block'
    & git -C $engine merge --ff-only -q dunkman/ampere-sm86

    # 13: docs-only change -> no rebuild, no restart
    Push-EngineCommit $dunkmanBare 'ampere-sm86' 'docs/note.md' 'engine: docs tweak'
    $r = Invoke-Upgrade @('--check-only')
    Assert ($r.Text -match 'no rebuild' -and $r.Text -notmatch 'cmake --build') 'docs-only change: no rebuild or restart'
    & git -C $engine merge --ff-only -q dunkman/ampere-sm86

    # 14: no CMakeCache -> default configure flags
    Push-EngineCommit $dunkmanBare 'ampere-sm86' 'src/bar.cpp' 'engine: another kernel tweak'
    $r = Invoke-Upgrade @('--check-only')
    Assert ($r.Text -match '-DCMAKE_BUILD_TYPE=Release' -and $r.Text -match '-DCMAKE_CUDA_ARCHITECTURES=86' -and $r.Text -match '-DBASALT_MODELS=all') 'no CMakeCache: default configure flags'
    & git -C $engine merge --ff-only -q dunkman/ampere-sm86

    # 15: CMakeCache present -> its flags are used in the build block
    $buildDir = Join-Path $engine 'build'
    New-Item -ItemType Directory -Path $buildDir -Force | Out-Null
    @('CMAKE_BUILD_TYPE:STRING=Release', 'CMAKE_CUDA_ARCHITECTURES:UNINITIALIZED=86', 'BASALT_MODELS:STRING=museglimmer;qwen4exp;mistral5') | Set-Content -LiteralPath (Join-Path $buildDir 'CMakeCache.txt') -Encoding UTF8
    Push-EngineCommit $dunkmanBare 'ampere-sm86' 'src/baz.cpp' 'engine: third kernel tweak'
    $r = Invoke-Upgrade @('--check-only')
    Assert ($r.Text -match [regex]::Escape('-DBASALT_MODELS=museglimmer;qwen4exp;mistral5') -and $r.Text -match '-DCMAKE_CUDA_ARCHITECTURES=86') 'CMakeCache flags are used in the build block'
    Remove-Item -LiteralPath $buildDir -Recurse -Force

    # --- Dirty worktree: stash / force / cancel ---
    # 16: dirty + stash -> ff happens, change parked in the stash
    Push-EngineCommit $dunkmanBare 'ampere-sm86' 'src/dirty1.cpp' 'engine: dirty stash commit'
    Add-Content -LiteralPath (Join-Path $engine 'README.md') -Value 'local dirty edit'
    $r = Invoke-UpgradeInteractive @('s', 'y')
    Assert ($r.Code -eq 0 -and (& git -C $engine rev-parse HEAD).Trim() -eq (& git -C $engine rev-parse dunkman/ampere-sm86).Trim()) 'dirty + stash fast-forwards'
    Assert ((Get-Content -LiteralPath (Join-Path $engine 'README.md') -Raw) -notmatch 'local dirty edit') 'dirty + stash leaves a clean tree'
    Assert ((& git -C $engine stash list).Trim() -ne '') 'dirty + stash parks the change in the stash'
    & git -C $engine stash clear

    # 17: dirty + force + explicit yes -> ff happens, change discarded, files listed
    Push-EngineCommit $dunkmanBare 'ampere-sm86' 'src/dirty2.cpp' 'engine: dirty force commit'
    Add-Content -LiteralPath (Join-Path $engine 'README.md') -Value 'local dirty edit 2'
    $r = Invoke-UpgradeInteractive @('f', 'y', 'y')
    Assert ($r.Code -eq 0 -and (& git -C $engine rev-parse HEAD).Trim() -eq (& git -C $engine rev-parse dunkman/ampere-sm86).Trim()) 'dirty + force fast-forwards'
    Assert ((Get-Content -LiteralPath (Join-Path $engine 'README.md') -Raw) -notmatch 'local dirty edit 2') 'dirty + force discards the local change'
    Assert ($r.Text -match 'README.md' -and $r.Text -match 'PERMANENTLY') 'force confirmation lists the files at risk'

    # 18: dirty + force + decline the second confirmation -> no ff, change kept
    Push-EngineCommit $dunkmanBare 'ampere-sm86' 'src/dirty3.cpp' 'engine: dirty decline commit'
    Add-Content -LiteralPath (Join-Path $engine 'README.md') -Value 'local dirty edit 3'
    $headBefore = (& git -C $engine rev-parse HEAD).Trim()
    $r = Invoke-UpgradeInteractive @('f', 'n')
    Assert ((& git -C $engine rev-parse HEAD).Trim() -eq $headBefore) 'dirty + declined force keeps HEAD'
    Assert ((Get-Content -LiteralPath (Join-Path $engine 'README.md') -Raw) -match 'local dirty edit 3') 'dirty + declined force keeps the change'
    & git -C $engine checkout -- README.md
    & git -C $engine merge --ff-only -q dunkman/ampere-sm86

    # --- Task 4: end-to-end (both behind, installed drifted) ---
    Push-SecondCommit $originBare 'main' 'launcher: e2e remote commit'
    Push-EngineCommit $dunkmanBare 'ampere-sm86' 'docs/e2e.md' 'engine: e2e docs commit'
    Add-Content -LiteralPath (Join-Path $installed 'basalt.ps1') -Value '# stale installed copy'
    $headL = (& git -C $launcher rev-parse HEAD).Trim()
    $headE = (& git -C $engine rev-parse HEAD).Trim()
    $staleHash = (Get-FileHash (Join-Path $installed 'basalt.ps1')).Hash
    $r = Invoke-Upgrade @('--check-only')
    Assert ($r.Code -eq 0 -and $r.Text -match 'launcher: e2e remote commit' -and $r.Text -match 'engine: e2e docs commit') 'end-to-end check-only summarizes both repos'
    Assert ((& git -C $launcher rev-parse HEAD).Trim() -eq $headL -and (& git -C $engine rev-parse HEAD).Trim() -eq $headE) 'end-to-end check-only applies nothing'
    Assert ((Get-FileHash (Join-Path $installed 'basalt.ps1')).Hash -eq $staleHash) 'end-to-end check-only leaves the drifted installed script unchanged'
    Assert ($r.Text -notmatch '\[Y/n\]') 'check-only never prompts'
    $r = Invoke-UpgradeInteractive @('y', 'y')
    Assert ($r.Code -eq 0 -and (& git -C $launcher rev-parse HEAD).Trim() -eq (& git -C $launcher rev-parse origin/main).Trim() -and (& git -C $engine rev-parse HEAD).Trim() -eq (& git -C $engine rev-parse dunkman/ampere-sm86).Trim()) 'end-to-end: two yes answers fast-forward both repos'
    Assert ((Get-FileHash (Join-Path $launcher 'basalt.ps1')).Hash -eq (Get-FileHash (Join-Path $installed 'basalt.ps1')).Hash) 'end-to-end: installed script matches the repo after upgrade'

    # help lists upgrade
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try { $out = & powershell -NoProfile -File (Join-Path $installed 'basalt.ps1') help 2>&1 } finally { $ErrorActionPreference = $prev }
    Assert ($LASTEXITCODE -eq 0 -and ($out -join "`n") -match 'basalt upgrade') 'help lists basalt upgrade'

    $env:BASALT_CONFIGS = $savedEnv
} finally {
    Remove-Item -LiteralPath $Root -Recurse -Force -ErrorAction SilentlyContinue
}
if ($failures -gt 0) { Write-Host "$failures assertion(s) failed"; exit 1 }
Write-Host 'All upgrade assertions passed'
exit 0
