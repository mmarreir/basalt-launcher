# Basalt launcher: pick a JSON config by model and context, or start/stop a
# detached server with a saved default config. Configs are tracked in the
# launcher repo and synced into <repo>\configs (see Sync-Configs).
$ErrorActionPreference = 'Stop'
# PS 5.1's Invoke-WebRequest draws a Write-Progress bar on every call: the start wait polls
# /health twice a second and each poll flashed that blue bar into the terminal between the
# loading lines (and the progress records make the requests slow). Silence it script-wide.
$ProgressPreference = 'SilentlyContinue'

$Here = $PSScriptRoot
if (-not $Here) { $Here = Split-Path -Parent $MyInvocation.MyCommand.Path }
$Repo = [System.IO.Path]::GetFullPath((Join-Path $Here '..\..'))
$Exe = Join-Path $Repo 'bin\basalt.exe'
$ConfigDir = Join-Path $Repo 'configs'
$StateDir = Join-Path $Repo '.basalt-state'
$DefaultFile = Join-Path $StateDir 'launcher-default.json'
$ServerFile = Join-Path $StateDir 'launcher-server.json'
$LogFile = Join-Path $StateDir 'server.log'
$StartTimeoutSeconds = 300
$FallbackPort = 8080

# Colours only on a real terminal: piped or redirected output stays plain,
# and NO_COLOR disables them everywhere.
$script:UseColor = (-not [Console]::IsOutputRedirected) -and (-not $env:NO_COLOR)

function Out-Text {
    # The single display seam: always Write-Host, never Write-Output, so a
    # caller may safely capture a function's return value - an
    # `if (-not (Show-UpgradeStatus ...))` or an assignment would swallow
    # Write-Output and hide the message. Display-only; returns nothing.
    param([string]$Text = '', [string]$Color = '')
    if ($script:UseColor -and $Color) { Write-Host $Text -ForegroundColor $Color } else { Write-Host $Text }
}
function Out-Header { param([string]$Text) Out-Text $Text -Color Cyan }
function Out-Success { param([string]$Text) Out-Text $Text -Color Green }
function Out-Warn { param([string]$Text) Out-Text $Text -Color Yellow }
function Out-Dim { param([string]$Text) Out-Text $Text -Color DarkGray }
function Out-Accent { param([string]$Text) Out-Text $Text -Color Yellow }
function Out-Segment {
    # One coloured run, for multi-colour lines. No newline; the caller ends it with Out-Text.
    param([string]$Text, [string]$Color = '')
    if ($script:UseColor -and $Color) { Write-Host -NoNewline $Text -ForegroundColor $Color } else { Write-Host -NoNewline $Text }
}

function Fail {
    param([string]$Message, [string[]]$Lines = @())
    if ($script:UseColor) {
        $prev = [Console]::ForegroundColor
        try {
            [Console]::ForegroundColor = 'Red'
            [Console]::Error.WriteLine($Message)
            [Console]::ForegroundColor = 'DarkGray'
            foreach ($line in $Lines) { [Console]::Error.WriteLine($line) }
        } finally { [Console]::ForegroundColor = $prev }
    } else {
        [Console]::Error.WriteLine($Message)
        foreach ($line in $Lines) { [Console]::Error.WriteLine($line) }
    }
    exit 2
}

