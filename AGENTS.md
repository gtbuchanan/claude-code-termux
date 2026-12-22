# claude-code-termux — Agent Guide

An aarch64 `.deb` that runs [Claude Code](https://github.com/anthropics/claude-code)
natively on Termux/Android. Anthropic ships Claude Code only as bun-compiled
**glibc** ELF binaries with no android-arm64 build, so `npm i -g
@anthropic-ai/claude-code` is broken on Termux
([claude-code#50270](https://github.com/anthropics/claude-code/issues/50270)).
This package installs a launcher that downloads the official `linux-arm64`
build from Anthropic, patches its ELF interpreter to Termux's glibc loader,
and routes Claude's embedded-tool re-execs back through the launcher.

## Legal / redistribution

This project ships **only its own code**. The Claude Code binary is downloaded
directly from Anthropic at install time and patched locally on-device — it is
**never rehosted** (Anthropic's `LICENSE.md` is "all rights reserved"; their
Commercial Terms bar duplicating/reselling the Services). Never commit or
publish the binary; the `.deb` contains no Anthropic bytes.

## How it works

1. `install.sh` enables the `glibc-repo` apt source and `apt install`s the
   `.deb`; `apt` pulls the runtime deps.
1. `postinst` downloads the `linux-arm64` binary from Anthropic, SHA-256-verifies
   it, and runs `patchelf --set-interpreter` to point it at Termux's glibc
   loader. No byte patching of the binary's contents is involved.
1. The compiled C launcher (`bin/claude`) execs the patched binary —
   `execv` **preserves `argv[0]`** (so Claude's embedded `grep`/`find`/`rg`
   dispatch works), it **overwrites `LD_PRELOAD` with its own freestanding shims**
   (colon-joined, out of `lib/claude-code-termux/`): this evicts termux-exec's
   text-script `libc.so` (which the glibc binary's `ld.so` can't load) and
   preloads the interposers. The **uname** shim reports a `< 5.11`
   kernel so Bun skips the `epoll_pwait2` path that segfaults at startup on newer
   kernels (bun#32489 — see `src/uname-shim.c` and `claude-code#50270`). The
   **resolv** shim redirects opens of the absolute `/etc/resolv.conf` (which
   Android maps to the nonexistent `/system/etc/resolv.conf`) to
   `$PREFIX/etc/resolv.conf`, so bundled Bun's c-ares (its `node:http`/axios
   path — WebFetch's domain preflight, the claude.ai MCP connector, OTEL export)
   finds nameservers instead of hanging on a timeout (see `src/resolv-shim.c` and
   issue #25). The **execpath** shim rewrites `CLAUDE_CODE_EXECPATH` in the
   environment of every process Claude spawns so it names the launcher rather
   than the bare binary — that variable is what the shell snapshot's embedded
   `ugrep`/`bfs` wrappers re-exec, and pointing it at the bare binary sends the
   re-exec into `ld.so` carrying the bionic `LD_PRELOAD` (see
   `src/execpath-shim.c` and issue #61). The same shim redirects Claude's own
   spawns of the bare binary, such as each `claude remote-control` session, to
   the launcher. It also
   **sets `TMPDIR`/`CLAUDE_CODE_TMPDIR`** to the Termux prefix when unset (Termux
   has no writable `/tmp`; see `src/claude-wrapper.c` for the
   env-vs-hardcoded-`/tmp` analysis and the MCP-browser-bridge limitation,
   `claude-code#15637`), it **sets `TZ`** from Android's `persist.sys.timezone`
   when unset (the glibc binary finds no `/etc/localtime` and can't read
   bionic's packed tzdata, so it would otherwise run in UTC), and it **sets
   `DISABLE_AUTOUPDATER`** when unset, a
   second settings-independent layer behind `autoUpdates: false` (next item)
   against the self-updater.
1. `postinst` also merges two keys into `~/.claude/settings.json`:
   `env.LD_PRELOAD` and `autoUpdates: false` (so the in-session updater can't
   clobber the patched binary). The preload re-arms termux-exec for subprocess
   `/usr/bin/env` shebangs, led by the bionic **launcher** shim, which redirects
   any shell `execve` of the bare binary to the launcher with `argv[0]` intact.
   Behind a server-side feature gate the shell snapshot bakes the bare binary's
   path into its `grep`/`find` functions, out of reach of the execpath shim's
   environment rewrite (see `src/launcher-shim.c`).
1. `postinst` symlinks `~/.local/bin/claude` → the launcher (Anthropic's
   native-install path) so Claude's `installMethod: native` health check passes;
   `postrm` removes it only when it still points at the launcher. The symlink
   targets the launcher (not the patched binary), so the env setup is preserved,
   and `autoUpdates: false` keeps the native self-updater from overwriting it. A
   user-managed regular file at that path is left untouched. The reconcile lives
   in `link-native.sh`, shared by `postinst` and `claude-code-termux-update`, so
   a clobbered symlink self-heals on the next (schedulable) update.

## Layout

| Path | Role |
|---|---|
| `install.sh` | Single install path. Downloads the latest release `.deb` (or installs a local one via `CLAUDE_CODE_DEB=<path>`), refuses the Google Play build up front (it can't exec a glibc loader, and its `termux.net` omits `glibc-repo`), enables `glibc-repo` (when apt can't find it, aborting with the remedy for either a failed index refresh or a mirror that lacks it), `apt install`s it. The install flow is in `main` behind a `CLAUDE_CODE_INSTALL_LIB` guard so the unit test can source its pure helpers without running it (and `curl \| bash` still runs `main`). |
| `package/control` | Metadata. `Depends: bash, curl, jq, glibc-runner, patchelf-glibc`. |
| `package/postinst` | Settings merge (skip via `CLAUDE_CODE_SKIP_SETTINGS`, read through `config.sh`) + native-path symlink (via `link-native.sh`) + fetch the binary, best-effort: a configured `CLAUDE_CODE_VERSION` runs `bootstrap.sh update` before `ensure`, so a changed pin is applied. Never fails the install, since a half-configured package fails every later apt run; a tool that needs the binary checks `claude-code-termux-update`'s exit status. On `abort-remove` re-runs only the settings merge, restoring the shim `prerm` took out. |
| `package/prerm` | On removal (not upgrade), takes the launcher shim's entry back out of `env.LD_PRELOAD` in `settings.json` (skip via `CLAUDE_CODE_SKIP_SETTINGS`, read through `config.sh`). Runs in `prerm` because dpkg deletes `config.sh` before `postrm`. Loads the configuration in a subshell and falls back to the environment if that fails, since a failing `prerm` blocks removal; a failed removal gets the shim back through `postinst abort-remove`. |
| `package/postrm` | Removes the fetched binary and the native-path symlink on uninstall. |
| `package/payload/bin/claude-code-termux-update` | Reconcile the native-path symlink (`link-native.sh`), then re-patch only if the version changed (`bootstrap.sh update`; schedulable). `--force` to re-apply. `--dsc get|test|set` answers the DSC resource's operations: `get`/`test` from `bootstrap.sh status`, skipping the symlink reconcile since they only read state; `set` runs `update` then `ensure` pinned to the instance's version, as `postinst` does, or `bootstrap.sh remove` for `_exist: false`. |
| `package/payload/bin/claude-code-termux.dsc.resource.json` | The `ClaudeCodeTermux/Binary` DSC v3 resource manifest, whose operations run `claude-code-termux-update --dsc`. Installed to `$PREFIX/bin`, where `dsc` discovers manifests on `PATH`; `build-deb.sh` stamps the package version into it. |
| `package/payload/libexec/bootstrap.sh` | Resolve / download (`curl --retry`, optional `CLAUDE_CODE_CACHE_DIR`) / verify / `patchelf` engine. `status` prints whether a binary is installed (`_exist`), its version and whether it is patched, as JSON, without reaching the network; `remove` deletes the fetched binaries. |
| `package/payload/libexec/config.sh` | The one configuration loader, sourced (never executed) by every script that reads a key, so they agree on precedence (`postinst` and `bootstrap.sh`): environment, then the `claude-code-termux.conf.d/*.conf` drop-ins in lexical order, then the conffile. Found beside `bootstrap.sh` rather than under `$PREFIX`, so a fake-`PREFIX` caller still loads it. |
| `package/payload/libexec/link-native.sh` | Idempotent native-path symlink (`~/.local/bin/claude` → launcher) reconcile, shared by `postinst` and the update command. |
| `package/payload/etc/claude-code-termux.conf` | `CLAUDE_CODE_VERSION` pin + `CLAUDE_CODE_CACHE_DIR` (both empty by default). A conffile; the package also ships the empty `claude-code-termux.conf.d/` beside it, whose drop-ins override it without a conffile prompt on upgrade. |
| `src/claude-wrapper.c` | The C launcher (binary, tmpdir, and shim paths baked in at compile). `claude_wrapper_run()` takes its exec function as a parameter — a seam the unit tests fake. |
| `src/uname-shim.c` | Freestanding `LD_PRELOAD` `uname()` interposer reporting kernel `5.10.0`, so Bun avoids the `epoll_pwait2` startup segfault (bun#32489). Built by `build-wrapper.sh`, shipped to `lib/claude-code-termux/uname-spoof.so`, preloaded by the launcher. |
| `src/resolv-shim.c` | Freestanding `LD_PRELOAD` `fopen`/`open`-family interposer that redirects the absolute `/etc/resolv.conf` (absent on Android) to `$PREFIX/etc/resolv.conf`, so bundled Bun's c-ares resolves DNS on its `node:http` path (WebFetch/claude.ai-MCP/OTEL) instead of hanging (issue #25). References `dlsym` as an undefined symbol resolved from `libc.so.6` — **no `-ldl`**, so zero `DT_NEEDED` (a `libdl.so` dep would break the glibc `ld.so` load). Built by `build-wrapper.sh`, shipped to `lib/claude-code-termux/resolv-redirect.so`, preloaded by the launcher alongside the uname shim. |
| `src/execpath-shim.c` | Freestanding `LD_PRELOAD` `execve`/`posix_spawn`-family interposer that rewrites `CLAUDE_CODE_EXECPATH` in every spawned child's `envp` to name the launcher, so the shell snapshot's embedded `ugrep`/`bfs` re-execs go through it instead of straight at the bare binary (issue #61), and redirects a spawn whose path lies under the binary's directory (`claude remote-control` sessions) to the launcher. Replaces an existing entry only — never appends one, so unrelated children keep their environment. Same `dlsym`/no-`-ldl`/zero-`DT_NEEDED` constraints as the resolv shim. Built by `build-wrapper.sh`, shipped to `lib/claude-code-termux/execpath-redirect.so`, preloaded by the launcher. |
| `src/launcher-shim.c` | **Bionic** `LD_PRELOAD` `execve` interposer that redirects execs under the binary's directory to the launcher, keeping `argv`, so snapshot functions that bake in the bare binary's path still dispatch `ugrep`/`bfs`. Loads into the shells Claude spawns, never the glibc binary, so it links against bionic normally (`-ldl`). Built by `build-wrapper.sh`, shipped to `lib/claude-code-termux/launcher-redirect.so`, preloaded through `env.LD_PRELOAD` (written by `postinst`) ahead of termux-exec. |
| `test/wrapper_test.c` | Unit tests for the launcher (greatest; recording exec stub). |
| `test/config.bats` | Hermetic unit tests for the configuration loader (`config.sh`): precedence across environment, drop-ins and conffile, and loading under bootstrap's strict mode. |
| `test/install.bats` | Hermetic unit tests for `install.sh`'s pure helpers (bats with bats-assert, both shipped by gtb; no network/apt). |
| `test/postinst.bats` | Hermetic unit tests for `postinst`: configuration handling, the `settings.json` merge (written in place, so links, modes and read-only files survive), and `abort-remove`. Runs against a fake `PREFIX` holding the real loader and stubs for the scripts it calls. Needs `jq`; the permission tests skip as root. |
| `test/prerm.bats` | Hermetic unit tests for `prerm`'s `settings.json` cleanup: the configured skip, writing in place (links, modes, read-only files), and never failing removal. Runs against a fake `PREFIX` holding the real loader. Needs `jq`; the permission tests skip as root. |
| `test/update.bats` | Hermetic unit tests for the update command's DSC operations, run against a fake `PREFIX` with the real `bootstrap.sh` and a stub `patchelf` that reads a fake binary's interpreter from its text. Needs `jq`. |
| `test/compat.h` | Test-only `setenv`/`unsetenv` shims for Windows libc; force-included into the test build, never shipped. |
| `vendor/greatest.h` | Vendored single-header test framework (greatest 1.5.0, ISC; from silentbicycle/greatest). |
| `vendor/shunit2` | Vendored single-file shell test framework (shUnit2 2.1.9pre, Apache-2.0; pinned to kward/shunit2 master @ `f39734a` — no tagged release since 2.1.8, and master carries the `egrep`→`grep -E` fix we'd otherwise patch). Drives `scripts/e2e.sh`. Carries one local patch (grep `PATCHED FOR TERMUX`; re-apply on bump): `#! /bin/sh` stub scripts → resolve `sh` via PATH (submitted upstream as kward/shunit2#189). |
| `scripts/build-wrapper.sh` | Compile the wrapper + its shims with Termux's clang. |
| `scripts/build-deb.sh` | Stage + `dpkg-deb --build` → `artifacts/packages/`. |
| `scripts/compile.sh` | Compile the wrapper + assemble the `.deb`, in a Termux env. |
| `scripts/e2e.sh` | Install the prebuilt `.deb` + assert the fixes, in a Termux env. |
| `scripts/docker-run.sh` | Run a termux-side script (`compile.sh`/`e2e.sh`) on your machine via Docker (QEMU off-arm64). |
| `scripts/version.sh` | Prints the version (see Versioning). |
| `hk.pkl` | hk hook definitions (Pkl) — the source of truth for the lint hooks. Imports the shared `@gtbuchanan/hk-config` preset (published GitHub-release Pkl package). |
| `mise.toml` | Host-side dev-tool pins (hk + its linters, zig, gtb). |
| `.config/mise/conf.d/gtb.toml` | Generated by `gtb sync` — the shared mise settings (lockfile, release-age quarantine, the `hk install --mise` postinstall) and the `hk:all` / `hk:base` tasks. mise loads it beside `mise.toml`. |
| `mise-tasks/` | File-based mise tasks (`mise tasks ls`; see Dev environment). |

## Dev environment (mise)

[mise](https://mise.jdx.dev) pins the host-side dev tooling and runs the dev
tasks. `mise.lock` (`lockfile = true`) records checksum-verified URLs for all
common platforms so installs are reproducible across the Windows/arm64 dev
hosts and the Linux CI runner. It is lockfile format 3 (hence `min_version`):
npm and pipx tools lock their dependency graphs in sidecars under
`.mise/locks/`, which change with `mise.lock` and are committed with it.

- `mise install` — install the pinned tools; the `hk install --mise`
  postinstall wires up hk's Git hooks. Run once after cloning.
- `mise run hk:all` — run the hk hooks over all files (autofixes locally,
  checks in CI). `mise run hk:base [ref]` runs them over files changed from a
  base ref (default `origin/main`). Append `-- -S <step>` to target one step.
- `mise run test:fast` — the fast, host-native unit suites (no Termux/Docker,
  milliseconds); an aggregator over two focused tasks you can also run alone:
  - `mise run test:greatest:fast` — the C launcher: compiles `src/claude-wrapper.c`
    with mise's `zig` and runs it directly (defaults to `-v`, per-test names).
    On a Termux device it targets zig's bundled musl, since zig has no bionic.
  - `mise run test:bats:fast` — the bats suites under `test/` (see Layout),
    via gtb's bats task (generated by `gtb sync`).
- `mise run check` — the fast local gate: the hk hooks (`hk:all`) plus
  the unit suites (`test:fast`). No Docker.
- `mise run compile [version]` — compile the launcher + assemble the `.deb`
  (→ `artifacts/packages/`), env-aware: `scripts/compile.sh` natively on a Termux
  device, else `scripts/docker-run.sh` (the container) on a dev host.
- `mise run test:e2e [version]` — install the prebuilt `.deb` and assert the
  fixes; requires a prior `mise run compile`. Same Termux-or-Docker envelope as
  `compile`.
- `mise run build` — run everything: `check`, `compile`, then `test:e2e` (which
  `wait_for`s `compile`, so it lands against a fresh `.deb`). The canonical
  pre-PR pipeline. See Building & packaging.

CI runs the hooks through the shared
`gtbuchanan/tooling/.github/workflows/pre-commit.yml` reusable workflow (which
installs the pinned tools via the `mise-setup` action — `MISE_LOCKED=1`,
lockfile-keyed cache — and runs `mise run hk:base` against the PR diff). The
local `mise run hk:all` runs the same hooks over all tracked files.

## Versioning

CalVer `YYYY.M.<counter>` via `scripts/version.sh`, where `<counter>` is
`GITHUB_RUN_NUMBER` plus `retired_runs` (unique + monotonic) or `0` locally. No
manual version file. `retired_runs` keeps the counter above the last release of
the workflow that released before `release.yml`; moving releases to another
workflow needs it raised, since a new workflow's run numbers restart at 1.
Unpadded month (leading zeros read oddly / break some parsers).

## Building & packaging

Hand-assembled and **must run inside `termux/termux-docker:aarch64`** (needs
Termux's clang + bionic for the wrapper; runs natively on arm64 hosts, under
QEMU on x86 dev hosts): `build-wrapper.sh` compiles the
launcher → `build-deb.sh` stages the payload under the Termux prefix and runs
`dpkg-deb --build`. Output goes to `artifacts/{build,packages}` (git-ignored).
The version is passed in by the caller; `build-deb.sh`, `compile.sh`, and
`e2e.sh` default to `scripts/version.sh`.

## Testing locally

Two layers. Fast **unit tests** for the launcher's logic (env shaping + the exec
handoff) and for the shell scripts (the bats suites under `test/`) run anywhere
via `mise run test:fast` — no Termux, no Docker (see Dev environment). The end-to-end
behaviors (real binary, dispatch, install) need the container, split across two
tasks:

`mise run compile` produces the `.deb`, then `mise run test:e2e` installs it via
`install.sh` and asserts the real fixes: `argv[0]=rg`/`bfs` dispatch to the
embedded ripgrep/bfs, startup with `LD_PRELOAD` set (the launcher overwrites it
with its own), a runtime-init boot guard (`claude mcp list` spins up
Bun's event loop — catching startup crashes the `--version` fast path can't,
e.g. the Bun 1.4.0 `epoll_pwait2` segfault the uname shim prevents), the resolv
redirect (the shim rewrites a configured path and carries no `DT_NEEDED`, #25),
the execpath redirect (the shim rewrites `CLAUDE_CODE_EXECPATH` in a spawned
child's environment and leaves an environment without it alone, #61; a spawn
of the bare binary reaches ripgrep through the launcher; the launcher still
starts with the shim preloaded), the launcher redirect (a shell `exec -a ugrep` of the bare binary reaches ripgrep
through the launcher),
`TMPDIR` and `TZ` injection, the `settings.json` merge, the conditional/cached update
paths, and the interpreter-repair `ensure`. The suite is built on the vendored shUnit2 (a
single sourced file; the install is its `oneTimeSetUp`, behaviors are
definition-ordered `test_*` functions with the state-mutating ones last). On a
dev host both tasks dispatch to `scripts/docker-run.sh <script>`, which pulls
`termux/termux-docker:aarch64` and runs the script in it — natively on arm64
hosts, under QEMU elsewhere (needs Docker + `binfmt`). It bind-mounts
`artifacts/` writable over the read-only source, so the `.deb` `compile`
produces is visible to a later `test:e2e`.

For local speed, `docker-run.sh` also mounts gitignored host caches under
`artifacts/cache/` — the Termux **apt archive** cache (so build/runtime `.deb`s
aren't re-downloaded; apt still fully installs + resolves) and a **`claude`**
binary cache via `CLAUDE_CODE_CACHE_DIR` (raw pre-patch bytes; `patchelf` still
runs). In CI the cache dirs start empty per checkout, so the
cache-hit path is still exercised within a run without persisting across runs.

**termux-docker gotcha:** its entrypoint drops privileges and **sanitizes the
environment**, so `docker run -e VAR=…` does **not** reach the command — set env
vars **inline** in the `bash -c` string instead.

## CI/CD

- **`pr.yml`** (`pull_request`): four jobs, each calling a reusable workflow.
  - `ci`: tooling's `ci.yml`, which runs the `build:ci` aggregate gtb
    generates, the `test:*:fast` suites (greatest via `zig`, the shell scripts via
    bats), on Ubuntu and, through `gtb termux run`, in a Termux
    container (`termux-packages` gives it Termux's `clang`, `dpkg` and `zig`).
    `coverage: false`, since neither suite measures any.
  - `e2e`: the repo's own `e2e.yml`, below.
  - `dependencies` and `pre-commit`: tooling's dependency review and its
    diff-based hk run (`mise run hk:base`, with gtb and the linters from mise).
- **`e2e.yml`** (`workflow_call` only): `compile` runs `mise run compile` and
  uploads the `.deb` as an artifact; `e2e` (`needs: compile`) downloads it and
  runs `mise run test:e2e`, so a compile break and an install/behavior break
  surface as distinct failures. Both go through the same mise tasks (→
  `scripts/docker-run.sh`) a dev host uses, on a **native arm64** runner, so
  the aarch64 container runs without QEMU. The `claude_version` input (empty =
  latest) pins which Claude Code version `e2e` installs.
- **`release-watch.yml`** (`schedule: daily` + `workflow_dispatch`): polls
  Anthropic's release channel (the endpoint `bootstrap.sh` resolves against),
  and on a **new** version — gated by an `actions/cache` key per version so it
  runs once per release — calls `e2e.yml` pinned to that version. The cache is
  saved only on success (a break is retried daily); a failure opens a
  deduplicated issue. This catches a new Claude Code release breaking one of the
  fixes — a Bun/runtime change the shims no longer cover, or an ELF layout
  `patchelf` chokes on — within a day of release.
- **`release.yml`** (`push: main`): runs `ci` and `e2e` as `pr.yml` does, then a
  `release` job **gated by the `release` GitHub Environment** (configure
  required reviewers in repo settings for the gate to pause) downloads the
  `.deb` `e2e` built and publishes a GitHub release. It does **not** rebuild —
  it ships the exact bytes that were tested; the version is read from the
  `.deb` filename.

## Conventions

- Scripts that run inside termux-docker use the absolute Termux bash shebang
  (`#!/data/data/com.termux/files/usr/bin/bash`); dev-host scripts use
  `#!/usr/bin/env bash`.
- Releases are CalVer and cut by approving the `release` environment gate on a
  push to `main`; there is no version file to bump.
