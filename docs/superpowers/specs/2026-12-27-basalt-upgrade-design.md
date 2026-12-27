# `basalt upgrade` — check for new commits, summarize, ask, apply

## Intent

The launcher repo (`basalt-launcher`, the unique source of truth for configs
and the installed script) and the engine checkout (`Basalt-Ampere`, tracking
`dunkman/ampere-sm86`) both move on without the user babysitting git.
`basalt upgrade` checks both, shows what is new, and only applies
fast-forward updates with the user's say-so. It never rebuilds and never
touches a running server.

## Goals

- One command, `basalt upgrade`, that reports what is new in the launcher
  repo, the engine repo, and the installed script's drift from the repo.
- Summaries of new commits (subjects, oldest first, capped), not just counts.
- Every apply is behind an explicit yes/no prompt; `--check-only` previews
  without prompting or applying.
- After an engine fast-forward, say whether a rebuild is needed and print
  the exact `cd` + VS-environment + configure + build commands (generated
  from the existing `build/CMakeCache.txt` when present) plus the restart
  commands for the previous config.

## Non-goals

- Rebuilding or restarting anything. The engine part is pull-only; the
  rebuild stays a manual step (the command prints it, the user runs it).
- Checking on every command — fetch is network-bound, so only
  `basalt upgrade` fetches.
- Pushing, branch switching, merging, or rebasing. Only fast-forwards.
- Fixing diverged or dirty trees — report and refuse, with the reason.

## Anti-goals

- A `git pull` that creates a merge commit or silently overwrites local work.
- Stopping or restarting a running server, or building while
  `bin\basalt.exe` is locked.
- Reporting "up to date" when the fetch failed (offline must be said, not
  hidden).

## Constraints

- PowerShell 5.1 (no `&&`, no `grep`/`ls`); `git` on PATH (report and exit
  if absent).
- Launcher repo location: the `basalt-launcher` checkout beside the engine
  repo, same resolution as `Resolve-ConfigSource`. If absent, the launcher
  remote check and the drift check are skipped with a note.
- Fetch only the upstream's remote (parsed from `@{upstream}`), not all
  remotes.
- The launcher's current branch may have no upstream (e.g.
  `launcher-configs`); in that case report it and skip the remote part —
  the drift check still runs.
- A `git fetch` failure (offline/auth) must not fail the whole command;
  warn and continue with the other repo.
- A dirty working tree (`git status --porcelain` non-empty) or a diverged
  branch blocks the fast-forward for that repo; the other repo is still
  checked.

## Approaches considered

- **Launcher only / Engine only / Both** — both was picked: the two repos
  move independently, and the user wants one command covering both.
- **Engine depth**: pull only vs pull + rebuild vs pull + rebuild + restart.
  Pull only was picked: it never touches a running server, cannot leave the
  user between binaries, and keeps the VS-environment build dance manual.
  Rebuild automation is a later addition.
- **Drift check**: the installed `tools\basalt\basalt.ps1` is a copy of the
  repo's script and can go stale (the stale-bundle incident). It is checked
  by hash against the repo's copy and reinstalled on confirm.

## How it works (decided)

1. **Launcher remote check.** Fetch the upstream's remote quietly. Compare
   the current branch with `@{upstream}` via
   `git rev-list --left-right --count`. Behind (and not ahead): show the new
   commits oldest-first, capped at 20 with "+N more". Ahead: "local is ahead
   — nothing to pull". Both: diverged, refuse. Equal: up to date. Behind +
   dirty tree: refuse with the reason. On yes: `git merge --ff-only
   <upstream>`, then reinstall `basalt.ps1` and `basalt.cmd` from the
   working tree and run `Sync-Configs`.
2. **Drift check** (always, unless the fast-forward above just reinstalled).
   Hash the installed `tools\basalt\basalt.ps1` and `basalt.cmd` against the
   repo's copies. If either differs, report it and ask to reinstall (copy
   both, then `Sync-Configs`). Running from the repo itself, or no adjacent
   repo: skip silently / with a note.
3. **Engine check.** Fetch the upstream's remote. Same ahead/behind logic
   against `@{upstream}`. On yes: `git merge --ff-only <upstream>` (source
   only; the running server is untouched). Then classify the new commits'
   paths (`git diff --name-only <old>..<new>`):
   - touches `src/`, `include/`, `cmake/`, or `CMakeLists.txt` → rebuild
     needed: print `cd`, the VS-environment import snippet (VsDevCmd found
     via vswhere, BuildTools fallback, else "use a Developer prompt"), the
     configure line generated from `build/CMakeCache.txt`
     (`CMAKE_BUILD_TYPE`, `CMAKE_CUDA_ARCHITECTURES`, `BASALT_MODELS`;
     defaults Release / 86 / all when no cache), and
     `cmake --build build -j<N>`, where `N` is computed from the machine's
     logical thread count (`[Environment]::ProcessorCount`): at most 75% of
     threads and at least 2 threads left free, minimum 1 —
     `max(1, min(N − 2, floor(0.75 × N)))`. No hardcoded job count: 24 on a
     32-thread machine, 6 on 8, 2 on 4. Warn to stop
     the server first (Windows locks the exe), then print the restart
     commands for the previous config: `basalt stop`,
     `basalt default <previous config>.json`, `basalt start` (from the
     `.basalt-state\launcher-server.json` state file; skip the restart hint
     when no server was running).
   - touches only `serve/` → no rebuild; restart the server to pick up the
     Python-side changes.
   - only docs/tests/tools → no rebuild, no restart needed.
4. **Check-only.** `basalt upgrade --check-only` runs all the checks and
   prints the summaries (including the rebuild hint and command block) but
   never prompts or applies. This is the preview form and the testable one.

## Left to the builder

- Exact prompt wording, `--check-only` parsing, and whether the launcher
  and engine checks are prompted strictly in that order.
- Test fixtures: local bare repos as `origin`/`dunkman` remotes, a fake
  `tools\basalt` install, and assertions on the summary and rebuild-needed
  classification (mirroring `tests/test-sync-configs.ps1`).
