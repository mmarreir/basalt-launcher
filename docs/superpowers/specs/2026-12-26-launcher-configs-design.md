# Launcher-owned configs: design

Date: 2026-12-26
Status: approved by owner (2026-12-26)

## Intent

Config files currently live only in a personal fork branch of Basalt-Ampere
(`qwen4-nvfp4-400k`), so every upstream sync is a merge instead of a
fast-forward. Move the canonical configs into this launcher repo, have the
launcher materialise them into `<repo>\configs\` where `basalt.exe` expects
them, and track `dunkman/ampere-sm86` directly in the engine checkout.

## Findings that constrain the design

- The launcher derives the engine repo from its own location
  (`tools\basalt\..\..`) and scans `<repo>\configs\*.json`; it passes the
  config's absolute path to `bin\basalt.exe serve --config`.
- Configs reference packs relatively (`"../models/…"`), which only resolves
  from `<repo>\configs\`. The engine checkout is therefore the only place
  configs may *live at runtime*.
- The server writes `<config>.totals*.json` next to configs at runtime.
  `Get-ConfigEntries` already filters those out.
- Upstream `dunkman/ampere-sm86` tracks no `configs/`, `bench/`, or
  `tools/basalt/` files. `INSTALL.md` already treats the installed launcher
  copy as a copy, not tracked engine content.
- Symlinks/junctions for `configs\` are rejected: file symlinks need
  privilege on Windows, and a junction would route runtime `.totals.json`
  writes into this repo, dirtying it.

## Approaches considered

1. **Copy on demand (chosen).** The launcher syncs `*.json` from a canonical
   source into `<repo>\configs\` before anything enumerates configs. Only
   missing or hash-changed files are copied; files present in the destination
   but absent from the source are never deleted. No privileges needed, works
   for any install layout, and runtime writes stay in the engine checkout.
2. Junction/symlink `<repo>\configs` to the launcher repo. Rejected: privilege
   and `.totals.json` pollution (above), plus the folder must not pre-exist.
3. Keep configs untracked-local in the engine checkout, backup elsewhere.
   Rejected by the owner: no single tracked home, and the launcher cannot
   work for anyone else without them.

## Design

### Source resolution (first hit wins)

1. `$env:BASALT_CONFIGS` — explicit directory of `*.json` configs.
2. `<script dir>\configs\` — bundled configs installed alongside
   `basalt.ps1` (the portable path for anyone who installs the launcher).
3. `<parent of engine repo>\basalt-launcher\configs\` — dev layout where the
   two checkouts sit side by side.

If no source exists, the launcher uses whatever is already in
`<repo>\configs\` and warns once per invocation.

### `Sync-Configs`

- Called before every config enumeration: `list`, `start`, `default`,
  foreground runs, `help`, and bare invocation.
- Creates `<repo>\configs\` if missing; copies only when the destination is
  missing or its SHA-256 differs from the source.
- Never deletes destination files; never touches `*.totals*.json`.
- Idempotent and quiet on a no-op run (no output when nothing changed).

### Repository changes

- `basalt-launcher/configs/`: the seven current configs (dual Muse/Qwen
  400k both GPU orders, Muse single GPU0/GPU1 400k, Qwen4 NVFP4 GPU1
  400k, Mistral 5 350k single and peer), including the pending uncommitted
  `alias` edits.
- The installed `Basalt-Ampere\tools\basalt\basalt.ps1` (897 lines, with
  colour helpers and pack disambiguation) becomes the canonical
  `basalt-launcher\basalt.ps1`; the stale 641-line repo copy is replaced.
  `basalt.cmd` is checked the same way.
- `README.md` / `INSTALL.md`: install step now also copies `configs\` into
  `<checkout>\tools\basalt\`; document `Sync-Configs` and `BASALT_CONFIGS`.

### Engine checkout reorg

- `git rm --cached -r configs bench tools/basalt` in Basalt-Ampere; files
  stay on disk. Add `configs/`, `bench/`, `tools/basalt/` to
  `.git/info/exclude` (local only, following the existing `.basalt-state/`
  precedent). `bench/` stays untracked-local, not moved into the launcher
  repo.
- Install the launcher from the launcher repo into
  `Basalt-Ampere\tools\basalt\` (scripts + `configs\`).
- Save a backup branch at the old `qwen4-nvfp4-400k` tip, then reset local
  `ampere-sm86` to `dunkman/ampere-sm86` with upstream set to
  `dunkman/ampere-sm86`, and delete `qwen4-nvfp4-400k`. This drops the
  `dc40b3ace` sampler cleanup (the sole merge conflict) and all config
  commits — both superseded.
- The running server is never stopped during this reorg; the new binary is
  not built here. A subsequent pull + rebuild is a fast-forward.

## Non-goals

- No engine (`bin\basalt.exe`) changes or rebuild.
- No change to config schema, launcher CLI surface, or start/stop behaviour.
- No relocation of `bench/` into the launcher repo.

## Verification

- Fake-repo smoke test: copy the launcher into a scratch repo layout, run
  `list` with no `configs\` present; assert configs materialise and the
  profiles print. Run again; assert no files are rewritten.
- `basalt list` and `basalt help` against the real checkout (server keeps
  running); assert the seven profiles appear and `git status` stays clean.
- `git status` in Basalt-Ampere shows no tracked `configs/`, `bench/`, or
  `tools/basalt/`; `configs/` on disk matches the launcher repo copy.
- `git rev-list --left-right --count dunkman/ampere-sm86...ampere-sm86`
  is `0 0`.