function ConvertTo-ContextTokens {
    param([string]$Text)
    if ($null -eq $Text) { return $null }
    $t = $Text.Trim()
    if ($t -eq '') { return $null }
    if ($t -match '^[0-9][0-9,_]*$') {
        $digits = $t -replace '[, _]', ''
        if ($digits -match '^\d+$') {
            $v = [int64]0
            if ([int64]::TryParse($digits, [ref]$v)) {
                if ($v -gt 0) { return $v }
            }
        }
        return $null
    }
    $m = [regex]::Match($t, '^(?<num>\d+(?:\.\d+)?)\s*(?<unit>ki|k|mi|m)$', [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
    if (-not $m.Success) { return $null }
    $num = [decimal]0
    if (-not [decimal]::TryParse($m.Groups['num'].Value, [System.Globalization.NumberStyles]::AllowDecimalPoint, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$num)) { return $null }
    $unit = $m.Groups['unit'].Value.ToLowerInvariant()
    if ($unit -eq 'k') { $mult = [decimal]1000 }
    elseif ($unit -eq 'ki') { $mult = [decimal]1024 }
    elseif ($unit -eq 'm') { $mult = [decimal]1000000 }
    elseif ($unit -eq 'mi') { $mult = [decimal]1048576 }
    else { return $null }
    $val = $num * $mult
    if ($val -ne [decimal]::Truncate($val)) { return $null }
    if ($val -le 0 -or $val -gt [decimal][int64]::MaxValue) { return $null }
    return [int64]$val
}

function Format-Context {
    param([int64]$Tokens)
    if ($Tokens % 1000 -eq 0) { return ('{0}k' -f ($Tokens / 1000)) }
    if ($Tokens % 1024 -eq 0) { return ('{0}ki' -f ($Tokens / 1024)) }
    return [string]$Tokens
}

function Format-ModelName {
    # One display name for a config entry: model key, plus 'uncensored' and
    # the pack when set, plus 'gpu<N>' when -IncludeGpu and a gpu is set.
    param($Entry, [switch]$IncludeGpu)
    $name = $Entry.ModelKey
    if ($Entry.PSObject.Properties['Uncensored'] -and $Entry.Uncensored) { $name += ' uncensored' }
    if ($Entry.PSObject.Properties['Pack'] -and $Entry.Pack) { $name += " $($Entry.Pack)" }
    if ($IncludeGpu -and $Entry.Gpu -ne '') { $name += " gpu$($Entry.Gpu)" }
    return $name
}

function Format-ConfigLabel {
    param($Entry)
    return ("{0} {1}" -f (Format-ModelName $Entry), (Format-Context $Entry.Context))
}

# The pack (quantisation) part of a model filename stem: its last '-'-segment,
# letters/digits only, lowercased, with a leading 'ud' dropped so UD-Q4_K_XL
# and Q4_K_XL name the same pack. 'Qwen4-35B-A3B-UD-Q4_K_XL' -> 'q4kxl',
# 'Qwen4-35B-A3B-NVFP4' -> 'nvfp4', 'Mistral-5-Nano-Preview-MXFP4' -> 'mxfp4'.
function Normalize-PackKey {
    param([string]$Text)
    if ([string]::IsNullOrWhiteSpace($Text)) { return '' }
    $n = ($Text -replace '[^A-Za-z0-9]', '').ToLowerInvariant()
    if ($n.StartsWith('ud')) { $n = $n.Substring(2) }
    return $n
}

# Where the canonical configs live, first hit wins: $env:BASALT_CONFIGS, a
# basalt-launcher checkout sitting beside the engine repo, or the configs
# bundled next to this script. The checkout is the unique source of truth, so
# it outranks the bundled copy, which only serves installs with no adjacent
# repo. Null when none of them holds a *.json.
function Resolve-ConfigSource {
    if ($env:BASALT_CONFIGS -and (Test-Path -LiteralPath $env:BASALT_CONFIGS -PathType Container) -and
        @(Get-ChildItem -LiteralPath $env:BASALT_CONFIGS -Filter '*.json' -File -ErrorAction SilentlyContinue).Count -gt 0) {
        return $env:BASALT_CONFIGS
    }
    $sibling = Join-Path (Split-Path -Parent $Repo) 'basalt-launcher\configs'
    if ((Test-Path -LiteralPath $sibling -PathType Container) -and
        @(Get-ChildItem -LiteralPath $sibling -Filter '*.json' -File -ErrorAction SilentlyContinue).Count -gt 0) {
        return $sibling
    }
    $bundled = Join-Path $Here 'configs'
    if ((Test-Path -LiteralPath $bundled -PathType Container) -and
        @(Get-ChildItem -LiteralPath $bundled -Filter '*.json' -File -ErrorAction SilentlyContinue).Count -gt 0) {
        return $bundled
    }
    return $null
}

# Materialise the launcher's configs into <repo>\configs (where basalt.exe
# expects them and their ../models paths resolve): only missing or
# hash-changed *.json are copied, destination-only files are never deleted,
# and *.totals*.json runtime writes are left alone. Quiet on a no-op run.
function Sync-Configs {
    $source = Resolve-ConfigSource
    if ($null -eq $source) {
        $have = (Test-Path -LiteralPath $ConfigDir -PathType Container) -and
            @(Get-ChildItem -LiteralPath $ConfigDir -Filter '*.json' -File -ErrorAction SilentlyContinue).Count -gt 0
        if (-not $have) { Out-Warn "No config source found (BASALT_CONFIGS, ..\basalt-launcher\configs, or tools\basalt\configs) and $ConfigDir is empty." }
        return
    }
    if (-not (Test-Path -LiteralPath $ConfigDir -PathType Container)) { New-Item -ItemType Directory -Path $ConfigDir -Force | Out-Null }
    foreach ($f in @(Get-ChildItem -LiteralPath $source -Filter '*.json' -File)) {
        $dest = Join-Path $ConfigDir $f.Name
        if (-not (Test-Path -LiteralPath $dest -PathType Leaf)) {
            Copy-Item -LiteralPath $f.FullName -Destination $dest -Force
            continue
        }
        if ((Get-FileHash -LiteralPath $f.FullName -Algorithm SHA256).Hash -eq (Get-FileHash -LiteralPath $dest -Algorithm SHA256).Hash) { continue }
        # The source is canonical: a differing local copy is regenerated from
        # it, whatever its timestamp. Edit the source, not configs\, to change
        # a config.
        Copy-Item -LiteralPath $f.FullName -Destination $dest -Force
    }
}

function Get-ConfigEntries {
    Sync-Configs
    $entries = @()
    if (-not (Test-Path -LiteralPath $ConfigDir -PathType Container)) { return $entries }
    $files = @(Get-ChildItem -LiteralPath $ConfigDir -Filter '*.json' -File | Sort-Object Name)
    foreach ($file in $files) {
        # The server writes token-count files next to configs: <config>.totals.json, and for a
        # multi-model config one per model, <config>.totals.<model>.json; none are launcher configs.
        if ($file.Name -like '*.totals*.json') { continue }
        try {
            $cfg = Get-Content -LiteralPath $file.FullName -Raw -Encoding UTF8 | ConvertFrom-Json
        } catch {
            [Console]::Error.WriteLine("warning: skipping configs\$($file.Name): $_")
            continue
        }
        if ($null -eq $cfg -or $null -eq $cfg.PSObject.Properties['models']) {
            [Console]::Error.WriteLine("warning: skipping configs\$($file.Name): no models list")
            continue
        }
        $i = 0
        foreach ($model in @($cfg.models)) {
            if ($null -eq $model -or $null -eq $model.PSObject.Properties['model']) {
                [Console]::Error.WriteLine("warning: skipping configs\$($file.Name) models[$i]: no model path")
                $i++
                continue
            }
            $modelPath = [string]$model.model
            $leaf = [System.IO.Path]::GetFileName(($modelPath -replace '/', '\'))
            $stem = [System.IO.Path]::GetFileNameWithoutExtension($leaf)
            $key = (($stem -split '-')[0]).ToLowerInvariant()
            $stemSegs = @($stem -split '-')
            $pack = if ($stemSegs.Count -gt 1) { Normalize-PackKey $stemSegs[-1] } else { '' }
            $stemNorm = Normalize-PackKey $stem
            $ctx = [int64]8192
            $ctxProp = $model.PSObject.Properties['max-context']
            if ($null -ne $ctxProp -and $null -ne $ctxProp.Value) {
                try { $ctx = [int64]$ctxProp.Value } catch {
                    [Console]::Error.WriteLine("warning: skipping configs\$($file.Name) models[$i]: bad max-context")
                    $i++
                    continue
                }
            }
            $gpu = ''
            $gpuProp = $model.PSObject.Properties['gpu']
            if ($null -ne $gpuProp -and $null -ne $gpuProp.Value) { $gpu = [string]$gpuProp.Value }
            $vision = ''
            $visionProp = $model.PSObject.Properties['vision']
            if ($null -ne $visionProp -and $null -ne $visionProp.Value) { $vision = [string]$visionProp.Value }
            $entries += [pscustomobject]@{
                ModelKey = $key
                Uncensored = ($stem -match '(?i)uncensored')
                Pack = $pack
                StemNorm = $stemNorm
                ModelStem = $stem
                Context = $ctx
                Gpu = $gpu
                Vision = $vision
                FileName = $file.Name
                FullName = $file.FullName
            }
            $i++
        }
    }
    return $entries
}

# One profile per config file: its models in file order, with each model's gpu.
# The order is the identity: 'muse qwen4 400k' (muse on gpu 0, qwen4 on gpu 1)
# is a different profile from 'qwen4 muse 400k' (qwen4 on gpu 0, muse on gpu 1).
function Get-ConfigProfiles {
    param([object[]]$Entries)
    $profiles = @()
    foreach ($e in $Entries) {
        $p = @($profiles | Where-Object { $_.FileName -ieq $e.FileName } | Select-Object -First 1)
        if ($p.Count -eq 0) {
            $p = @([pscustomobject]@{ FileName = $e.FileName; FullName = $e.FullName; Entries = @($e); Models = @(); Gpus = @(); Contexts = @(); Context = $null })
            $profiles += $p[0]
        } else {
            $p[0].Entries += $e
        }
    }
    foreach ($p in $profiles) {
        $p.Models = @($p.Entries | ForEach-Object { $_.ModelKey })
        $p.Gpus = @($p.Entries | ForEach-Object { $_.Gpu })
        $ctxs = @($p.Entries | ForEach-Object { $_.Context } | Sort-Object -Unique)
        $p.Contexts = $ctxs
        $p.Context = if ($ctxs.Count -eq 1) { $ctxs[0] } else { $null }
    }
    return $profiles
}

function Format-ProfileLabel {
    param($Profile)
    $parts = @()
    for ($i = 0; $i -lt $Profile.Entries.Count; $i++) {
        $parts += Format-ModelName $Profile.Entries[$i] -IncludeGpu
    }
    $ctx = if ($null -ne $Profile.Context) { " $(Format-Context $Profile.Context)" } else { '' }
    return (($parts -join ' + ') + $ctx)
}

function Get-ConfigLines {
    param([object[]]$Profiles)
    if (@($Profiles).Count -eq 0) { return @("  (no configs found in $ConfigDir)") }
    $sorted = @($Profiles | Sort-Object { Format-ProfileLabel $_ }, FileName)
    $labels = @()
    foreach ($p in $sorted) { $labels += (Format-ProfileLabel $p) }
    $width = 0
    foreach ($l in $labels) { if ($l.Length -gt $width) { $width = $l.Length } }
    $lines = @()
    for ($j = 0; $j -lt $sorted.Count; $j++) {
        $p = $sorted[$j]
        $stems = @($p.Entries | ForEach-Object { $_.ModelStem }) -join ' + '
        $ctxText = if ($null -ne $p.Context) { $p.Context.ToString('N0') + ' tokens' } else { (@($p.Contexts | ForEach-Object { $_.ToString('N0') }) -join ', ') + ' tokens' }
        $lines += ("  basalt {0}   -> configs\{1}  ({2}, {3})" -f $labels[$j].PadRight($width), $p.FileName, $stems, $ctxText)
    }
    return $lines
}

# Interactive listing: one row per profile, the command to run it first,
# then a dim detail line (full model stems, tokens, kind, vision, default).
# -Numbered prefixes each row with its number for the picker.
function Show-ConfigProfiles {
    param([object[]]$Profiles, [string]$Title = 'Available configs', [switch]$Numbered)
    if (@($Profiles).Count -eq 0) { Out-Dim "  (no configs found in $ConfigDir)"; return }
    $sorted = @($Profiles | Sort-Object { Format-ProfileLabel $_ }, FileName)
    $d = Read-Default
    $defaultFile = if ($null -ne $d) { [string]$d.config } else { '' }
    Out-Header "$Title ($($sorted.Count))"
    $width = 0
    foreach ($p in $sorted) { $l = 'basalt ' + (Format-ProfileLabel $p); if ($l.Length -gt $width) { $width = $l.Length } }
    $row = 0
    foreach ($p in $sorted) {
        $row++
        $label = ('basalt ' + (Format-ProfileLabel $p)).PadRight($width)
        $num = if ($Numbered) { "  $row. " } else { '  ' }
        if ($script:UseColor) {
            Out-Segment $num -Color Yellow
            Out-Segment 'basalt ' -Color Cyan
            $parts = @()
            for ($i = 0; $i -lt $p.Entries.Count; $i++) {
                $parts += Format-ModelName $p.Entries[$i] -IncludeGpu
            }
            Out-Segment ($parts -join ' + ') -Color White
            if ($null -ne $p.Context) { Out-Segment (" $(Format-Context $p.Context)") -Color Green }
            if ($p.FileName -ieq $defaultFile) { Out-Segment '  [default]' -Color Yellow }
            Write-Host ''
        } else {
            $suffix = if ($p.FileName -ieq $defaultFile) { '  [default]' } else { '' }
            Out-Text ("{0}{1}{2}" -f $num, $label, $suffix)
        }
        $stems = @($p.Entries | ForEach-Object { $_.ModelStem }) -join ' + '
        $ctxText = if ($null -ne $p.Context) { $p.Context.ToString('N0') + ' tokens' } else { (@($p.Contexts | ForEach-Object { $_.ToString('N0') }) -join ', ') + ' tokens' }
        $kind = if ($p.Entries.Count -eq 1) { 'single' } else { 'dual' }
        $detail = @($stems, $ctxText, $kind)
        if (@($p.Entries | Where-Object { $_.Vision -ne '' }).Count -gt 0) { $detail += 'vision' }
        $detail += "configs\$($p.FileName)"
        Out-Dim ("      {0}" -f ($detail -join ' | '))
    }
}

# One line of console input, key by key so Esc cancels: returns $null on
# Esc (or Ctrl+C), the line on Enter. Piped stdin has no keys, so read a line.
function Read-ConsoleLine {
    if ([Console]::IsInputRedirected) { return [Console]::ReadLine() }
    $sb = New-Object System.Text.StringBuilder
    while ($true) {
        $key = [Console]::ReadKey($true)
        if ($key.Key -eq 'Escape' -or ($key.Key -eq 'C' -and ($key.Modifiers -band [ConsoleModifiers]::Control))) { return $null }
        elseif ($key.Key -eq 'Enter') { Write-Host ''; return $sb.ToString() }
        elseif ($key.Key -eq 'Backspace') {
            if ($sb.Length -gt 0) { [void]$sb.Remove($sb.Length - 1, 1); Write-Host -NoNewline "`b `b" }
        }
        elseif ($key.KeyChar -ne [char]0) {
            [void]$sb.Append($key.KeyChar)
            Write-Host -NoNewline ([string]$key.KeyChar)
        }
    }
}

# `basalt list` in a terminal: pick a number, confirm, then start detached.
# Skipped when stdin or stdout is redirected, unless --pick forces it.
function Show-ProfilePicker {
    param([object[]]$Profiles, [switch]$Force)
    if (@($Profiles).Count -eq 0) { return }
    $sorted = @($Profiles | Sort-Object { Format-ProfileLabel $_ }, FileName)
    Show-ConfigProfiles -Profiles $Profiles -Numbered
    if (-not $Force -and ([Console]::IsInputRedirected -or [Console]::IsOutputRedirected)) { return }
    Out-Text ''
    while ($true) {
        Out-Segment '  Pick a number ' -Color Cyan
        Out-Segment "(1-$($sorted.Count), Esc to cancel): " -Color DarkGray
        $answer = Read-ConsoleLine
        if ($null -eq $answer -or $answer.Trim() -eq '') { Out-Dim '  Cancelled.'; return }
        $idx = 0
        if (-not [int]::TryParse($answer.Trim(), [ref]$idx) -or $idx -lt 1 -or $idx -gt $sorted.Count) {
            Out-Warn "  Not a number between 1 and $($sorted.Count) - try again, or press Enter to cancel."
            continue
        }
        $profile = $sorted[$idx - 1]
        $url = "http://127.0.0.1:$(Get-ConfigPort $profile.Entries[0])"
        while ($true) {
            Out-Segment ("  Start {0} detached on {1}? [Y/n] (Esc cancels) " -f (Format-ProfileLabel $profile), $url) -Color Cyan
            $ok = Read-ConsoleLine
            if ($null -eq $ok) { Out-Dim '  Cancelled.'; return }
            $ok = $ok.Trim().ToLowerInvariant()
            if ($ok -eq '' -or $ok -eq 'y' -or $ok -eq 'yes') {
                Start-Server $profile.Entries[0] @()
                return
            }
            if ($ok -eq 'n' -or $ok -eq 'no') { Out-Dim '  Cancelled.'; return }
            Out-Warn '  Answer y or n.'
        }
    }
}

function Resolve-ConfigProfile {
    # Model tokens in file order, then a context: 'muse qwen4 400k'.
    # A token may pin its pack ('qwen4-nvfp4'), its gpu ('qwen4@0' or
    # 'qwen4@gpu0'), or both ('qwen4-nvfp4@1'). Without a pin, two profiles
    # of one model on different gpus or packs are ambiguous, not guessed.
    # Returns the profile's first entry; callers use its FullName/FileName.
    param([string[]]$ModelTokens, [string]$ContextArg, [object[]]$Profiles)
    $ctx = ConvertTo-ContextTokens $ContextArg
    if ($null -eq $ctx) {
        $lines = @('Available configs:') + @(Get-ConfigLines $Profiles)
        Fail "Invalid context '$ContextArg'. Use a number like 400k, 400000, or 256ki." $lines
    }
    $wants = @()
    foreach ($tok in $ModelTokens) {
        $parts = ([string]$tok).Split('@')
        if ($parts.Count -gt 2 -or $parts[0] -eq '') {
            $lines = @('Available configs:') + @(Get-ConfigLines $Profiles)
            Fail "Bad model token '$tok'. Use a model name, optionally pinned by pack and gpu: qwen4, qwen4-nvfp4, qwen4@1, qwen4-nvfp4@1." $lines
        }
        # 'qwen4' -> model only; 'qwen4-nvfp4' -> model + pack; the full stem
        # 'qwen4-35b-a3b-nvfp4' matches on the stem itself. Pack is the
        # '-'-tail after the model name, normalised the same way as entries.
        $segs = @($parts[0] -split '-')
        $pack = if ($segs.Count -gt 1) { Normalize-PackKey ($segs[1..($segs.Count - 1)] -join '-') } else { $null }
        $gpu = $null
        if ($parts.Count -eq 2) {
            if ($parts[1] -match '^gpu(\d+)$') { $gpu = $Matches[1] }
            elseif ($parts[1] -match '^\d+$') { $gpu = $parts[1] }
            else {
                $lines = @('Available configs:') + @(Get-ConfigLines $Profiles)
                Fail "Bad gpu in '$tok'. Use @0 or @gpu0." $lines
            }
        }
        $wants += [pscustomobject]@{ Model = $segs[0].ToLowerInvariant(); Pack = $pack; StemNorm = Normalize-PackKey $parts[0]; Gpu = $gpu }
    }
    $hits = @()
    foreach ($p in $Profiles) {
        if ($p.Models.Count -ne $wants.Count -or $null -eq $p.Context -or $p.Context -ne $ctx) { continue }
        $ok = $true
        for ($i = 0; $i -lt $wants.Count; $i++) {
            if ($p.Entries[$i].ModelKey.ToLowerInvariant() -ne $wants[$i].Model) { $ok = $false; break }
            if ($null -ne $wants[$i].Gpu -and $p.Entries[$i].Gpu -ne $wants[$i].Gpu) { $ok = $false; break }
            if ($null -ne $wants[$i].Pack -and $wants[$i].Pack -ne $p.Entries[$i].Pack -and $wants[$i].StemNorm -ne $p.Entries[$i].StemNorm) { $ok = $false; break }
        }
        if ($ok) { $hits += $p }
    }
    if ($hits.Count -eq 0) {
        $lines = @('Available configs:') + @(Get-ConfigLines $Profiles)
        Fail "No config for '$($ModelTokens -join ' ') $ContextArg' ($ctx tokens). Pin a pack and gpu if the model has two: qwen4-nvfp4@1." $lines
    }
    if ($hits.Count -gt 1) {
        $lines = @("Configs matching '$($ModelTokens -join ' ') $ContextArg':") + @(Get-ConfigLines $hits)
        Fail "Ambiguous config for '$($ModelTokens -join ' ') $ContextArg'; pin the pack and gpu (qwen4-nvfp4@1 or qwen4-q4kxl@1)." $lines
    }
    return $hits[0].Entries[0]
}

function Ensure-StateDir {
    if (-not (Test-Path -LiteralPath $StateDir -PathType Container)) {
        New-Item -ItemType Directory -Path $StateDir -Force | Out-Null
    }
}

function Read-Default {
    if (-not (Test-Path -LiteralPath $DefaultFile -PathType Leaf)) { return $null }
    try {
        $d = Get-Content -LiteralPath $DefaultFile -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($null -eq $d -or $null -eq $d.PSObject.Properties['config']) { return $null }
        if ([string]::IsNullOrWhiteSpace([string]$d.config)) { return $null }
        return $d
    } catch { return $null }
}

function Resolve-DefaultTarget {
    param([object[]]$Profiles)
    $d = Read-Default
    if ($null -eq $d) {
        $lines = @('Set one with: basalt default <model...> <context>  or  basalt default <file>.json', 'Available configs:') + @(Get-ConfigLines $Profiles)
        Fail "No default config set. Use: basalt default <model...> <context>" $lines
    }
    $name = [string]$d.config
    $match = @($Profiles | Where-Object { $_.FileName -ieq $name })
    if ($match.Count -ge 1) { return $match[0].Entries[0] }
    $lines = @("Default points at configs\$name, which was not found.", 'Run: basalt default <model...> <context>', 'Available configs:') + @(Get-ConfigLines $Profiles)
    Fail "Default config not found: configs\$name" $lines
}

function Get-ConfigPort {
    param($Entry)
    $port = $FallbackPort
    try {
        $cfg = Get-Content -LiteralPath $Entry.FullName -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($null -ne $cfg.PSObject.Properties['server'] -and $null -ne $cfg.server -and $null -ne $cfg.server.PSObject.Properties['port']) {
            $p = 0
            if ([int]::TryParse([string]$cfg.server.port, [ref]$p) -and $p -gt 0 -and $p -lt 65536) { $port = $p }
        }
    } catch { }
    return $port
}

function Get-ArgPort {
    param([string[]]$ServeArgs, [int]$Fallback)
    $port = $Fallback
    for ($i = 0; $i -lt $ServeArgs.Count; $i++) {
        $a = [string]$ServeArgs[$i]
        if ($a -eq '--port' -and ($i + 1) -lt $ServeArgs.Count) {
            $p = 0
            if ([int]::TryParse([string]$ServeArgs[$i + 1], [ref]$p) -and $p -gt 0 -and $p -lt 65536) { $port = $p }
            $i++
        } elseif ($a -match '^--port=(.+)$') {
            $p = 0
            if ([int]::TryParse($Matches[1], [ref]$p) -and $p -gt 0 -and $p -lt 65536) { $port = $p }
        }
    }
    return $port
}

function Get-Health {
    param([int]$Port)
    try {
        $resp = Invoke-WebRequest -Uri "http://127.0.0.1:$Port/health" -UseBasicParsing -TimeoutSec 2
        if ($resp.StatusCode -eq 200) { return ($resp.Content | ConvertFrom-Json) }
    } catch { }
    return $null
}

function Test-PortListening {
    param([int]$Port)
    $client = New-Object System.Net.Sockets.TcpClient
    try {
        $iar = $client.BeginConnect('127.0.0.1', $Port, $null, $null)
        if (-not $iar.AsyncWaitHandle.WaitOne(200, $false)) { return $false }
        $client.EndConnect($iar)
        return $true
    } catch {
        return $false
    } finally {
        $client.Close()
    }
}

function Test-TrackedProcess {
    param($State)
    if ($null -eq $State -or $null -eq $State.PSObject.Properties['pid']) { return $false }
    $procId = 0
    if (-not [int]::TryParse([string]$State.pid, [ref]$procId)) { return $false }
    $proc = Get-Process -Id $procId -ErrorAction SilentlyContinue
    if ($null -eq $proc) { return $false }
    if ($proc.ProcessName -ieq 'cmd') {
        try {
            $cim = Get-CimInstance Win32_Process -Filter "ProcessId=$procId" -ErrorAction Stop
            if ($null -ne $cim -and $cim.CommandLine -and $cim.CommandLine -like '*basalt.exe*') { return $true }
        } catch { }
        return $false
    }
    try {
        if ($proc.Path) { return ([System.IO.Path]::GetFullPath($proc.Path) -ieq $Exe) }
    } catch { }
    return ($proc.ProcessName -ieq 'basalt')
}

function Get-DescendantPids {
    param([int]$RootPid)
    $result = @()
    try { $all = @(Get-CimInstance Win32_Process | Select-Object ProcessId, ParentProcessId) } catch { return $result }
    $known = @{}
    $known[[int]$RootPid] = $true
    $queue = New-Object System.Collections.ArrayList
    [void]$queue.Add([int]$RootPid)
    $i = 0
    while ($i -lt $queue.Count) {
        $cur = [int]$queue[$i]
        $i++
        foreach ($p in $all) {
            $child = [int]$p.ProcessId
            if ([int]$p.ParentProcessId -eq $cur -and -not $known.ContainsKey($child)) {
                $known[$child] = $true
                $result += $child
                [void]$queue.Add($child)
            }
        }
    }
    return $result
}

function Read-ServerState {
    if (-not (Test-Path -LiteralPath $ServerFile -PathType Leaf)) { return $null }
    try {
        $state = Get-Content -LiteralPath $ServerFile -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($null -eq $state -or $null -eq $state.PSObject.Properties['pid']) { return $null }
        return $state
    } catch { return $null }
}

function Get-RunningState {
    $state = Read-ServerState
    if ($null -eq $state) {
        if (Test-Path -LiteralPath $ServerFile -PathType Leaf) { Remove-Item -LiteralPath $ServerFile -Force -ErrorAction SilentlyContinue }
        return $null
    }
    if (Test-TrackedProcess $state) { return $state }
    Remove-Item -LiteralPath $ServerFile -Force -ErrorAction SilentlyContinue
    return $null
}

function Start-Server {
    param($Entry, [string[]]$ServeArgs)
    Ensure-StateDir
    $running = Get-RunningState
    if ($null -ne $running) {
        $configName = Split-Path -Leaf ([string]$running.config)
        Out-Warn ("Basalt is already running (pid {0}, {1}, configs\{2})." -f $running.pid, $running.url, $configName)
        Out-Dim "Use 'basalt stop' first to change it."
        return
    }
    $port = Get-ArgPort -ServeArgs $ServeArgs -Fallback (Get-ConfigPort $Entry)
    if (Test-PortListening $port) {
        Fail ("Port {0} is already in use. Use '--port N' to choose another port." -f $port) @("Server not started.")
    }
    $label = Format-ConfigLabel $Entry
    $parts = @(('"' + $Exe + '"'), 'serve', '--config', ('"' + $Entry.FullName + '"'))
    foreach ($a in @($ServeArgs)) {
        $s = [string]$a
        if ($s -match '[\s"]') { $s = '"' + ($s -replace '"', '\"') + '"' }
        $parts += $s
    }
    Remove-Item -LiteralPath $LogFile -Force -ErrorAction SilentlyContinue
    $inner = ($parts -join ' ') + ' > "' + $LogFile + '" 2>&1'
    $cmdArgs = '/d /s /c "' + $inner + '"'
    try {
        # cmd.exe keeps the detached tree off the caller's stdio handles and waits for the server.
        $proc = Start-Process -FilePath 'cmd.exe' -ArgumentList $cmdArgs -WorkingDirectory $Repo -WindowStyle Hidden -PassThru
    } catch {
        Fail "Failed to start bin\basalt.exe: $($_.Exception.Message)"
    }
    $url = "http://127.0.0.1:$port"
    $state = [ordered]@{
        pid = $proc.Id
        port = $port
        url = $url
        config = "configs\$($Entry.FileName)"
        model = $Entry.ModelKey
        context = $Entry.Context
        started = (Get-Date).ToString('o')
        log = $LogFile
    }
    ($state | ConvertTo-Json) | Set-Content -LiteralPath $ServerFile -Encoding UTF8
    Out-Accent ("Starting Basalt {0} ({1}) on {2} (pid {3})..." -f $label, $Entry.FileName, $url, $proc.Id)
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    $deadline = (Get-Date).AddSeconds($StartTimeoutSeconds)
    $lastPct = -1
    while ($true) {
        if ($proc.HasExited) {
            Remove-Item -LiteralPath $ServerFile -Force -ErrorAction SilentlyContinue
            $tail = @()
            if (Test-Path -LiteralPath $LogFile) { $tail = @(Get-Content -LiteralPath $LogFile -Tail 30 -ErrorAction SilentlyContinue) }
            $lines = @()
            if ($tail.Count -gt 0) { $lines += '--- last log lines ---'; $lines += $tail; $lines += '---' }
            $lines += "Log: $LogFile"
            Fail ("Basalt exited during startup (exit code {0})." -f $proc.ExitCode) $lines
        }
        $health = Get-Health $port
        if ($null -ne $health) {
            if ($null -ne $health.PSObject.Properties['loaded'] -and $health.loaded -eq $true) {
                $secs = [math]::Round($watch.Elapsed.TotalSeconds, 1)
                Out-Success ("Basalt is running at {0} (pid {1}, loaded in {2}s)." -f $url, $proc.Id, $secs)
                Out-Dim ("Config: configs\{0}  Log: {1}" -f $Entry.FileName, $LogFile)
                return
            }
            if ($null -ne $health.PSObject.Properties['percent'] -and $null -ne $health.percent) {
                $pct = [int]$health.percent
                if ($pct -ne $lastPct -and ($lastPct -lt 0 -or ($pct - $lastPct) -ge 5)) {
                    Out-Dim ("  loading {0}%..." -f $pct)
                    $lastPct = $pct
                }
            }
        }
        if ((Get-Date) -ge $deadline) {
            Fail ("Timed out after {0}s waiting for {1} to load." -f $StartTimeoutSeconds, $url) @("Server pid $($proc.Id) is still running. Log: $LogFile", "Stop it with: basalt stop")
        }
        Start-Sleep -Milliseconds 500
    }
}

function Stop-Server {
    $state = Get-RunningState
    if ($null -eq $state) {
        Out-Warn 'Basalt is not running.'
        return
    }
    $procId = [int]$state.pid
    $port = 0
    if ($null -ne $state.PSObject.Properties['port']) { [void][int]::TryParse([string]$state.port, [ref]$port) }
    $pids = @($procId) + @(Get-DescendantPids $procId)
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    & taskkill.exe /PID $procId /T /F 2>&1 | Out-Null
    $code = $LASTEXITCODE
    $ErrorActionPreference = $prev
    $deadline = (Get-Date).AddSeconds(10)
    while ($true) {
        $alive = @($pids | Where-Object { Get-Process -Id $_ -ErrorAction SilentlyContinue })
        if ($alive.Count -eq 0) { break }
        if ((Get-Date) -ge $deadline) { break }
        Start-Sleep -Milliseconds 100
    }
    $alive = @($pids | Where-Object { Get-Process -Id $_ -ErrorAction SilentlyContinue })
    if ($alive.Count -gt 0) {
        foreach ($p in $alive) { Stop-Process -Id $p -Force -ErrorAction SilentlyContinue }
        Start-Sleep -Milliseconds 300
        $alive = @($pids | Where-Object { Get-Process -Id $_ -ErrorAction SilentlyContinue })
    }
    if ($alive.Count -gt 0) {
        Fail ("Some Basalt processes did not exit: {0} (taskkill exited {1})." -f ($alive -join ', '), $code) @("Try: taskkill /PID $procId /T /F")
    }
    Remove-Item -LiteralPath $ServerFile -Force -ErrorAction SilentlyContinue
    if ($port -gt 0) {
        $deadline = (Get-Date).AddSeconds(5)
        while ((Test-PortListening $port) -and (Get-Date) -lt $deadline) { Start-Sleep -Milliseconds 100 }
        if (Test-PortListening $port) { Out-Warn ("Warning: port {0} is still accepting connections." -f $port) }
    }
    Out-Success ("Stopped Basalt (pid {0})." -f $procId)
}

function Show-Status {
    $state = Get-RunningState
    if ($null -eq $state) {
        Out-Warn 'Basalt is not running.'
        Out-Dim "Start one with: basalt start"
        exit 1
    }
    $port = 0
    [void][int]::TryParse([string]$state.port, [ref]$port)
    $health = $null
    if ($port -gt 0) { $health = Get-Health $port }
    $healthText = 'not responding'
    $detail = ''
    if ($null -ne $health) {
        if ($null -ne $health.PSObject.Properties['loaded'] -and $health.loaded -eq $true) { $healthText = 'loaded' }
        elseif ($null -ne $health.PSObject.Properties['loading'] -and $health.loading -eq $true) {
            $healthText = 'loading'
            if ($null -ne $health.PSObject.Properties['percent'] -and $null -ne $health.percent) { $healthText += " ($($health.percent)%)" }
        } elseif ($null -ne $health.PSObject.Properties['status']) { $healthText = [string]$health.status }
        $parts = @()
        if ($null -ne $health.PSObject.Properties['model'] -and $health.model) { $parts += "model=$($health.model)" }
        if ($null -ne $health.PSObject.Properties['max_context'] -and $health.max_context) { $parts += "max_context=$($health.max_context)" }
        if ($parts.Count -gt 0) { $detail = ' (' + ($parts -join ', ') + ')' }
    }
    $label = ''
    if ($null -ne $state.PSObject.Properties['model'] -and $null -ne $state.PSObject.Properties['context']) {
        $label = " ($($state.model) $(Format-Context ([int64]$state.context)))"
    }
    Out-Header ("Basalt is running: pid {0}, {1}" -f $state.pid, $state.url)
    if ($script:UseColor) {
        Out-Segment '  Config: ' -Color DarkGray; Out-Segment ("{0}{1}" -f $state.config, $label) -Color White; Write-Host ''
        $healthColor = if ($healthText -eq 'loaded') { 'Green' } elseif ($healthText -like 'loading*') { 'Yellow' } else { 'Red' }
        Out-Segment '  Health: ' -Color DarkGray; Out-Segment $healthText -Color $healthColor; Out-Segment $detail -Color DarkGray; Write-Host ''
        Out-Segment '  Log:    ' -Color DarkGray; Out-Segment ([string]$state.log) -Color White; Write-Host ''
    } else {
        Out-Text ("  Config: {0}{1}" -f $state.config, $label)
        Out-Text ("  Health: {0}{1}" -f $healthText, $detail)
        Out-Text ("  Log:    {0}" -f $state.log)
    }
}

function Show-RunningServerNote {
    # `basalt list` only: a running server keeps the config it was started
    # with, so a config edited or re-synced since then (e.g. a new model in
    # the list) does not reach /v1/models until the server is stopped and
    # started again. Say so up front instead of letting the pick hit the
    # "already running" wall in Start-Server.
    $state = Get-RunningState
    if ($null -eq $state) { return }
    $configName = if ($state.PSObject.Properties['config']) { [string]$state.config } else { '' }
    $stale = $false
    $configPath = if ($configName) { Join-Path $Repo $configName } else { '' }
    if ($configPath -and (Test-Path -LiteralPath $configPath -PathType Leaf)) {
        $startedUtc = [DateTime]::MinValue
        if ($state.PSObject.Properties['started'] -and [DateTime]::TryParse([string]$state.started, [ref]$startedUtc)) {
            $startedUtc = $startedUtc.ToUniversalTime()
        }
        if ((Get-Item -LiteralPath $configPath).LastWriteTimeUtc -gt $startedUtc) { $stale = $true }
    }
    if ($stale) {
        Out-Warn ("Server is running (pid {0}, {1}) with an older copy of {2}." -f $state.pid, $state.url, $configName)
        Out-Dim 'Stop it first (basalt stop) and start again to pick up the new config.'
    } else {
        Out-Dim ("Server is running (pid {0}, {1}, {2}). Picking a config starts a new server - use 'basalt stop' first to change it." -f $state.pid, $state.url, $configName)
    }
}

function Invoke-Engine {
    param([string[]]$Cli)
    if (-not (Test-Path -LiteralPath $Exe -PathType Leaf)) { Fail "basalt.exe not found at $Exe" }
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    Push-Location -LiteralPath $Repo
    try {
        & $Exe @Cli
        $code = $LASTEXITCODE
    } finally {
        Pop-Location
        $ErrorActionPreference = $prev
    }
    if ($null -eq $code) { $code = 0 }
    exit $code
}

# --- basalt upgrade: check for new commits, summarize, ask, fast-forward ---

function Invoke-Git {
    # Run git in $Repo; never throws on a non-zero exit - the caller reads Code.
    # EAP=Stop would turn git's stderr into a terminating error even under
    # 2>&1, so the call runs under Continue and restores it after.
    param([string]$Repo, [string[]]$Arguments)
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try { $out = & git -C $Repo @Arguments 2>&1 } finally { $ErrorActionPreference = $prev }
    return @{ Code = $LASTEXITCODE; Output = @($out | ForEach-Object { [string]$_ }) }
}

function Get-UpstreamState {
    # Ahead/behind of the current branch against its @{upstream}, without
    # fetching. Reason is $null when an upstream exists and counts are valid.
    param([string]$Repo)
    $up = Invoke-Git $Repo @('rev-parse', '--abbrev-ref', '--symbolic-full-name', '@{upstream}')
    if ($up.Code -ne 0 -or @($up.Output).Count -eq 0 -or [string]::IsNullOrWhiteSpace([string]$up.Output[0])) {
        return @{ Branch = $null; Upstream = $null; Remote = $null; Ahead = $null; Behind = $null; Reason = 'no upstream' }
    }
    $upstream = [string]$up.Output[0]
    $remote = ($upstream -split '/', 2)[0]
    $branchResult = Invoke-Git $Repo @('rev-parse', '--abbrev-ref', 'HEAD')
    if ($branchResult.Code -ne 0 -or @($branchResult.Output).Count -eq 0) {
        return @{ Branch = $null; Upstream = $upstream; Remote = $remote; Ahead = $null; Behind = $null; Reason = 'not a repo' }
    }
    $branch = [string]$branchResult.Output[0]
    $counts = Invoke-Git $Repo @('rev-list', '--left-right', '--count', "$upstream...$branch")
    if ($counts.Code -ne 0 -or @($counts.Output).Count -eq 0) {
        return @{ Branch = $branch; Upstream = $upstream; Remote = $remote; Ahead = $null; Behind = $null; Reason = 'could not compare' }
    }
    $parts = @(($counts.Output[0] -split '\s+') | Where-Object { $_ -ne '' })
    return @{ Branch = $branch; Upstream = $upstream; Remote = $remote; Ahead = [int]$parts[1]; Behind = [int]$parts[0]; Reason = $null }
}

function Test-CleanTree {
    # Only tracked-file modifications block a fast-forward; untracked files
    # (installed launcher copies, model packs) never do.
    param([string]$Repo)
    $r = Invoke-Git $Repo @('status', '--porcelain', '--untracked-files=no')
    return $r.Code -eq 0 -and @($r.Output).Count -eq 0
}

function Show-CommitSummary {
    # New commits oldest-first, capped; returns the total count.
    param([string]$Repo, [string]$From, [string]$To, [int]$Cap = 20)
    $log = Invoke-Git $Repo @('log', '--reverse', '--format=%h %s', "$From..$To")
    $lines = @($log.Output)
    foreach ($line in @($lines | Select-Object -First $Cap)) { Out-Text "  $line" }
    if ($lines.Count -gt $Cap) { Out-Text "  ... and $($lines.Count - $Cap) more" -Color DarkGray }
    return $lines.Count
}

function Confirm-Upgrade {
    # Yes/no prompt over Read-ConsoleLine; empty means yes, Esc/null means no.
    # -RequireExplicitYes (destructive actions) makes empty mean no, so the
    # user must type y/yes deliberately.
    param([string]$Question, [switch]$RequireExplicitYes)
    $hint = if ($RequireExplicitYes) { '[y/N] (Esc cancels)' } else { '[Y/n] (Esc cancels)' }
    while ($true) {
        Out-Text ''
        Out-Segment ("  $Question $hint ") -Color Cyan
        $answer = Read-ConsoleLine
        if ($null -eq $answer) { Out-Text '  Cancelled.' -Color DarkGray; return $false }
        $a = $answer.Trim().ToLowerInvariant()
        if ($a -eq 'y' -or $a -eq 'yes') { return $true }
        if ($a -eq '' -and -not $RequireExplicitYes) { return $true }
        if ($a -eq '' -or $a -eq 'n' -or $a -eq 'no') { Out-Text '  Cancelled.' -Color DarkGray; return $false }
        Out-Text '  Answer y or n.' -Color Yellow
    }
}

function Get-DirtyFiles {
    # Porcelain lines for tracked-file changes only (untracked files never
    # block a fast-forward).
    param([string]$Repo)
    $r = Invoke-Git $Repo @('status', '--porcelain', '--untracked-files=no')
    if ($r.Code -ne 0) { return @() }
    return @($r.Output)
}

function Resolve-DirtyChoice {
    # Ask how to handle a dirty worktree: stash, force, or cancel. Esc, EOF
    # and empty all cancel.
    while ($true) {
        Out-Text ''
        Out-Segment '  Worktree is dirty. [S]tash and fast-forward, [F]orce (discard local changes), [C]ancel: ' -Color Cyan
        $answer = Read-ConsoleLine
        if ($null -eq $answer) { Out-Text '  Cancelled.' -Color DarkGray; return 'cancel' }
        switch ($answer.Trim().ToLowerInvariant()) {
            { $_ -in @('s', 'stash') } { return 'stash' }
            { $_ -in @('f', 'force') } { return 'force' }
            { $_ -in @('c', 'cancel', '') } { Out-Text '  Cancelled.' -Color DarkGray; return 'cancel' }
            default { Out-Text '  Answer s, f, or c.' -Color Yellow }
        }
    }
}

function Resolve-DirtyTree {
    # Make a dirty repo ff-able: stash the tracked changes, or discard them
    # under force - which first lists the files and demands an explicit y.
    # Returns $true when the tree is clean and ready; $false on cancel or a
    # failed operation.
    param([string]$Repo, [string]$Label)
    switch (Resolve-DirtyChoice) {
        'cancel' { return $false }
        'stash' {
            $r = Invoke-Git $Repo @('stash', 'push', '-m', 'basalt upgrade: auto-stash before fast-forward')
            if ($r.Code -ne 0) { Out-Text "  $Label stash failed; leaving the tree as-is." -Color Yellow; return $false }
            Out-Text "  $Label local changes stashed (git stash list / git stash pop to restore)."
            return $true
        }
        'force' {
            Out-Text '  These uncommitted changes will be PERMANENTLY LOST:'
            foreach ($file in (Get-DirtyFiles $Repo)) { Out-Text "    $file" }
            if (-not (Confirm-Upgrade -Question "${Label}: discard these changes and fast-forward?" -RequireExplicitYes)) { return $false }
            $r = Invoke-Git $Repo @('restore', '--staged', '--worktree', '.')
            if ($r.Code -ne 0) { Out-Text "  $Label discard failed; leaving the tree as-is." -Color Yellow; return $false }
            return $true
        }
    }
}

function Get-LauncherRepoPath {
    $candidate = Join-Path (Split-Path -Parent $Repo) 'basalt-launcher'
    if (Test-Path -LiteralPath $candidate -PathType Container) { return $candidate }
    return $null
}

function Get-RepoUpgradeInfo {
    # Fetch only the upstream's remote, then return the fresh ahead/behind
    # state, or $null after reporting why the check could not run.
    param([string]$Path, [string]$Label)
    $state = Get-UpstreamState $Path
    if ($null -ne $state.Reason) {
        Out-Text "$Label ($Path): $($state.Reason)." -Color Yellow
        return $null
    }
    $fetch = Invoke-Git $Path @('fetch', '--quiet', $state.Remote)
    if ($fetch.Code -ne 0) {
        Out-Text "${Label}: could not fetch $($state.Remote) (offline? check network). Skipping." -Color Yellow
        return $null
    }
    $fresh = Get-UpstreamState $Path
    if ($null -ne $fresh.Reason) {
        Out-Text "$Label ($Path): $($fresh.Reason) after fetching $($state.Remote)." -Color Yellow
        return $null
    }
    return $fresh
}

function Show-UpgradeStatus {
    # Print the ahead/behind state and, when behind, the new commits.
    # Returns $true only when behind and not ahead (a fast-forward candidate).
    param([string]$Label, $Info, [string]$Repo)
    if ($Info.Behind -eq 0 -and $Info.Ahead -eq 0) {
        Out-Text "$Label ($($Info.Branch)): up to date with $($Info.Upstream)." -Color Green
        return $false
    }
    if ($Info.Behind -eq 0) {
        Out-Text "$Label ($($Info.Branch)): ahead of $($Info.Upstream) by $($Info.Ahead) - nothing to pull." -Color Green
        return $false
    }
    if ($Info.Ahead -gt 0) {
        Out-Text "$Label ($($Info.Branch)): diverged from $($Info.Upstream) (ahead $($Info.Ahead), behind $($Info.Behind)) - not fast-forwarding." -Color Yellow
        return $false
    }
    Out-Text "$Label ($($Info.Branch)): behind $($Info.Behind) on $($Info.Upstream):"
    Show-CommitSummary $Repo $Info.Branch $Info.Upstream
    return $true
}

function Invoke-FastForward {
    # Fast-forward only; never creates a merge commit.
    param([string]$Repo, [string]$Upstream)
    $r = Invoke-Git $Repo @('merge', '--ff-only', $Upstream)
    if ($r.Code -ne 0) {
        Out-Text "  Fast-forward failed for $Repo; leaving it as-is." -Color Yellow
        return $false
    }
    return $true
}

function Test-LauncherDrift {
    # The installed script differs from the repo's copy (or is missing).
    # Running from the repo itself compares a file to itself: no drift.
    $path = Get-LauncherRepoPath
    if ($null -eq $path) { return $false }
    foreach ($name in @('basalt.ps1', 'basalt.cmd')) {
        $src = Join-Path $path $name
        $dst = Join-Path $Here $name
        if (-not (Test-Path -LiteralPath $src -PathType Leaf)) { continue }
        if (-not (Test-Path -LiteralPath $dst -PathType Leaf)) { return $true }
        if ((Get-FileHash -LiteralPath $src).Hash -ne (Get-FileHash -LiteralPath $dst).Hash) { return $true }
    }
    return $false
}

function Install-LauncherFromRepo {
    # Reinstall the script (and the .cmd shim) from the repo working tree,
    # then regenerate the engine's configs from the repo's source.
    $path = Get-LauncherRepoPath
    if ($null -eq $path) { return $false }
    foreach ($name in @('basalt.ps1', 'basalt.cmd')) {
        $src = Join-Path $path $name
        if (Test-Path -LiteralPath $src -PathType Leaf) {
            Copy-Item -LiteralPath $src -Destination (Join-Path $Here $name) -Force
        }
    }
    Sync-Configs
    return $true
}

function Invoke-LauncherUpgrade {
    param([switch]$CheckOnly)
    $path = Get-LauncherRepoPath
    if ($null -eq $path) { Out-Text 'Launcher: no basalt-launcher checkout beside the engine repo; skipping.' -Color DarkGray; return }
    $info = Get-RepoUpgradeInfo $path 'Launcher'
    $reinstalled = $false
    if ($null -ne $info -and (Show-UpgradeStatus 'Launcher' $info $path) -and -not $CheckOnly) {
        $ready = $true
        if (-not (Test-CleanTree $path)) { $ready = Resolve-DirtyTree $path 'Launcher' }
        if ($ready -and (Confirm-Upgrade "Fast-forward $path ($($info.Branch)) to $($info.Upstream) ($($info.Behind) new commits)?")) {
            if (Invoke-FastForward $path $info.Upstream) {
                Out-Text "  Launcher fast-forwarded to $($info.Upstream); reinstalling the installed launcher."
                Install-LauncherFromRepo
                $reinstalled = $true
            }
        }
    }
    # Drift check always runs, unless the fast-forward just reinstalled.
    if (-not $reinstalled -and (Test-LauncherDrift)) {
        if ($CheckOnly) {
            Out-Text '  Installed launcher differs from the repo (run without --check-only to reinstall).' -Color Yellow
        } elseif (Confirm-Upgrade 'Installed launcher differs from the repo. Reinstall basalt.ps1 and basalt.cmd from the repo?') {
            Install-LauncherFromRepo
        }
    }
}

function Get-RebuildNeeded {
    # 'rebuild' when the new commits touch C++/CUDA or build files, 'restart'
    # when they touch only the Python server, 'none' otherwise.
    param([string[]]$ChangedPaths)
    foreach ($p in $ChangedPaths) {
        if ($p -match '^(src|include|cmake)/' -or $p -eq 'CMakeLists.txt') { return 'rebuild' }
    }
    foreach ($p in $ChangedPaths) {
        if ($p -match '^serve/') { return 'restart' }
    }
    return 'none'
}

function Get-BuildJobCount {
    # At most 75% of the logical threads, always leaving at least 2 free
    # (minimum 1) so the machine stays usable while it builds.
    $threads = [Environment]::ProcessorCount
    return [Math]::Max(1, [Math]::Min($threads - 2, [Math]::Floor($threads * 0.75)))
}

function Get-VsDevCmdPath {
    $vswhere = Join-Path "${env:ProgramFiles(x86)}" 'Microsoft Visual Studio\Installer\vswhere.exe'
    if (Test-Path -LiteralPath $vswhere -PathType Leaf) {
        $install = & $vswhere -latest -products * -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath 2>$null
        if ($install -and (Test-Path -LiteralPath (Join-Path $install 'Common7\Tools\VsDevCmd.bat') -PathType Leaf)) {
            return Join-Path $install 'Common7\Tools\VsDevCmd.bat'
        }
    }
    $fallback = 'C:\Program Files (x86)\Microsoft Visual Studio\2022\BuildTools\Common7\Tools\VsDevCmd.bat'
    if (Test-Path -LiteralPath $fallback -PathType Leaf) { return $fallback }
    return $null
}

function Get-ConfigureFlags {
    # Configure flags for the rebuild block: from build/CMakeCache.txt when
    # present, else the defaults (Release, sm_86, all models).
    param([string]$Repo)
    $flags = @{ BuildType = 'Release'; Cc = '86'; Models = 'all' }
    $cache = Join-Path $Repo 'build\CMakeCache.txt'
    if (Test-Path -LiteralPath $cache -PathType Leaf) {
        $text = Get-Content -LiteralPath $cache -Raw
        if ($text -match '(?m)^CMAKE_BUILD_TYPE:[^=]*=(.+)$') { $flags.BuildType = $Matches[1].Trim() }
        if ($text -match '(?m)^CMAKE_CUDA_ARCHITECTURES:[^=]*=(.+)$') { $flags.Cc = $Matches[1].Trim() }
        if ($text -match '(?m)^BASALT_MODELS:[^=]*=(.+)$') { $flags.Models = $Matches[1].Trim() }
    }
    return $flags
}

function Get-RebuildLines {
    # The copy-pasteable rebuild block as lines (cd, VS environment,
    # configure, build, restart hints), so callers and tests can inspect
    # it without capturing display output.
    param([string]$Repo)
    $lines = @('', 'Rebuild needed:', "  cd $Repo")
    $vs = Get-VsDevCmdPath
    if ($null -ne $vs) {
        $lines += '  $vs = "' + $vs + '"'
        $lines += '  cmd /c "`"$vs`" -arch=amd64 -host_arch=amd64 >nul && set" | ForEach-Object {'
        $lines += '      if ($_ -match ''^([^=]+)=(.*)$'') { Set-Item -Path "env:$($Matches[1])" -Value $Matches[2] }'
        $lines += '  }'
    } else {
        $lines += '  (open a Developer PowerShell for VS 2022 instead - Ninja needs the Visual Studio environment)'
    }
    $flags = Get-ConfigureFlags $Repo
    $lines += "  cmake -S . -B build -G Ninja -DCMAKE_BUILD_TYPE=$($flags.BuildType) -DCMAKE_CUDA_ARCHITECTURES=$($flags.Cc) `"-DBASALT_MODELS=$($flags.Models)`""
    $lines += "  cmake --build build -j$(Get-BuildJobCount)"
    $lines += '  (stop the server first - Windows locks bin\basalt.exe while it is running)'
    if (Test-Path -LiteralPath $ServerFile -PathType Leaf) {
        try {
            $state = Get-Content -LiteralPath $ServerFile -Raw | ConvertFrom-Json
            $file = Split-Path -Leaf ([string]$state.config)
            if ($file) {
                $lines += '  Restart with the previous config:'
                $lines += '  basalt stop'
                $lines += "  basalt default $file"
                $lines += '  basalt start'
            }
        } catch { }
    }
    return $lines
}

function Get-RebuildCommands {
    param([string]$Repo)
    foreach ($line in (Get-RebuildLines $Repo)) { Out-Text $line }
}

function Show-EngineUpgradeHint {
    param([string]$Need)
    switch ($Need) {
        'rebuild' { Get-RebuildCommands $Repo }
        'restart' { Out-Text '  No rebuild needed - restart the server to pick up the Python-side changes.' -Color Yellow }
        default { Out-Text '  No rebuild or restart needed.' -Color Green }
    }
}

function Invoke-EngineUpgrade {
    param([switch]$CheckOnly)
    $info = Get-RepoUpgradeInfo $Repo 'Engine'
    if ($null -eq $info) { return }
    if (-not (Show-UpgradeStatus 'Engine' $info $Repo)) { return }
    $old = (Invoke-Git $Repo @('rev-parse', 'HEAD')).Output[0]
    $need = Get-RebuildNeeded @((Invoke-Git $Repo @('diff', '--name-only', "$old..$($info.Upstream)")).Output)
    if ($CheckOnly) { Show-EngineUpgradeHint $need; return }
    $ready = $true
    if (-not (Test-CleanTree $Repo)) { $ready = Resolve-DirtyTree $Repo 'Engine' }
    if (-not $ready) { Show-EngineUpgradeHint $need; return }
    if (-not (Confirm-Upgrade "Fast-forward $Repo ($($info.Branch)) to $($info.Upstream) ($($info.Behind) new commits)?")) { return }
    if (-not (Invoke-FastForward $Repo $info.Upstream)) { return }
    Show-EngineUpgradeHint $need
}

function Invoke-Upgrade {
    param([switch]$CheckOnly)
    if (-not (Get-Command git -ErrorAction SilentlyContinue)) {
        Fail 'basalt upgrade needs git on PATH.'
    }
    Invoke-LauncherUpgrade -CheckOnly:$CheckOnly
    Invoke-EngineUpgrade -CheckOnly:$CheckOnly
}

function Show-Usage {
    param([object[]]$Profiles)
    function Row { param([string]$Cmd, [string]$Desc) if ($script:UseColor) { Out-Segment '  ' -Color DarkGray; Out-Segment $Cmd.PadRight(46) -Color Cyan; Out-Segment $Desc -Color DarkGray; Write-Host '' } else { Out-Text ("  {0}{1}" -f $Cmd.PadRight(46), $Desc) } }
    Out-Header 'Basalt launcher'
    Out-Dim 'Pick a config by model + context, or start the saved default.'
    Out-Text ''
    Out-Header 'Usage:'
    Row 'basalt <model...> <context> [args...]' 'run serve in the foreground'
    Row 'basalt start [<model...> <context>]' 'start detached (saved default if omitted)'
    Row 'basalt stop' 'stop the detached server'
    Row 'basalt status' 'show the detached server and its health'
    Row 'basalt default [<model...> <context>]' 'show or set the default for start'
    Row 'basalt default <file>.json | --clear' 'set default by file name, or clear it'
    Row 'basalt list' 'list configs and pick one to run (Esc cancels)'
    Row 'basalt upgrade [--check-only]' 'check for new commits, summarize, fast-forward if wanted'
    Row 'basalt help' 'show this help'
    Row 'basalt <engine args...>' 'pass through to bin\basalt.exe (serve, generate, --version, ...)'
    Out-Text ''
    Out-Header 'Model order is the gpu order:'
    Row 'basalt start muse qwen4 400k' 'dual: muse on gpu 0, qwen4 on gpu 1'
    Row 'basalt start qwen4 muse 400k' 'dual: qwen4 on gpu 0, muse on gpu 1'
    Row 'basalt start qwen4 400k' 'single model (pin pack/gpu: qwen4-nvfp4@1)'
    Row 'basalt start qwen4-nvfp4 400k' 'Qwen4 NVFP4 pack (qwen4-q4kxl is the Q4_K_XL pack)'
    Out-Text ''
    Out-Header 'Examples:'
    Row 'basalt start' 'start the saved default'
    Row 'basalt start qwen4 400k --port 8091' 'start qwen4 on another port'
    Row 'basalt status' ''
    Row 'basalt stop' ''
    Row 'basalt muse qwen4 400k --port 8091' 'foreground, on another port'
    Out-Text ''
    $d = Read-Default
    if ($null -eq $d) { Out-Warn 'Default: (not set; run: basalt default <model...> <context>)' }
    else {
        $found = @($Profiles | Where-Object { $_.FileName -ieq [string]$d.config })
        if ($found.Count -ge 1) { Out-Success ("Default: {0}  ->  configs\{1}" -f (Format-ProfileLabel $found[0]), $found[0].FileName) }
        else { Out-Warn ("Default: configs\{0} (missing)" -f $d.config) }
    }
    Out-Dim "Repo:    $Repo"
    Out-Dim "Configs: $ConfigDir"
    Out-Text ''
    Show-ConfigProfiles -Profiles $Profiles
}

# Dispatch only when run as a script; dot-sourcing (`. .\basalt.ps1`) loads
# the functions for tests without running a command.
if ($MyInvocation.InvocationName -ne '.') {
$cli = @($args)
if ($cli.Count -eq 0) {
    Show-Usage -Profiles @(Get-ConfigProfiles @(Get-ConfigEntries))
    exit 0
}
$first = [string]$cli[0]
$firstLower = $first.ToLowerInvariant()
if ($firstLower -eq 'list' -or $firstLower -eq 'ls') {
    if ($cli.Count -gt 2 -or ($cli.Count -eq 2 -and @('--pick', '-p') -notcontains ([string]$cli[1]).ToLowerInvariant())) {
        Fail 'Usage: basalt list [--pick]' @('Available configs:') + @(Get-ConfigLines @(Get-ConfigProfiles @(Get-ConfigEntries)))
    }
    $force = ($cli.Count -eq 2 -and @('--pick', '-p') -contains ([string]$cli[1]).ToLowerInvariant())
    Show-RunningServerNote
    Show-ProfilePicker -Profiles @(Get-ConfigProfiles @(Get-ConfigEntries)) -Force:$force
    exit 0
}
if ($firstLower -eq 'help' -or $firstLower -eq '-h' -or $firstLower -eq '--help') {
    Show-Usage -Profiles @(Get-ConfigProfiles @(Get-ConfigEntries))
    exit 0
}

if ($firstLower -eq 'default') {
    $profiles = @(Get-ConfigProfiles @(Get-ConfigEntries))
    if ($cli.Count -eq 2 -and (([string]$cli[1]).ToLowerInvariant() -eq '--help' -or ([string]$cli[1]).ToLowerInvariant() -eq '-h')) {
        Show-Usage -Profiles $profiles
        exit 0
    }
    if ($cli.Count -eq 1) {
        $d = Read-Default
        if ($null -eq $d) { Out-Warn 'No default config set.' }
        else {
            $found = @($profiles | Where-Object { $_.FileName -ieq [string]$d.config })
            if ($found.Count -ge 1) { Out-Success ("Default: {0}  ->  configs\{1}" -f (Format-ProfileLabel $found[0]), $found[0].FileName) }
            else { Out-Warn ("Default: configs\{0} (missing)" -f $d.config) }
        }
        exit 0
    }
    if ($cli.Count -eq 2 -and ([string]$cli[1]).ToLowerInvariant() -eq '--clear') {
        if (Test-Path -LiteralPath $DefaultFile -PathType Leaf) { Remove-Item -LiteralPath $DefaultFile -Force }
        Out-Dim 'Default config cleared.'
        exit 0
    }
    if ($cli.Count -eq 2 -and ([string]$cli[1]).ToLowerInvariant() -like '*.json') {
        # by file name, as a fallback when model order does not say it
        $file = [string]$cli[1]
        $found = @($profiles | Where-Object { $_.FileName -ieq $file })
        if ($found.Count -lt 1) { Fail "No such config: configs\$file." @('Available configs:') + @(Get-ConfigLines $profiles) }
        Ensure-StateDir
        $d = [ordered]@{ config = $found[0].FileName; model = $found[0].Models[0]; context = $found[0].Context }
        ($d | ConvertTo-Json) | Set-Content -LiteralPath $DefaultFile -Encoding UTF8
        Out-Success ("Default set to {0}  ->  configs\{1}" -f (Format-ProfileLabel $found[0]), $found[0].FileName)
        exit 0
    }
    if ($cli.Count -lt 3) {
        $lines = @("Usage: basalt default <model...> <context> | basalt default <file>.json | basalt default | basalt default --clear", '', 'Available configs:') + @(Get-ConfigLines $profiles)
        Fail 'Invalid arguments for basalt default.' $lines
    }
    $target = Resolve-ConfigProfile -ModelTokens @($cli[1..($cli.Count - 2)]) -ContextArg ([string]$cli[-1]) -Profiles $profiles
    Ensure-StateDir
    $d = [ordered]@{ config = $target.FileName; model = $target.ModelKey; context = $target.Context }
    ($d | ConvertTo-Json) | Set-Content -LiteralPath $DefaultFile -Encoding UTF8
    Out-Success ("Default set to {0}  ->  configs\{1}" -f (Format-ProfileLabel (@($profiles | Where-Object { $_.FileName -ieq $target.FileName }))[0]), $target.FileName)
    exit 0
}

if ($firstLower -eq 'start') {
    $profiles = @(Get-ConfigProfiles @(Get-ConfigEntries))
    if ($cli.Count -eq 2 -and (([string]$cli[1]).ToLowerInvariant() -eq '--help' -or ([string]$cli[1]).ToLowerInvariant() -eq '-h')) {
        Show-Usage -Profiles $profiles
        exit 0
    }
    $rest = @()
    if ($cli.Count -gt 1) { $rest = @($cli[1..($cli.Count - 1)]) }
    if ($rest.Count -eq 0) {
        $target = Resolve-DefaultTarget $profiles
        $serveArgs = @()
    } elseif (([string]$rest[0]).StartsWith('-')) {
        $target = Resolve-DefaultTarget $profiles
        $serveArgs = @($rest)
    } else {
        $ctxIdx = -1
        for ($k = 0; $k -lt $rest.Count; $k++) {
            if ($null -ne (ConvertTo-ContextTokens ([string]$rest[$k]))) { $ctxIdx = $k; break }
        }
        if ($ctxIdx -lt 1) {
            $lines = @('Available configs:') + @(Get-ConfigLines $profiles)
            Fail "Missing context. Use: basalt start <model...> <context> (e.g. basalt start muse qwen4 400k)" $lines
        }
        $target = Resolve-ConfigProfile -ModelTokens @($rest[0..($ctxIdx - 1)]) -ContextArg ([string]$rest[$ctxIdx]) -Profiles $profiles
        if ($rest.Count -gt $ctxIdx + 1) { $serveArgs = @($rest[($ctxIdx + 1)..($rest.Count - 1)]) } else { $serveArgs = @() }
    }
    if (-not (Test-Path -LiteralPath $Exe -PathType Leaf)) { Fail "basalt.exe not found at $Exe" }
    Start-Server $target $serveArgs
    exit 0
}

if ($firstLower -eq 'stop') {
    if ($cli.Count -gt 1) {
        if ($cli.Count -eq 2 -and (([string]$cli[1]).ToLowerInvariant() -eq '--help' -or ([string]$cli[1]).ToLowerInvariant() -eq '-h')) {
            Show-Usage -Profiles @(Get-ConfigProfiles @(Get-ConfigEntries))
            exit 0
        }
        Fail 'Usage: basalt stop'
    }
    Stop-Server
    exit 0
}

if ($firstLower -eq 'status') {
    if ($cli.Count -gt 1) {
        if ($cli.Count -eq 2 -and (([string]$cli[1]).ToLowerInvariant() -eq '--help' -or ([string]$cli[1]).ToLowerInvariant() -eq '-h')) {
            Show-Usage -Profiles @(Get-ConfigProfiles @(Get-ConfigEntries))
            exit 0
        }
        Fail 'Usage: basalt status'
    }
    Show-Status
    exit 0
}

if ($firstLower -eq 'upgrade') {
    if ($cli.Count -gt 2 -or ($cli.Count -eq 2 -and @('--check-only', '--help', '-h') -notcontains ([string]$cli[1]).ToLowerInvariant())) {
        Fail 'Usage: basalt upgrade [--check-only]' @()
    }
    if ($cli.Count -eq 2 -and @('--help', '-h') -contains ([string]$cli[1]).ToLowerInvariant()) {
        Show-Usage -Profiles @(Get-ConfigProfiles @(Get-ConfigEntries))
        exit 0
    }
    Invoke-Upgrade -CheckOnly:($cli.Count -eq 2 -and ([string]$cli[1]).ToLowerInvariant() -eq '--check-only')
    exit 0
}

if ($firstLower -eq 'serve' -or $firstLower -eq 'generate' -or $first.StartsWith('-')) {
    Invoke-Engine ([string[]]$cli)
}

# Foreground: <model...> <context> [args...]; the context is the first
# argument that parses as a token count, so a dual takes two models.
$profiles = @(Get-ConfigProfiles @(Get-ConfigEntries))
$ctxIdx = -1
for ($k = 1; $k -lt $cli.Count; $k++) {
    if ($null -ne (ConvertTo-ContextTokens ([string]$cli[$k]))) { $ctxIdx = $k; break }
}
if ($ctxIdx -lt 1) {
    $lines = @('Available configs:') + @(Get-ConfigLines $profiles)
    Fail "Missing model or context. Use: basalt <model...> <context> (e.g. basalt muse qwen4 400k)" $lines
}
$target = Resolve-ConfigProfile -ModelTokens @($cli[0..($ctxIdx - 1)]) -ContextArg ([string]$cli[$ctxIdx]) -Profiles $profiles
$rest = @()
if ($cli.Count -gt $ctxIdx + 1) { $rest = @($cli[($ctxIdx + 1)..($cli.Count - 1)]) }
$argList = @('serve', '--config', $target.FullName) + @($rest)
Invoke-Engine ([string[]]$argList)
}
