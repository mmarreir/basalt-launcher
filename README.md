# Basalt launcher

Optional Windows helper around `bin\basalt.exe` and the JSON configs in `<repo>\configs`.
It derives the repo root from its own location, so no personal path is baked into the repo.

It is kept out of the Basalt repository because Basalt's CONTRIBUTING.md ships no run
scripts; this repo is its storage home. `INSTALL.md` covers installing it into a
checkout. MIT licensed, see `LICENSE`.

## Model pack

The pack this setup serves, Qwen4-35B-A3B UD-Q4_K_XL for Basalt (Apache-2.0, runs on
Ampere and newer), is hosted at
<https://huggingface.co/marcelo25/Qwen4-35B-A3B-Basalt-Ampere>.

## Setup

Either call it from the repo:

```powershell
tools\basalt\basalt.cmd list
```

or add `<repo>\tools\basalt` to `PATH` so `basalt` works from any directory
(PowerShell uses `basalt.ps1`, cmd uses `basalt.cmd`). A personal shim outside
the repo only needs to forward to `<repo>\tools\basalt\basalt.ps1`.

## Commands

```text
basalt <model> <context> [args...]      run serve in the foreground with the matching config
basalt start [model context] [args...]  start the server detached (saved default if omitted)
basalt stop                             stop the server started by basalt start
basalt status                           show the started server and its health
basalt default [model context|--clear]  show or set the default config for start
basalt list                             list available configs
basalt upgrade [--check-only]           check for new commits, summarize, fast-forward if wanted
basalt help                             show help
basalt <engine args...>                 pass through to bin\basalt.exe (serve, generate, --version, ...)
```

Examples:

```powershell
basalt default qwen4 400k
basalt start --port 8091
basalt status
basalt stop
basalt qwen4 400k --port 8091
```

## Configs

The canonical configs live in this repo under `configs/` and are tracked here.
On every run, the launcher syncs missing or changed `*.json` files from its
config source into `<repo>\configs\` (where `basalt.exe` expects them and
their `../models/…` paths resolve). The source is, first hit wins:
`$env:BASALT_CONFIGS`, then a `basalt-launcher\configs\` checkout beside the
engine repo, then the `configs\` bundled next to `basalt.ps1` (fallback only
for installs with no adjacent repo). The checkout is the unique source of
truth, so the bundled copy never shadows it. Sync never deletes files in
`<repo>\configs\` and never touches the server's `*.totals*.json` writes, but
a same-name file there is regenerated from the source. Edit configs here,
not in the engine checkout.

Shipped configs: Muse Glimmer 400k (GPU 0 and GPU 1), Qwen4 NVFP4 400k
(GPU 1), dual Muse+Qwen 400k in both GPU orders, and Mistral 5 Nano 350k
(single GPU 1 and GPU 1 + GPU 0 peer).

## Upgrade

`basalt upgrade` checks the launcher repo and the engine checkout for new
commits on their current branch's upstream, fetches only that upstream's
remote, and summarizes what is new. It fast-forwards only when you answer
yes; `--check-only` previews without prompting or applying anything.

The launcher part fast-forwards the repo and reinstalls the installed
`basalt.ps1`/`basalt.cmd` from it (the installed script is also reinstalled
when it drifts from the repo, even when nothing new is upstream). The engine
part is pull-only: it fast-forwards the checkout and then prints the rebuild
or restart commands when the new commits need them — a rebuild block when
C++/CUDA or build files changed, a restart note for Python-only (`serve/`)
changes, and nothing for docs-only changes. It never rebuilds or restarts the
server itself; stop the server first if the printed build block applies.

## Config selection

- Configs are read from `<repo>\configs\*.json` (after the sync above).
- A model is matched case-insensitively by the part of the model filename before
  the first `-` (for example `Qwen4` for `Qwen4-35B-A3B-UD-Q4_K_XL.basalt`) or by
  the full filename stem.
- Context comes from each model entry's `max-context` and accepts values like
  `400k`, `400000`, `390625`, `256ki`, `0.4m`, or `1mi`.
- Unmatched models with a context-looking second argument, invalid contexts and
  ambiguous matches print the available configs and exit with code 2.

## start / stop details

- `basalt start` uses the saved default (`basalt default <model> <context>`),
  or an explicit `<model> <context>` pair. Remaining arguments go to `serve`, so
  `basalt start --port 8091` reuses the default config on another port.
- The port is taken from `--port` (or `--port=N`), else the config's
  `server.port`, else 8080.
- `start` spawns `bin\basalt.exe serve --config ...` detached through a hidden
  `cmd.exe` wrapper, redirects output to `.basalt-state\server.log`, writes
  `.basalt-state\launcher-server.json`, and waits up to 300 s for `/health` to
  report `loaded: true`.
- Only one launcher-started server is tracked; `start` reports an already
  running instance instead of spawning a second one. `stop` kills that process
  tree, removes the state file and reports if nothing was running.
- `status` prints pid, URL, config, health and log paths; it exits 1 when no
  server is running.
- Everything the launcher writes lives under `<repo>\.basalt-state\`, which is
  gitignored. `<repo>\configs\` is generated by the sync from this repo's
  `configs/` and should stay untracked in the engine checkout.
