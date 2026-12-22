# claude-code-termux

Run [Claude Code](https://github.com/anthropics/claude-code) natively on
Termux/Android (aarch64).

Anthropic ships Claude Code only as bun-compiled **glibc** ELF binaries — there
is no android-arm64 build — so `npm i -g @anthropic-ai/claude-code` is broken on
Termux ([claude-code#50270](https://github.com/anthropics/claude-code/issues/50270)).
This package installs a small compiled launcher that downloads the official
`linux-arm64` build from Anthropic, patches its ELF interpreter to Termux's
glibc loader so the kernel can exec it directly, and routes Claude's
embedded-tool re-execs (`grep`/`find`/`rg`) back through the launcher.

## Legal

This project ships **only its own shell scripts**. The Claude Code binary is
**downloaded directly from Anthropic** at install/first-run and patched locally
on your device for interoperability — it is **not redistributed by this
project**. Your use of Claude Code is governed by
[Anthropic's Commercial Terms of Service](https://www.anthropic.com/legal/commercial-terms);
this project only automates the download and the local patch.

This is the author's engineering reasoning, not legal advice.

## Install

```bash
curl -fsSL https://raw.githubusercontent.com/gtbuchanan/claude-code-termux/main/install.sh | bash
claude
```

`install.sh` enables the glibc package repo (the `glibc-repo` package), then
downloads the latest release `.deb` and installs it with `apt`, which pulls
`glibc-runner`, `patchelf-glibc`, and `jq` automatically. No manual
dependency install is needed. The package's postinstall then downloads and
patches the Claude Code binary, so `claude` works immediately.

`glibc-runner` and `patchelf-glibc` are not in Termux's default repos — they
live in [termux-pacman/glibc-packages](https://github.com/termux-pacman/glibc-packages),
exposed to apt by the `glibc-repo` package. The installer enables it for you;
it cannot be a package `Depends`, because apt resolves dependencies before a
newly-added repo would be visible.

### Pinning the Claude Code version

The package tracks the **latest** Claude Code release by default. To pin a
specific version, edit `$PREFIX/etc/claude-code-termux.conf`:

```sh
CLAUDE_CODE_VERSION=2.1.153
```

then run `claude-code-termux-update`. The `CLAUDE_CODE_VERSION` environment
variable overrides the config file for one-off installs.

### Configuring from a drop-in file

A tool that manages the configuration, such as a dotfile manager, should write
a drop-in rather than edit `claude-code-termux.conf`. That file is a conffile,
so editing it makes the next upgrade stop at dpkg's prompt, which
`apt-get install -y` doesn't answer. The package reads every
`$PREFIX/etc/claude-code-termux.conf.d/*.conf` after the conffile, in lexical
order, and owns none of them. Each takes plain `KEY=value` lines, as the
conffile does:

```sh
# $PREFIX/etc/claude-code-termux.conf.d/50-dotfiles.conf
CLAUDE_CODE_VERSION=2.1.153
```

Precedence, highest first: the environment, the drop-ins, then
`claude-code-termux.conf`. Written before the package is installed, a drop-in
also governs the first install.

With a version pinned, the install fetches that version even when another is
installed. The fetch is best-effort, so an install made offline still
completes. A tool that needs the binary when the install returns should run
`claude-code-termux-update` afterwards: it installs the configured version and
exits non-zero when it can't. To check without changing anything, compare
`readlink $PREFIX/opt/claude-code-termux/current` with `claude-<version>`.

### Caching the Claude Code download

The binary is ~240 MB. To avoid re-downloading it on reinstalls or version
rollbacks — handy on slow or metered mobile connections — point
`CLAUDE_CODE_CACHE_DIR` (in `$PREFIX/etc/claude-code-termux.conf`, or the
environment) at a directory to cache it in:

```sh
CLAUDE_CODE_CACHE_DIR=$PREFIX/var/cache/claude-code-termux
```

The cache holds the verified, pre-patch bytes; the ELF patch is still re-applied
on every install, and a corrupt or stale entry is detected by its SHA-256 and
re-downloaded. Leave it empty (the default) to disable caching.

## How it works

1. `apt` installs the compiled launcher (`claude`), the bootstrap + patch
   helpers, and a config file, pulling the runtime dependencies.
1. The package's postinstall downloads the `linux-arm64` binary from Anthropic,
   verifies its SHA-256, and points its ELF interpreter at Termux's glibc loader
   (`patchelf`). The binary's contents are left byte-for-byte as Anthropic
   shipped them.
1. The compiled launcher execs the patched binary, preserving `argv[0]` so
   Claude's `grep`/`find`/`rg` dispatch works. It overwrites `LD_PRELOAD` with
   small shims of its own: this evicts termux-exec's `libc.so` (which the glibc
   binary's loader can't load) and preloads a `uname` shim that reports a `< 5.11`
   kernel so the bundled Bun skips an `epoll_pwait2` path that otherwise segfaults
   at startup on newer Android kernels (bun#32489); a `resolv` shim that points
   Bun's bundled c-ares resolver at `$PREFIX/etc/resolv.conf` (Android has no
   `/etc/resolv.conf`) so WebFetch, the claude.ai MCP connector, and OTEL export
   resolve DNS instead of hanging; and an `execpath` shim that points
   `CLAUDE_CODE_EXECPATH` at the launcher in every process Claude spawns, so the
   embedded `grep`/`find` wrappers re-exec through it rather than crashing on the
   bare binary, and that sends Claude's own spawns of the bare binary (each
   `claude remote-control` session) through the launcher too. It also sets `TMPDIR`/`CLAUDE_CODE_TMPDIR` to
   the Termux prefix (only when unset) since Termux has no writable `/tmp`.
1. The postinstall also symlinks the launcher onto Anthropic's native-install
   path (`~/.local/bin/claude`) so Claude's health check passes when it detects
   `installMethod: native`. The symlink targets the launcher (not the patched
   binary), so the env setup still applies, and `autoUpdates: false` keeps the
   native self-updater from replacing it with a stock glibc build. A
   user-managed regular file at that path is left untouched.

Update later with `claude-code-termux-update`. It re-downloads and re-patches
only when the resolved version (latest, or your pin) differs from what's
installed, so it's safe to run unattended on a schedule — e.g. a daily
`termux-job-scheduler` job or a `cron` entry. Pass `--force` to re-apply the
current version (e.g. to repair a corrupted binary).

### Settings merged into `~/.claude/settings.json`

On install the package merges two keys Claude needs on Termux (skip with
`CLAUDE_CODE_SKIP_SETTINGS=1` in the environment or a
[drop-in](#configuring-from-a-drop-in-file), e.g. when a dotfile manager owns
the file):

- `env.LD_PRELOAD` → `launcher-redirect.so:libtermux-exec-ld-preload.so`.
  Re-arms termux-exec for **subprocesses** so `#!/usr/bin/env …` shebangs
  (pnpm, npx, …) resolve. The package's launcher shim comes first and sends any
  shell exec of the bare patched binary through the launcher, so Claude's
  `grep`/`find` keep working even when its shell snapshot names that binary
  directly.
- `autoUpdates` → `false`. The in-session updater would otherwise overwrite the
  ELF-patched binary with a stock glibc one that won't exec.

A symlinked `settings.json`, such as one linked from a dotfiles repo, stays a
link: the package writes to the file it points at and keeps that file's mode.
A read-only `settings.json`, such as one in the Nix store, is left unchanged,
with a warning naming the keys to add.

If you set a custom `statusLine.command`, invoke it via `bash` explicitly (e.g.
`bash ~/.claude/statusline`) so the kernel never resolves a `/usr/bin/env`
shebang — there is no termux-exec preload inside the glibc claude process.

## Known limitations

- **MCP browser bridge.** Claude hardcodes the MCP browser-bridge socket under
  `/tmp` with no env override, so that one feature can't write on Termux (where
  `/tmp` is unwritable). General temp use is fine — the launcher points
  `TMPDIR`/`CLAUDE_CODE_TMPDIR` at the Termux prefix, which covers Claude's
  `os.tmpdir()` resolver and its sandbox subprocess. See
  [anthropics/claude-code#15637](https://github.com/anthropics/claude-code/issues/15637).

## Troubleshooting

### `claude: cannot execute: required file not found`

The `claude` being run is an **unpatched stock glibc binary**: its ELF
interpreter points at `/lib/ld-linux-aarch64.so.1`, which doesn't exist on
Termux, so the kernel refuses to exec it. This package patches the interpreter
to Termux's glibc loader; the error means an unpatched binary is being resolved
instead.

It comes from Anthropic's **native installer** having run
(`npm i -g @anthropic-ai/claude-code` or `claude install`): that writes a stock
binary under `~/.local/share/claude/versions/` and repoints `~/.local/bin/claude`
at it, shadowing this package's launcher.

Fix it with:

```bash
claude-code-termux-update
```

The native installer leaves `~/.local/bin/claude` as a symlink into
`~/.local/share/claude/versions/`, so this re-applies the ELF patch and
reconciles that path back onto the launcher in one step.

The stale stock binary it leaves under `~/.local/share/claude/versions/` is then
unreferenced and safe to remove.

### Claude Code can't run on this device

On some Android setups the kernel won't launch the glibc binary Anthropic ships,
even after this package patches its ELF interpreter — the install detects this
and stops. First make sure Termux and `termux-exec` are fully up to date (older
`termux-exec` can't route execs the way newer Android requires) and retry. If it
still fails, the patch-and-exec approach this package relies on can't run here;
use an older, JavaScript-based Claude Code instead:

```bash
npm install -g @anthropic-ai/claude-code@2.1.112
```

## Consumer setup (dotfiles)

Drive the install from a dotfile manager and own `settings.json` yourself by
skipping the package's merge (`CLAUDE_CODE_SKIP_SETTINGS=1`) so your dotfiles
become the single source for the
[keys it would otherwise add](#settings-merged-into-claudesettingsjson).
Write the skip and any version pin to a
[drop-in](#configuring-from-a-drop-in-file) before installing, and the
package reads them without your installer setting apt's environment.

For a worked example, the author's dotfiles install the package with
[chezmoi](https://www.chezmoi.io), pinning both versions for
[Renovate](https://docs.renovatebot.com) and re-applying on a bump. The
[Android: claude-code-termux Package](https://github.com/gtbuchanan/dotfiles/blob/main/docs/claude-code.md#android-claude-code-termux-package)
doc walks through it, backed by the
[version pins](https://github.com/gtbuchanan/dotfiles/blob/main/home/.chezmoidata/claude-code.yaml)
and [install script](https://github.com/gtbuchanan/dotfiles/blob/main/home/.chezmoiscripts/android/run_onchange_after_claude-code-install.sh.tmpl).

### Converging the Claude Code binary with DSC

The package ships a [DSC v3](https://learn.microsoft.com/powershell/dsc/overview)
resource, `ClaudeCodeTermux/Binary`, whose manifest `dsc` discovers in
`$PREFIX/bin`:

```yaml
$schema: https://aka.ms/dsc/schemas/v3/bundled/config/document.json
resources:
  - name: Claude Code
    type: ClaudeCodeTermux/Binary
    properties:
      version: 2.1.153
```

`test` compares the installed version and its patched interpreter without
reaching the network. `set` installs the version and fails when it can't fetch
it. Both need `version` unless `_exist` is `false`, which removes the binary
and leaves the package installed. A device with no binary reports `_exist:
false`.

`dsc` fails a whole document that names a resource type it can't find, so
install the package in a run before the one that applies this document. A
[drop-in](#configuring-from-a-drop-in-file) pinning the same version is
optional. Written before that install, it makes the install fetch the pinned
version rather than the latest, which `set` would otherwise download again. It
also keeps a manual `claude-code-termux-update` on the pin between `dsc` runs.

## Uninstall

```bash
pkg uninstall claude-code-termux
```

This removes the launcher, the downloaded binary, and the native-path symlink
(`~/.local/bin/claude`, only if it still points at the launcher). In
`~/.claude/settings.json` it removes only the launcher shim's entry from
`env.LD_PRELOAD`, since a preload naming a missing library stops every
subprocess from starting. Set `CLAUDE_CODE_SKIP_SETTINGS=1` in the environment
or a [drop-in](#configuring-from-a-drop-in-file) to leave the file untouched.

## Prerequisites

- Termux on Android, **aarch64**, from
  [F-Droid](https://f-droid.org/packages/com.termux/) or
  [GitHub](https://github.com/termux/termux-app/releases). The Google Play build
  is unsupported: its repository omits the glibc packages, and its newer target
  SDK blocks executing the glibc loader at all. The installer detects it and
  stops before installing anything.
- Network access — the installer enables the `glibc-repo` apt source and
  fetches Claude Code from Anthropic. `glibc-runner` (the glibc loader),
  `patchelf-glibc` and `jq` are then installed automatically as
  package dependencies.

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md) for the dev environment (mise), the dev
tasks, and how the package is built and tested.

## License

The scripts in this repository are MIT-licensed — see [LICENSE](LICENSE). This
covers only this project's code, not Claude Code (see [Legal](#legal)).
