# Unit tests for the launcher's pure functions, loaded by dot-sourcing
# basalt.ps1 (the dispatch is guarded, so no command runs).
# Run: powershell -NoProfile -File tests\test-pure-functions.ps1
$ErrorActionPreference = 'Stop'
$LauncherRoot = Split-Path -Parent $PSScriptRoot
. (Join-Path $LauncherRoot 'basalt.ps1')
$failures = 0

function Assert($Ok, $Name) {
    if ($Ok) { Write-Host "PASS: $Name" } else { Write-Host "FAIL: $Name"; $script:failures++ }
}

# ConvertTo-ContextTokens
Assert ((ConvertTo-ContextTokens '400k') -eq 400000) '400k -> 400000'
Assert ((ConvertTo-ContextTokens '256ki') -eq 262144) '256ki -> 262144'
Assert ((ConvertTo-ContextTokens '0.4m') -eq 400000) '0.4m -> 400000'
Assert ((ConvertTo-ContextTokens '1mi') -eq 1048576) '1mi -> 1048576'
Assert ((ConvertTo-ContextTokens '390625') -eq 390625) 'plain integer passes through'
Assert ($null -eq (ConvertTo-ContextTokens 'bogus')) 'invalid context -> null'
Assert ($null -eq (ConvertTo-ContextTokens '1.5')) 'bare decimal -> null'
Assert ($null -eq (ConvertTo-ContextTokens '0')) 'zero -> null'
Assert ($null -eq (ConvertTo-ContextTokens $null)) 'null -> null'

# Format-Context
Assert ((Format-Context 400000) -eq '400k') '400000 formats as 400k'
Assert ((Format-Context 262144) -eq '256ki') '262144 formats as 256ki'
Assert ((Format-Context 390625) -eq '390625') '390625 stays plain'

# Normalize-PackKey
Assert ((Normalize-PackKey 'UD-Q4_K_XL') -eq 'q4kxl') 'UD-Q4_K_XL -> q4kxl'
Assert ((Normalize-PackKey 'Q4_K_XL') -eq 'q4kxl') 'Q4_K_XL -> q4kxl (UD dropped)'
Assert ((Normalize-PackKey 'NVFP4') -eq 'nvfp4') 'NVFP4 -> nvfp4'
Assert ((Normalize-PackKey '') -eq '') 'empty -> empty'

# Format-ModelName
$entry = [pscustomobject]@{ ModelKey = 'qwen4'; Uncensored = $true; Pack = 'nvfp4'; Gpu = '1' }
Assert ((Format-ModelName $entry) -eq 'qwen4 uncensored nvfp4') 'model name: key + uncensored + pack'
Assert ((Format-ModelName $entry -IncludeGpu) -eq 'qwen4 uncensored nvfp4 gpu1') 'model name: -IncludeGpu appends gpu'
$bare = [pscustomobject]@{ ModelKey = 'muse'; Uncensored = $false; Pack = ''; Gpu = '' }
Assert ((Format-ModelName $bare -IncludeGpu) -eq 'muse') 'model name: bare entry stays bare'

# Get-RebuildNeeded
Assert ((Get-RebuildNeeded @('src/foo.cpp')) -eq 'rebuild') 'src/ -> rebuild'
Assert ((Get-RebuildNeeded @('include/x.hpp', 'docs/a.md')) -eq 'rebuild') 'include/ -> rebuild'
Assert ((Get-RebuildNeeded @('CMakeLists.txt')) -eq 'rebuild') 'CMakeLists.txt -> rebuild'
Assert ((Get-RebuildNeeded @('cmake/Foo.cmake')) -eq 'rebuild') 'cmake/ -> rebuild'
Assert ((Get-RebuildNeeded @('serve/api.py')) -eq 'restart') 'serve/ only -> restart'
Assert ((Get-RebuildNeeded @('SERVE/api.py')) -eq 'restart') 'serve/ match is case-insensitive'
Assert ((Get-RebuildNeeded @('src/a.cpp', 'serve/b.py')) -eq 'rebuild') 'rebuild beats restart'
Assert ((Get-RebuildNeeded @('docs/a.md')) -eq 'none') 'docs only -> none'
Assert ((Get-RebuildNeeded @()) -eq 'none') 'no paths -> none'

# Get-BuildJobCount: max(1, min(N-2, floor(0.75*N)))
$threads = [Environment]::ProcessorCount
$expected = [Math]::Max(1, [Math]::Min($threads - 2, [Math]::Floor($threads * 0.75)))
Assert ((Get-BuildJobCount) -eq $expected) "build jobs follow the formula ($expected of $threads)"

# Get-ConfigureFlags
$tmp = Join-Path $env:TEMP ("basalt-flags-" + [guid]::NewGuid().ToString('N'))
try {
    $defaults = Get-ConfigureFlags $tmp
    Assert ($defaults.BuildType -eq 'Release' -and $defaults.Cc -eq '86' -and $defaults.Models -eq 'all') 'no CMakeCache: defaults Release/86/all'
    $buildDir = Join-Path $tmp 'build'
    New-Item -ItemType Directory -Path $buildDir -Force | Out-Null
    @('CMAKE_BUILD_TYPE:STRING=Release', 'CMAKE_CUDA_ARCHITECTURES:UNINITIALIZED=86', 'BASALT_MODELS:STRING=museglimmer;qwen4exp;mistral5') | Set-Content -LiteralPath (Join-Path $buildDir 'CMakeCache.txt') -Encoding UTF8
    $fromCache = Get-ConfigureFlags $tmp
    Assert ($fromCache.BuildType -eq 'Release' -and $fromCache.Cc -eq '86' -and $fromCache.Models -eq 'museglimmer;qwen4exp;mistral5') 'CMakeCache flags are read'
} finally {
    Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
}

if ($failures -gt 0) { Write-Host "$failures assertion(s) failed"; exit 1 }
Write-Host 'All pure-function assertions passed'
exit 0
