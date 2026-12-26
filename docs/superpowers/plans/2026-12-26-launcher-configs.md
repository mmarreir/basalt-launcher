# Launcher-Owned Configs Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Move the seven serve configs into the `basalt-launcher` repo, have the launcher materialise them into `<repo>\configs\` on demand, and track `dunkman/ampere-sm86` directly in the engine checkout so upstream syncs fast-forward.

**Architecture:** `basalt-launcher` is the single source of truth for the launcher scripts and `configs/`. The installed copy in `<checkout>\tools\basalt\` bundles `configs/` next to `basalt.ps1`; a new `Sync-Configs` function inside `Get-ConfigEntries` copies missing or hash-changed `*.json` into `<repo>\configs\` before any enumeration. The engine checkout drops its tracked `configs/`, `bench/`, and `tools/basalt/` (files stay on disk, excluded locally) and resets to `dunkman/ampere-sm86`.

**Tech Stack:** PowerShell 5.1/7 (`basalt.ps1`), git.

**Spec:** `docs/superpowers/specs/2026-12-26-launcher-configs-design.md` (in this repo)

## Global Constraints

- The running server (`http://127.0.0.1:8080`) must never be stopped by this work; no `basalt stop`, no `basalt start`, no rebuild of `bin\basalt.exe`.
- Configs must end up byte-identical to the current `Basalt-Ampere\configs\` files on disk, including the uncommitted `alias` edits in the two dual configs.
- `Sync-Configs` never deletes destination files and never touches `*.totals*.json`.
- Source resolution order: `$env:BASALT_CONFIGS`, then `<script dir>\configs\`, then `<parent of engine repo>\basalt-launcher\configs\`.
- No amends, no force-pushes. Commits are by explicit path only.

## Review Focus

- A stale `.totals.json` or local experiment config in `<repo>\configs\` must survive every sync (never deleted).
- A config edited in the launcher repo but not yet re-synced must not silently overwrite a newer local edit without a hash check (hash-gated copy only).
- Running the launcher from a PATH shim (`basalt-forwarder.ps1`) must still find the bundled configs next to the installed script, not next to the shim.
- If the source directory exists but contains no `*.json`, treat it as no source (fall back to destination, warn only when destination is missing/empty).
- Resetting `ampere-sm86` must not delete `tools/basalt/`, `configs/`, or `bench/` from disk (untrack before checkout).

---

### Task 1: Promote the installed launcher to canonical and add `Sync-Configs`

**Files:**
- Modify: `basalt.ps1` (launcher repo, replace the stale 641-line copy with the installed 897-line version, then add sync)
- Create: `tests/test-sync-configs.ps1` (fake-repo smoke test, run with `powershell -NoProfile -File tests\test-sync-configs.ps1`)

**Interfaces:**
- Produces: `Sync-Configs` (no params, no return). Resolves source in the order above, creates `$ConfigDir` if missing, copies `*.json` whose destination is missing or SHA-256 differs, warns via `Out-Warn` only when no source exists and `$ConfigDir` is missing or has no `*.json`.
- Consumes: `$Here`, `$Repo`, `$ConfigDir` (existing top-of-file variables).
- `Get-ConfigEntries` calls `Sync-Configs` as its first statement, so every command that enumerates configs syncs first.

- [ ] **Step 1: Copy the installed launcher over the stale repo copy**

```powershell
Copy-Item "C:\Users\pc\Documents\GitHub\Basalt-Ampere\tools\basalt\basalt.ps1" `
          "C:\Users\pc\Documents\GitHub\basalt-launcher\basalt.ps1" -Force
Copy-Item "C:\Users\pc\Documents\GitHub\Basalt-Ampere\tools\basalt\basalt.cmd" `
          "C:\Users\pc\Documents\GitHub\basalt-launcher\basalt.cmd" -Force
git diff --stat -- basalt.ps1 basalt.cmd
```

Expected: `basalt.ps1` grows from 641 to 897 lines; `basalt.cmd` diff shown (confirm it is only the installed version's current state).

- [ ] **Step 2: Write the failing sync test**

`tests/test-sync-configs.ps1` builds a scratch layout under
`$env:TEMP\basalt-launcher-sync-test\<guid>\`: `repo\tools\basalt\` (copy of
`basalt.ps1` + a `configs\` dir with two fixture JSONs: one dual 400k config,
one single 400k config), `repo\bin\` (empty). It runs
`powershell -NoProfile -File repo\tools\basalt\basalt.ps1 list` and asserts:

1. `repo\configs\` now contains both fixture JSONs, byte-identical to source.
2. `list` output contains both profile labels.
3. Second run: destination file mtimes/hashes unchanged (no rewrite).
4. Editing the source fixture (change `max-context`) and re-running updates
   the destination.
5. A destination-only `local-only.json` and a `dual-….totals.json` survive
   all runs untouched.
6. With `BASALT_CONFIGS` pointing at a third fixture dir, that source wins
   over the bundled one.
7. With no source at all (remove bundled `configs\`, set `BASALT_CONFIGS`
   empty, no sibling `basalt-launcher`), `list` still works from an existing
   populated `repo\configs\` (no crash).

The script exits 0 only if all seven assertions pass, else prints FAIL lines
and exits 1. Fixture JSONs use `"model": "../models/Fake-1B-NVFP4.basalt"`,
`"max-context": 400000`, `"gpu": "0"`.

- [ ] **Step 3: Run the test to verify it fails**

Run: `powershell -NoProfile -File tests\test-sync-configs.ps1`
Expected: FAIL — `repo\configs\` is not created / no profiles listed (the
current script only reads `$Repo\configs`).

- [ ] **Step 4: Implement `Resolve-ConfigSource` and `Sync-Configs`**

Add after `Fail` (or before `Get-ConfigEntries`, after the colour helpers):

```powershell
function Resolve-ConfigSource {
    if ($env:BASALT_CONFIGS -and (Test-Path -LiteralPath $env:BASALT_CONFIGS -PathType Container)) {
        if (@(Get-ChildItem -LiteralPath $env:BASALT_CONFIGS -Filter '*.json' -File).Count -gt 0) { return $env:BASALT_CONFIGS }
    }
    $bundled = Join-Path $Here 'configs'
    if ((Test-Path -LiteralPath $bundled -PathType Container) -and @(Get-ChildItem -LiteralPath $bundled -Filter '*.json' -File).Count -gt 0) { return $bundled }
    $sibling = Join-Path (Split-Path -Parent $Repo) 'basalt-launcher\configs'
    if ((Test-Path -LiteralPath $sibling -PathType Container) -and @(Get-ChildItem -LiteralPath $sibling -Filter '*.json' -File).Count -gt 0) { return $sibling }
    return $null
}

function Sync-Configs {
    $source = Resolve-ConfigSource
    if ($null -eq $source) {
        $have = (Test-Path -LiteralPath $ConfigDir -PathType Container) -and @(Get-ChildItem -LiteralPath $ConfigDir -Filter '*.json' -File -ErrorAction SilentlyContinue).Count -gt 0
        if (-not $have) { Out-Warn "No config source found (BASALT_CONFIGS, tools\basalt\configs, or ..\basalt-launcher\configs) and $ConfigDir is empty." }
        return
    }
    if (-not (Test-Path -LiteralPath $ConfigDir -PathType Container)) { New-Item -ItemType Directory -Path $ConfigDir -Force | Out-Null }
    foreach ($f in @(Get-ChildItem -LiteralPath $source -Filter '*.json' -File)) {
        $dest = Join-Path $ConfigDir $f.Name
        if (-not (Test-Path -LiteralPath $dest -PathType Leaf) -or
            (Get-FileHash -LiteralPath $f.FullName -Algorithm SHA256).Hash -ne (Get-FileHash -LiteralPath $dest -Algorithm SHA256).Hash) {
            Copy-Item -LiteralPath $f.FullName -Destination $dest -Force
        }
    }
}
```

Then make the first statement of `Get-ConfigEntries` be `Sync-Configs`.
Update the header comment (lines 1–2) to say configs are synced from the
launcher's `configs/` into `<repo>\configs`.

- [ ] **Step 5: Run the test to verify it passes**

Run: `powershell -NoProfile -File tests\test-sync-configs.ps1`
Expected: all seven assertions pass, exit 0.

- [ ] **Step 6: Commit**

```bash
git add basalt.ps1 basalt.cmd tests/test-sync-configs.ps1
git commit -m "launcher: sync configs from the launcher repo into <repo>\configs"
```

---

### Task 2: Move the seven configs into the launcher repo and update docs

**Files:**
- Create: `configs/*.json` (7 files, copied from `Basalt-Ampere\configs\` on disk)
- Modify: `README.md`, `INSTALL.md`

**Interfaces:**
- Consumes: the on-disk configs in `C:\Users\pc\Documents\GitHub\Basalt-Ampere\configs\` (including uncommitted `alias` edits).
- Produces: `configs/` as the canonical home; install copies `configs\` into `<checkout>\tools\basalt\`.

- [ ] **Step 1: Copy the configs and verify hashes match**

```powershell
New-Item -ItemType Directory -Path configs -Force | Out-Null
Get-ChildItem "C:\Users\pc\Documents\GitHub\Basalt-Ampere\configs\*.json" |
  Where-Object Name -notlike '*.totals*.json' |
  Copy-Item -Destination configs -Force
Get-ChildItem configs\*.json | Sort-Object Name | ForEach-Object {
  $h1 = (Get-FileHash $_.FullName).Hash
  $h2 = (Get-FileHash "C:\Users\pc\Documents\GitHub\Basalt-Ampere\configs\$($_.Name)").Hash
  "{0} {1}" -f $_.Name, ($h1 -eq $h2)
}
```

Expected: 7 files, all `True`. Confirm both dual configs contain `"alias"`.

- [ ] **Step 2: Update `INSTALL.md` and `README.md`**

- `INSTALL.md` step 1: copy `basalt.ps1`, `basalt.cmd`, `README.md`, **and
  `configs\`** into `<checkout>\tools\basalt\`. Add a paragraph: configs are
  tracked here; the launcher copies missing/changed ones into
  `<checkout>\configs\` on every run; set `BASALT_CONFIGS` to override the
  source; `<checkout>\configs\` is generated, do not track it in the engine
  checkout.
- `README.md`: add a "Configs" section listing the seven shipped configs and
  the sync behaviour (same words as INSTALL.md, shorter).

- [ ] **Step 3: Commit**

```bash
git add configs README.md INSTALL.md
git commit -m "configs: track the seven serve configs in the launcher repo"
```

---

### Task 3: Install the launcher into the engine checkout

**Files:**
- Modify (on disk, untracked after Task 4): `C:\Users\pc\Documents\GitHub\Basalt-Ampere\tools\basalt\`

- [ ] **Step 1: Copy scripts and configs from the launcher repo**

```powershell
Copy-Item "C:\Users\pc\Documents\GitHub\basalt-launcher\basalt.ps1" `
          "C:\Users\pc\Documents\GitHub\Basalt-Ampere\tools\basalt\basalt.ps1" -Force
Copy-Item "C:\Users\pc\Documents\GitHub\basalt-launcher\basalt.cmd" `
          "C:\Users\pc\Documents\GitHub\Basalt-Ampere\tools\basalt\basalt.cmd" -Force
Copy-Item "C:\Users\pc\Documents\GitHub\basalt-launcher\configs" `
          "C:\Users\pc\Documents\GitHub\Basalt-Ampere\tools\basalt\configs" -Recurse -Force
```

- [ ] **Step 2: Verify byte-identity and a working listing**

```powershell
(Get-FileHash "C:\Users\pc\Documents\GitHub\basalt-launcher\basalt.ps1").Hash -eq
  (Get-FileHash "C:\Users\pc\Documents\GitHub\Basalt-Ampere\tools\basalt\basalt.ps1").Hash
powershell -NoProfile -File "C:\Users\pc\Documents\GitHub\Basalt-Ampere\tools\basalt\basalt.ps1" list
```

Expected: `True`; `list` prints the seven profiles (dual Muse+Qwen 400k both
orders, Muse singles, Qwen4 NVFP4, Mistral 5 singles/peer). Server must
not be started or stopped by this step.

---

### Task 4: Untrack configs/bench/tools in Basalt-Ampere and track `dunkman/ampere-sm86`

**Files (engine repo):** index only — `configs/`, `bench/`, `tools/basalt/` leave git tracking; `.git/info/exclude` gains three entries.

- [ ] **Step 1: Backup the current branch tip**

```bash
git branch backup/pre-launcher-configs-2026-12-26 qwen4-nvfp4-400k
```

Expected: backup branch at `daaff3905`.

- [ ] **Step 2: Untrack (files stay on disk) and exclude locally**

```bash
git rm --cached -r -q configs bench tools/basalt
printf 'configs/\nbench/\ntools/basalt/\n' >> .git/info/exclude
git status -sb
```

Expected: `git status` shows only the two pre-existing untracked root files
(`basalt_config.json`, `basalt_config.totals.json`) and no staged deletions
of `configs/`/`bench/`/`tools/basalt/` content. Verify on disk:
`configs\dual-muse-gpu0-qwen4-gpu1-400k.json`,
`tools\basalt\configs\dual-muse-gpu0-qwen4-gpu1-400k.json`, and
`bench\FINDINGS.md` all still exist.

- [ ] **Step 3: Reset `ampere-sm86` to dunkman and switch to it**

```bash
git branch -f ampere-sm86 dunkman/ampere-sm86
git branch --set-upstream-to=dunkman/ampere-sm86 ampere-sm86
git checkout ampere-sm86
git branch -D qwen4-nvfp4-400k
```

Expected: checkout succeeds without deleting `configs/`, `bench/`, or
`tools/basalt/` from disk (they are untracked now). `git status -sb` shows
`## ampere-sm86...dunkman/ampere-sm86` with no ahead/behind.

- [ ] **Step 4: Verify the end state**

```bash
git rev-list --left-right --count dunkman/ampere-sm86...ampere-sm86
git status -sb
powershell -NoProfile -File tools\basalt\basalt.ps1 list
```

```powershell
try { (Invoke-RestMethod -Uri http://127.0.0.1:8080/health -TimeoutSec 5).loaded } catch { $_.Exception.Message }
```

Expected: `0 0`; clean status (except the two pre-existing untracked root
files); seven profiles listed; health `True` (server never stopped).
Hash-check `Basalt-Ampere\configs\*.json` against
`basalt-launcher\configs\*.json` — all equal.

- [ ] **Step 5: Record the reorg in the engine repo? No commit.**

This task changes only branch pointers and the index. Do not commit
anything in Basalt-Ampere; the launcher repo commits (Tasks 1–2) are the
record. If `git status` shows any tracked modification after checkout,
stop and report it instead of committing.
