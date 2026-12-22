#!/data/data/com.termux/files/usr/bin/bash
#
# Runs INSIDE termux/termux-docker:aarch64 (or natively on a Termux device).
# Installs the prebuilt .deb via install.sh (exercising real dependency
# resolution) and tests the behaviors this package fixes — the e2e half of the
# pipeline. The compile half (wrapper + .deb) lives in scripts/compile.sh and
# must run first.
#
#   bash scripts/e2e.sh [version]   # empty → version.sh derives the CalVer
#
# Built on the vendored shUnit2 (vendor/shunit2): oneTimeSetUp performs the
# one-shot install + probe compile, then each behavior is a `test_*` function
# run in definition order — so the state-mutating checks (self-heal, --force,
# ensure-repair) come last. shUnit2 owns pass/fail and prints the summary, so
# this script deliberately does NOT `set -e` (errexit fights the framework);
# preconditions in oneTimeSetUp fail-fast explicitly via `fatal` instead.

# Resolve paths against the repo root regardless of the caller's cwd: install.sh,
# the prebuilt .deb, the wrapper source, and vendor/shunit2 are all looked up
# relative to it.
cd "$(dirname "$0")/.." || exit 1

VERSION="${1:-$(bash scripts/version.sh)}"
PREFIX="${PREFIX:-/data/data/com.termux/files/usr}"

settings="${HOME}/.claude/settings.json"
native_link="${HOME}/.local/bin/claude"
preload_lib="$PREFIX/lib/libtermux-exec-ld-preload.so"
launcher_shim="$PREFIX/lib/claude-code-termux/launcher-redirect.so"
patchelf="$PREFIX/glibc/bin/patchelf"
glibc_ld="$PREFIX/glibc/lib/ld-linux-aarch64.so.1"
# Populated by oneTimeSetUp, read by the tests.
installed=""
probe=""

elf_magic() { od -An -tx1 -N4 "$1" | tr -d ' \n'; }
fatal() {
  echo "error: $*" >&2
  exit 1
}

oneTimeSetUp() {
  echo "==> e2e setup for ${VERSION} (install + probe compile)" >&2

  # The TMPDIR-injection test compiles a tiny wrapper variant, so the e2e needs
  # clang even though it doesn't assemble the .deb, and the TZ test serves a mock
  # API from node. Install only what's absent (a fresh termux-docker has no apt
  # mirror, so pick one first; a provisioned device skips straight through).
  # The image's libraries lag the mirror, and apt won't upgrade one a new
  # package links against (nodejs needs a newer libcrypto), so upgrade first.
  local missing=()
  command -v clang >/dev/null || missing+=(clang)
  command -v node >/dev/null || missing+=(nodejs)
  if [ "${#missing[@]}" -gt 0 ]; then
    pkg upgrade -y -o Dpkg::Options::=--force-confdef \
      -o Dpkg::Options::=--force-confold >&2 || fatal "pkg upgrade failed"
    apt-get install -y "${missing[@]}" >&2 || fatal "${missing[*]} install failed"
  fi

  # Install via install.sh (the single install path) against the .deb compile.sh
  # produced, so we exercise the real installer: glibc-repo enablement + apt
  # dependency resolution. Settings are merged (not skipped) so we verify them.
  # nullglob so an empty packages dir yields an empty array, not a literal
  # `*.deb`. Scoped tight and unset right after: left on, it breaks shUnit2's
  # unquoted `${_SHUNIT_LINENO_}` expansion (the `[...]` glob chars in the macro
  # get eaten) and spams "unexpected EOF" on every assert. Absolute path:
  # apt-get treats an argument as a local file only when it's a resolvable
  # path; a bare relative path is read as a package name.
  local debs
  shopt -s nullglob
  debs=("$PWD"/artifacts/packages/*.deb)
  shopt -u nullglob
  case "${#debs[@]}" in
  0) fatal "no .deb in artifacts/packages — run 'mise run compile' first." ;;
  1) ;;
  # artifacts/ persists across runs and compile doesn't purge it, so stale builds
  # make the choice ambiguous — fail rather than guess.
  *)
    printf '  %s\n' "${debs[@]}" >&2
    fatal "multiple .debs in artifacts/packages; expected one (see above)."
    ;;
  esac
  # Seed a pre-existing user key so the suite verifies postinst *merges* into
  # settings.json rather than overwriting it (the keys it writes would pass
  # either way; only a survivor proves the merge).
  mkdir -p "$(dirname "$settings")"
  printf '{"permissions":{"allow":["Bash(echo:*)"]}}\n' >"$settings"
  CLAUDE_CODE_DEB="${debs[0]}" bash install.sh >&2 || fatal "install.sh failed"

  # claude-<ver>; errexit is off, so guard against a missing/unreadable symlink
  # rather than letting the update/ensure tests run with an empty version pin.
  installed=$(readlink "$PREFIX/opt/claude-code-termux/current") ||
    fatal "current symlink missing or unreadable after install"
  [ -n "$installed" ] || fatal "current symlink resolved to an empty version"

  # Probe whose BINARY is `env`, so the TMPDIR/TZ tests can read the environment the
  # wrapper hands to the exec'd process. It must be named `env`: the wrapper
  # preserves argv[0], and Termux's `env` is the coreutils multiplexer that
  # dispatches on argv[0]'s basename. The shim paths point at the installed shims
  # (already staged by the install above) — the wrapper LD_PRELOADs them, and
  # bionic's linker aborts on a missing preload.
  probe="$(mktemp -d)/env"
  clang -O2 -DBINARY="\"$PREFIX/bin/env\"" -DTMPDIR_PATH="\"/PROBE_TMPDIR\"" \
    -DUNAME_SHIM="\"$PREFIX/lib/claude-code-termux/uname-spoof.so\"" \
    -DRESOLV_SHIM="\"$PREFIX/lib/claude-code-termux/resolv-redirect.so\"" \
    -DEXECPATH_SHIM="\"$PREFIX/lib/claude-code-termux/execpath-redirect.so\"" \
    -o "$probe" src/claude-wrapper.c >&2 || fatal "probe compile failed"
}

# --- Layout -----------------------------------------------------------------
test_wrapper_installed() {
  assertTrue 'wrapper installed + executable' "[ -x '$PREFIX/bin/claude' ]"
}
test_wrapper_is_elf() {
  assertEquals 'wrapper is an ELF binary' \
    7f454c46 "$(elf_magic "$PREFIX/bin/claude")"
}
test_resolv_shim_installed() {
  assertTrue 'resolv-redirect.so installed' \
    "[ -f '$PREFIX/lib/claude-code-termux/resolv-redirect.so' ]"
}
test_resolv_shim_is_elf() {
  assertEquals 'resolv-redirect.so is an ELF' \
    7f454c46 "$(elf_magic "$PREFIX/lib/claude-code-termux/resolv-redirect.so")"
}
# The crux of #25: the shim must carry no DT_NEEDED (a libdl.so dep would break
# the glibc ld.so load; see src/resolv-shim.c). The startup tests catch this
# end-to-end too, but this pinpoints a regression to the shim.
test_resolv_shim_has_no_dt_needed() {
  local needed rc
  # No 2>/dev/null: a patchelf failure must surface, not be swallowed into an
  # empty (assertNull-passing) result. Assert it ran before trusting the output.
  needed=$(LD_PRELOAD='' "$patchelf" --print-needed \
    "$PREFIX/lib/claude-code-termux/resolv-redirect.so")
  rc=$?
  assertEquals 'patchelf --print-needed ran' 0 "$rc"
  assertNull 'resolv-redirect.so has no DT_NEEDED (no libdl.so)' "$needed"
}
test_execpath_shim_installed() {
  assertTrue 'execpath-redirect.so installed' \
    "[ -f '$PREFIX/lib/claude-code-termux/execpath-redirect.so' ]"
}
test_execpath_shim_is_elf() {
  assertEquals 'execpath-redirect.so is an ELF' \
    7f454c46 "$(elf_magic "$PREFIX/lib/claude-code-termux/execpath-redirect.so")"
}
# Same constraint as the resolv shim: a DT_NEEDED (libdl.so) would break the
# glibc ld.so load. See src/execpath-shim.c.
test_execpath_shim_has_no_dt_needed() {
  local needed rc
  needed=$(LD_PRELOAD='' "$patchelf" --print-needed \
    "$PREFIX/lib/claude-code-termux/execpath-redirect.so")
  rc=$?
  assertEquals 'patchelf --print-needed ran' 0 "$rc"
  assertNull 'execpath-redirect.so has no DT_NEEDED (no libdl.so)' "$needed"
}
test_launcher_shim_installed() {
  assertTrue 'launcher-redirect.so installed' "[ -f '$launcher_shim' ]"
}
test_launcher_shim_is_elf() {
  assertEquals 'launcher-redirect.so is an ELF' 7f454c46 "$(elf_magic "$launcher_shim")"
}
test_bootstrap_installed() {
  assertTrue 'bootstrap.sh installed + executable' \
    "[ -x '$PREFIX/libexec/claude-code-termux/bootstrap.sh' ]"
}
test_config_dropin_dir_installed() {
  assertTrue 'claude-code-termux.conf.d installed' \
    "[ -d '$PREFIX/etc/claude-code-termux.conf.d' ]"
}
test_runtime_deps_installed() {
  assertTrue 'jq on PATH' 'command -v jq >/dev/null'
  assertTrue 'patchelf installed' "[ -x '$patchelf' ]"
}
test_patched_binary_present() {
  assertTrue 'patched binary present + executable' \
    "[ -x '$PREFIX/opt/claude-code-termux/current' ]"
}
test_patched_binary_is_elf() {
  assertEquals 'patched binary is an ELF' \
    7f454c46 "$(elf_magic "$PREFIX/opt/claude-code-termux/current")"
}

# --- settings.json merge (the shebang fix's mechanism) ----------------------
# postinst writes the LD_PRELOAD re-export — so Claude's subprocesses inherit
# termux-exec and `#!/usr/bin/env …` shebangs resolve — and disables autoUpdates.
test_settings_exists() {
  assertTrue 'settings.json exists' "[ -f '$settings' ]"
}
test_settings_autoupdates_disabled() {
  assertTrue 'autoUpdates disabled' \
    "jq -e '.autoUpdates == false' '$settings' >/dev/null"
}
test_settings_ld_preload_present() {
  assertTrue 'LD_PRELOAD re-export present' \
    "jq -e '.env.LD_PRELOAD | test(\"libtermux-exec\")' '$settings' >/dev/null"
}
# The launcher shim must precede termux-exec: its execve resolves the next one
# with RTLD_NEXT, so termux-exec keeps handling every exec the shim forwards.
test_settings_ld_preload_leads_with_launcher_shim() {
  assertEquals 'LD_PRELOAD re-export leads with the launcher shim' \
    "$launcher_shim:$preload_lib" "$(jq -r '.env.LD_PRELOAD' "$settings")"
}
test_settings_preserves_existing_keys() {
  assertTrue 'settings.json merge preserves pre-existing keys' \
    "jq -e '.permissions.allow | index(\"Bash(echo:*)\")' '$settings' >/dev/null"
}

# postinst resolves the termux-exec preload lib by name, since it varies across
# termux-exec versions (libtermux-exec-ld-preload.so on 2.x, only the legacy
# libtermux-exec.so on 1.x). The install above already covered the modern name;
# these drive postinst in an isolated PREFIX/HOME — with the post-merge steps
# (link-native, bootstrap ensure) stubbed out — so only the settings merge runs,
# exercising the fallback and the no-lib branch without network or real state.
_run_isolated_postinst() { # $1 = fake root; caller pre-creates $1/lib/*
  local root="$1"
  mkdir -p "$root/libexec/claude-code-termux" "$root/home"
  printf '#!%s\nexit 0\n' "$PREFIX/bin/bash" \
    >"$root/libexec/claude-code-termux/link-native.sh"
  printf '#!%s\nexit 0\n' "$PREFIX/bin/bash" \
    >"$root/libexec/claude-code-termux/bootstrap.sh"
  chmod +x "$root/libexec/claude-code-termux/"*.sh
  # postinst sources the real loader from its PREFIX.
  cp "$PWD/package/payload/libexec/config.sh" "$root/libexec/claude-code-termux/"
  PREFIX="$root" HOME="$root/home" bash "$PWD/package/postinst" configure 2>/dev/null
}
test_postinst_falls_back_to_legacy_preload_lib() {
  local root
  root=$(mktemp -d)
  mkdir -p "$root/lib"
  : >"$root/lib/libtermux-exec.so" # only the legacy name present
  _run_isolated_postinst "$root"
  assertEquals 'falls back to legacy libtermux-exec.so when modern name absent' \
    "$root/lib/claude-code-termux/launcher-redirect.so:$root/lib/libtermux-exec.so" \
    "$(jq -r '.env.LD_PRELOAD' "$root/home/.claude/settings.json")"
  rm -rf "$root"
}
test_postinst_skips_preload_when_no_lib() {
  local root s
  root=$(mktemp -d)
  mkdir -p "$root/lib" # no preload lib at all
  _run_isolated_postinst "$root"
  s="$root/home/.claude/settings.json"
  assertEquals 'no LD_PRELOAD written when no termux-exec lib found' false \
    "$(jq -c '(.env // {}) | has("LD_PRELOAD")' "$s")"
  assertTrue 'autoUpdates still disabled when no lib found' \
    "jq -e '.autoUpdates == false' '$s' >/dev/null"
  rm -rf "$root"
}
test_postinst_clears_stale_preload_when_no_lib() {
  local root s
  root=$(mktemp -d)
  mkdir -p "$root/lib" "$root/home/.claude" # no preload lib present
  # A prior install left a now-missing preload path; with no lib found the merge
  # must clear it, not leave subprocess exec armed with a missing library.
  printf '{"env":{"FOO":"bar","LD_PRELOAD":"/gone/libtermux-exec-ld-preload.so"}}\n' \
    >"$root/home/.claude/settings.json"
  _run_isolated_postinst "$root"
  s="$root/home/.claude/settings.json"
  assertEquals 'stale LD_PRELOAD removed when no lib found' false \
    "$(jq -c '.env | has("LD_PRELOAD")' "$s")"
  assertEquals 'unrelated env keys preserved' bar "$(jq -r '.env.FOO' "$s")"
  rm -rf "$root"
}

# postrm takes the launcher shim back out of env.LD_PRELOAD on removal: the
# library goes with the package, and bionic's linker refuses to start a process
# whose preload is missing. Driven in an isolated PREFIX/HOME like the postinst
# tests above; the fake root holds no package files, so postrm's cleanup of the
# binary directory and native symlink finds nothing to remove.
_run_isolated_postrm() { # $1 = fake root, $2 = settings JSON; extra env via caller
  local root="$1"
  mkdir -p "$root/home/.claude"
  printf '%s\n' "$2" >"$root/home/.claude/settings.json"
  PREFIX="$root" HOME="$root/home" bash "$PWD/package/postrm" remove 2>/dev/null
}
test_postrm_drops_launcher_shim_from_preload() {
  local root
  root=$(mktemp -d)
  _run_isolated_postrm "$root" \
    "{\"env\":{\"LD_PRELOAD\":\"$root/lib/claude-code-termux/launcher-redirect.so:/x/libtermux-exec-ld-preload.so:/y/user.so\"}}"
  assertEquals 'postrm keeps every preload entry but the launcher shim' \
    '/x/libtermux-exec-ld-preload.so:/y/user.so' \
    "$(jq -r '.env.LD_PRELOAD' "$root/home/.claude/settings.json")"
  rm -rf "$root"
}
# Both linkers also split LD_PRELOAD on spaces, so a hand-edited value can hold
# the shim between space-separated entries.
test_postrm_drops_launcher_shim_between_spaces() {
  local root
  root=$(mktemp -d)
  _run_isolated_postrm "$root" \
    "{\"env\":{\"LD_PRELOAD\":\"/w/first.so $root/lib/claude-code-termux/launcher-redirect.so /y/user.so:/x/libtermux-exec-ld-preload.so\"}}"
  assertEquals 'postrm drops a space-separated launcher shim' \
    '/w/first.so:/y/user.so:/x/libtermux-exec-ld-preload.so' \
    "$(jq -r '.env.LD_PRELOAD' "$root/home/.claude/settings.json")"
  rm -rf "$root"
}
test_postrm_deletes_preload_left_empty() {
  local root
  root=$(mktemp -d)
  _run_isolated_postrm "$root" \
    "{\"env\":{\"FOO\":\"bar\",\"LD_PRELOAD\":\"$root/lib/claude-code-termux/launcher-redirect.so\"}}"
  assertEquals 'postrm deletes LD_PRELOAD once only the shim was in it' \
    '{"FOO":"bar"}' "$(jq -c '.env' "$root/home/.claude/settings.json")"
  rm -rf "$root"
}
test_postrm_leaves_settings_when_skipped() {
  local root json
  root=$(mktemp -d)
  json="{\"env\":{\"LD_PRELOAD\":\"$root/lib/claude-code-termux/launcher-redirect.so\"}}"
  CLAUDE_CODE_SKIP_SETTINGS=1 _run_isolated_postrm "$root" "$json"
  assertEquals 'postrm leaves settings.json alone under CLAUDE_CODE_SKIP_SETTINGS' \
    "$json" "$(jq -c . "$root/home/.claude/settings.json")"
  rm -rf "$root"
}

# --- Native-path symlink ----------------------------------------------------
# postinst symlinks ~/.local/bin/claude → the launcher (not the patched binary)
# so Claude's installMethod=native health check passes with the env setup intact.
test_native_path_is_symlink() {
  assertTrue 'native path is a symlink' "[ -L '$native_link' ]"
}
test_native_symlink_targets_launcher() {
  assertEquals 'native symlink → launcher' \
    "$PREFIX/bin/claude" "$(readlink "$native_link")"
}

# --- Behavior (the fixes) ---------------------------------------------------
test_startup() {
  assertTrue 'startup: claude --version' \
    "'$PREFIX/bin/claude' --version >/dev/null 2>&1"
}

# Runtime-init crash guard. `--version`/`--help` are fast paths that exit before
# Bun spins up its event loop, so they stay green even when the bundled runtime
# can't boot on this kernel — exactly how Claude 2.1.181's Bun 1.4.0 bump
# (epoll_pwait2 with no ENOSYS fallback, bun#32489) slipped past CI as a
# segfault-at-startup ("Bun has crashed") for every real session while
# `claude --version` kept exiting 0. `mcp list` boots the full runtime (event
# loop + HTTP thread) and exits cleanly with no servers configured — no network
# or API auth — so a future runtime that can't start on Termux fails the build
# instead of shipping. See anthropics/claude-code#50270.
test_startup_boots_runtime() {
  local out
  out=$("$PREFIX/bin/claude" mcp list 2>&1)
  assertEquals 'mcp list boots the runtime and exits 0' 0 "$?"
  assertNotContains 'runtime boots without a Bun crash' "$out" 'Bun has crashed'
}

# grep/find dispatch: Claude routes its embedded tools by argv[0]. The compiled
# wrapper must preserve argv[0] through execv to reach ripgrep/bfs — the core
# fix. A bash wrapper would arrive as argv[0]=bash and never dispatch.
test_argv0_rg_dispatches_to_ripgrep() {
  local out
  out=$( (exec -a rg "$PREFIX/bin/claude" --version) 2>&1)
  assertEquals 'argv[0]=rg exits successfully' 0 "$?"
  assertContains 'argv[0]=rg dispatches to ripgrep' "$out" ripgrep
}
test_argv0_bfs_dispatches_to_bfs() {
  local out
  out=$( (exec -a bfs "$PREFIX/bin/claude" --version) 2>&1)
  assertEquals 'argv[0]=bfs exits successfully' 0 "$?"
  assertContains 'argv[0]=bfs dispatches to bfs' "$out" bfs
}

# LD_PRELOAD clearing: termux-exec is preloaded into every Termux shell. The
# wrapper must unset it before exec'ing the glibc binary, or ld.so crashes on
# termux-exec's text-script libc.so. A clean startup with it preloaded proves it.
test_preload_lib_present() {
  assertTrue 'termux-exec preload lib present' "[ -e '$preload_lib' ]"
}
test_startup_with_ld_preload_set() {
  assertTrue 'startup with LD_PRELOAD set' \
    "LD_PRELOAD='$preload_lib' '$PREFIX/bin/claude' --version >/dev/null 2>&1"
}

# resolv redirect: compile a shim variant with temp sentinels (the probe
# pattern) + a tiny opener, then prove fopen(SRC) is rewritten to DST (SRC
# absent, so an unredirected open misses). Exercises src/resolv-shim.c directly,
# independent of a c-ares-affected Claude version. See #25.
test_resolv_redirect_rewrites_configured_path() {
  local dir src dst rc
  dir=$(mktemp -d)
  src="$dir/sys-resolv.conf" # stands in for the absolute /etc/resolv.conf
  dst="$dir/prefix-resolv.conf"
  printf 'nameserver 203.0.113.1\n' >"$dst" # marker; src intentionally absent
  clang -O2 -Wall -Wextra -Werror -shared -fPIC -nostdlib -ffreestanding \
    -fno-stack-protector -fno-builtin \
    -DRESOLV_SRC="\"$src\"" -DRESOLV_DST="\"$dst\"" \
    -o "$dir/resolv-redirect.so" src/resolv-shim.c 2>"$dir/cc.log"
  rc=$?
  assertEquals "resolv shim test build ($(cat "$dir/cc.log"))" 0 "$rc"
  cat >"$dir/opener.c" <<'EOF'
#include <stdio.h>
int main(int argc, char **argv) {
  FILE *f = fopen(argv[1], "r");
  if (!f) { puts("MISS"); return 1; }
  char b[64];
  if (!fgets(b, sizeof b, f)) b[0] = '\0';
  fputs(b, stdout);
  fclose(f);
  return 0;
}
EOF
  clang -O2 -o "$dir/opener" "$dir/opener.c" 2>/dev/null
  assertEquals 'opener test build' 0 $?
  assertEquals 'absent source path misses without the shim' \
    MISS "$("$dir/opener" "$src" 2>&1)"
  assertContains 'shim redirects fopen(SRC) to the configured target' \
    "$(LD_PRELOAD="$dir/resolv-redirect.so" "$dir/opener" "$src" 2>&1)" '203.0.113.1'
  rm -rf "$dir"
}

# execpath redirect: compile a shim variant with a sentinel launcher path (the
# probe pattern) + a spawner that posix_spawns `env` with a chosen environment,
# then prove CLAUDE_CODE_EXECPATH is rewritten in the child. This is the fix for
# #61 — the embedded ugrep/bfs re-exec reads that variable, and pointing it at
# the raw binary rather than the launcher is what crashes glibc's ld.so.
# Exercises src/execpath-shim.c directly, independent of a Claude version.
test_execpath_redirect_rewrites_child_env() {
  local dir rc
  dir=$(mktemp -d)
  clang -O2 -Wall -Wextra -Werror -shared -fPIC -nostdlib -ffreestanding \
    -fno-stack-protector -fno-builtin \
    -DLAUNCHER_PATH='"/SENTINEL_LAUNCHER"' -DBINARY_DIR='"/SENTINEL_BINARY_DIR/"' \
    -o "$dir/execpath-redirect.so" src/execpath-shim.c 2>"$dir/cc.log"
  rc=$?
  assertEquals "execpath shim test build ($(cat "$dir/cc.log"))" 0 "$rc"
  # Spawns Termux's `env` so the child's environment is printed verbatim. argv[1]
  # picks whether CLAUDE_CODE_EXECPATH is present in the environment handed to
  # posix_spawn, covering both the replace and the leave-alone path. The
  # prototypes are declared here rather than taken from <spawn.h>/<sys/wait.h>:
  # bionic gates its posix_spawn declaration behind __ANDROID_API__ >= 28, and
  # the toolchain in the container targets lower. pid_t is int on aarch64.
  cat >"$dir/spawner.c" <<EOF
extern int posix_spawn(int *, const char *, const void *, const void *,
                       char *const *, char *const *);
extern int waitpid(int, int *, int);
int main(int argc, char **argv) {
  char *with[] = {"CLAUDE_CODE_EXECPATH=/ORIGINAL_BINARY", "MARKER=1", 0};
  char *without[] = {"MARKER=1", 0};
  char *args[] = {"env", 0};
  char **e = (argc > 1 && argv[1][0] == 'n') ? without : with;
  int pid, status;
  if (posix_spawn(&pid, "$PREFIX/bin/env", 0, 0, args, e) != 0) return 1;
  waitpid(pid, &status, 0);
  return 0;
}
EOF
  clang -O2 -o "$dir/spawner" "$dir/spawner.c" 2>"$dir/spawner.log"
  rc=$?
  assertEquals "spawner test build ($(cat "$dir/spawner.log"))" 0 "$rc"
  assertContains 'child keeps the original value without the shim' \
    "$("$dir/spawner" 2>&1)" 'CLAUDE_CODE_EXECPATH=/ORIGINAL_BINARY'
  assertContains 'shim rewrites CLAUDE_CODE_EXECPATH to the launcher' \
    "$(LD_PRELOAD="$dir/execpath-redirect.so" "$dir/spawner" 2>&1)" \
    'CLAUDE_CODE_EXECPATH=/SENTINEL_LAUNCHER'
  # Replace-only, never append: an unrelated child must not gain the variable.
  assertNotContains 'shim does not inject the variable when absent' \
    "$(LD_PRELOAD="$dir/execpath-redirect.so" "$dir/spawner" none 2>&1)" \
    'CLAUDE_CODE_EXECPATH'
  rm -rf "$dir"
}

# Session spawn: `claude remote-control` spawns process.execPath, the bare
# binary, for each session, and the child inherits the termux-exec preload from
# settings.json. Spawn the bare binary as ugrep with that environment from a
# process carrying the installed execpath shim: without the redirect, the glibc
# ld.so aborts with "invalid ELF header". Counting a match proves the spawn went
# through the launcher with argv[0] intact.
test_execpath_redirect_routes_bare_binary_spawn() {
  local dir rc out
  dir=$(mktemp -d)
  printf 'foo\n' >"$dir/haystack"
  # Prototypes declared rather than taken from <spawn.h>/<sys/wait.h>, as in the
  # spawner above.
  cat >"$dir/spawner.c" <<EOF
extern int posix_spawn(int *, const char *, const void *, const void *,
                       char *const *, char *const *);
extern int waitpid(int, int *, int);
int main(int argc, char **argv) {
  char *env[] = {"LD_PRELOAD=$preload_lib", 0};
  char *args[] = {"ugrep", "-G", "-c", "foo", argv[2], 0};
  int pid, status;
  (void)argc;
  if (posix_spawn(&pid, argv[1], 0, 0, args, env) != 0) return 9;
  waitpid(pid, &status, 0);
  return (status >> 8) & 0xff;
}
EOF
  clang -O2 -o "$dir/spawner" "$dir/spawner.c" 2>"$dir/spawner.log"
  rc=$?
  assertEquals "spawner test build ($(cat "$dir/spawner.log"))" 0 "$rc"
  out=$(LD_PRELOAD="$PREFIX/lib/claude-code-termux/execpath-redirect.so" \
    "$dir/spawner" "$PREFIX/opt/claude-code-termux/$installed" "$dir/haystack" 2>&1)
  assertEquals 'bare-binary spawn reaches embedded ugrep via the launcher' 1 "$out"
  rm -rf "$dir"
}
# Without a settings.json preload, the launcher inherits Claude's own
# LD_PRELOAD, so the execpath shim loads into the launcher too. Where bionic's
# execv reaches the interposed execve, as it does in this container, redirecting
# the launcher's exec of the binary would restart the launcher forever. The
# timeout turns that loop into a failure instead of a hung suite.
test_launcher_starts_with_execpath_shim_preloaded() {
  assertTrue 'launcher starts with the execpath shim preloaded' \
    "LD_PRELOAD='$PREFIX/lib/claude-code-termux/execpath-redirect.so' timeout 60 '$PREFIX/bin/claude' --version >/dev/null 2>&1"
}

# launcher redirect: with the tengu_playful_dusk gate on, the shell snapshot
# bakes the bare binary's path into its grep/find functions, so rewriting
# CLAUDE_CODE_EXECPATH no longer reaches the re-exec. Replay that re-exec in a
# shell carrying the LD_PRELOAD postinst writes: without the shim, the glibc
# ld.so loads termux-exec and aborts with "invalid ELF header". Counting a match
# proves argv[0]=ugrep survived the detour through the launcher.
test_launcher_redirect_dispatches_bare_binary_exec() {
  local dir out
  dir=$(mktemp -d)
  printf 'foo\n' >"$dir/haystack"
  # shellcheck disable=SC2016 # $1/$2 expand in the inner shell
  out=$(LD_PRELOAD="$launcher_shim:$preload_lib" bash -c \
    '(exec -a ugrep "$1" -G -c foo "$2")' _ \
    "$PREFIX/opt/claude-code-termux/$installed" "$dir/haystack" 2>&1)
  assertEquals 'bare-binary exec reaches embedded ugrep via the launcher' 1 "$out"
  rm -rf "$dir"
}
# The shim must be loaded in the process that calls execve, so preload it into
# bash and let bash exec the unrelated program.
test_launcher_redirect_leaves_other_execs_alone() {
  # shellcheck disable=SC2016 # $1 expands in the inner shell
  assertContains 'unrelated exec runs its own program' \
    "$(LD_PRELOAD="$launcher_shim:$preload_lib" bash -c '"$1" MARKER=1' _ \
      "$PREFIX/bin/env" 2>&1)" \
    'MARKER=1'
}

# TMPDIR injection: Termux has no writable /tmp, so the wrapper sets TMPDIR +
# CLAUDE_CODE_TMPDIR (only when unset). The probe (BINARY=env) prints the env the
# wrapper hands to the exec'd process.
test_tmpdir_injected_when_unset() {
  assertContains 'TMPDIR injected when unset' \
    "$(env -u TMPDIR -u CLAUDE_CODE_TMPDIR "$probe")" 'TMPDIR=/PROBE_TMPDIR'
}
test_claude_code_tmpdir_injected_when_unset() {
  assertContains 'CLAUDE_CODE_TMPDIR injected when unset' \
    "$(env -u TMPDIR -u CLAUDE_CODE_TMPDIR "$probe")" 'CLAUDE_CODE_TMPDIR=/PROBE_TMPDIR'
}
test_tmpdir_preserved_when_set() {
  assertContains 'TMPDIR preserved when already set' \
    "$(TMPDIR=/keep "$probe")" 'TMPDIR=/keep'
}
test_claude_code_tmpdir_preserved_when_set() {
  assertContains 'CLAUDE_CODE_TMPDIR preserved when already set' \
    "$(CLAUDE_CODE_TMPDIR=/keep-cc "$probe")" 'CLAUDE_CODE_TMPDIR=/keep-cc'
}

# TZ injection: the glibc binary can't read Android's timezone, so the wrapper
# exports persist.sys.timezone as TZ (only when TZ is unset, and only when the
# property is set — termux-docker may lack it, so the expectation follows it).
test_tz_mirrors_system_timezone_when_unset() {
  local zone
  zone="$(getprop persist.sys.timezone 2>/dev/null || true)"
  assertEquals 'TZ mirrors persist.sys.timezone when unset' \
    "${zone:+TZ=$zone}" "$(env -u TZ "$probe" | grep '^TZ=' || true)"
}
test_tz_preserved_when_set() {
  assertContains 'TZ preserved when already set' \
    "$(TZ=Europe/Paris "$probe")" 'TZ=Europe/Paris'
}
# The date Claude puts in its system prompt under zone $2, read from the request
# it sends the mock API in directory $1.
prompt_date() {
  rm -f "$1"/req-*
  TZ=$2 ANTHROPIC_API_KEY=sk-ant-e2e ANTHROPIC_BASE_URL="http://127.0.0.1:$(cat "$1/port")" \
    timeout 60 "$PREFIX/bin/claude" -p hi >/dev/null 2>&1
  cat "$1"/req-* 2>/dev/null | grep -oE "Today's date is [0-9]{4}-[0-9]{2}-[0-9]{2}" |
    head -1 | grep -oE '[0-9]{4}-[0-9]{2}-[0-9]{2}'
}

# The TZ fix holds only if Bun resolves a zone name from its bundled ICU data,
# since Termux ships no zoneinfo files. Since 2.1.353 the binary runs no injected
# code (BUN_OPTIONS preloads and BUN_BE_BUN are ignored), so this reads the date
# Claude puts in its system prompt, sent to a mock API, under two zones 26 hours
# apart, so UTC+14's date is always the later one. A zone Bun couldn't resolve
# falls back to UTC, giving both the same date, or the opposite order if the two
# runs straddle UTC midnight.
test_binary_resolves_tz_zone_name() {
  local dir mock east west
  dir=$(mktemp -d)
  node - "$dir" <<'EOF' &
// Records each request, then rejects the key so Claude stops without retrying
const http = require('node:http');
const fs = require('node:fs');
const [dir] = process.argv.slice(2);
let count = 0;
const server = http.createServer((req, res) => {
  let body = '';
  req.on('data', chunk => { body += chunk; });
  req.on('end', () => {
    fs.writeFileSync(`${dir}/req-${count++}`, body);
    res.writeHead(401, { 'content-type': 'application/json' });
    res.end('{"type":"error","error":{"type":"authentication_error","message":"e2e"}}');
  });
});
server.listen(0, '127.0.0.1', () => fs.writeFileSync(`${dir}/port`, String(server.address().port)));
EOF
  mock=$!
  for _ in 1 2 3 4 5 6 7 8 9 10; do
    [ -s "$dir/port" ] && break
    sleep 0.5
  done
  east=$(prompt_date "$dir" Pacific/Kiritimati)
  west=$(prompt_date "$dir" Etc/GMT+12)
  kill "$mock"
  assertNotNull 'prompt date read under UTC+14' "$east"
  assertNotNull 'prompt date read under UTC-12' "$west"
  # ISO dates order as strings
  [[ $east > $west ]]
  assertTrue "binary resolves TZ zone names (UTC+14 $east, UTC-12 $west)" $?
}

# Conditional update: claude-code-termux-update must re-fetch ONLY when the
# resolved version differs from what's installed (so it's safe to schedule).
test_update_short_circuits_on_same_version() {
  local out
  out=$(CLAUDE_CODE_VERSION="${installed#claude-}" claude-code-termux-update 2>&1)
  assertEquals 'update short-circuit exits successfully' 0 "$?"
  assertContains 'update short-circuits on same version' "$out" 'already current'
}

# Preflight: when the device can't exec a patched-interpreter glibc binary, the
# fetch must abort with a clear message BEFORE the multi-MB download rather than
# failing mid-patch. Drive bootstrap against a stub patchelf that emits the
# kernel's rejection signature, in an isolated PREFIX/GLIBC_PREFIX so no real
# state or network is touched (version pinned → no release lookup; the abort
# lands before any download).
test_preflight_aborts_when_glibc_exec_fails() {
  local fake out
  fake=$(mktemp -d)
  mkdir -p "$fake/glibc/bin" "$fake/glibc/lib" "$fake/opt/claude-code-termux"
  cat >"$fake/glibc/bin/patchelf" <<EOF
#!$PREFIX/bin/bash
echo 'CANNOT LINK EXECUTABLE "x": library "libstdc++.so.6" not found' >&2
exit 1
EOF
  chmod +x "$fake/glibc/bin/patchelf"
  : >"$fake/glibc/lib/ld-linux-aarch64.so.1"
  # Resolve the (installed) bootstrap path up front: the inline assignments below
  # set the child's environment, so referencing $PREFIX in the same command would
  # see the real prefix, not $fake (and shellcheck SC2097/SC2098 would flag it).
  local boot="$PREFIX/libexec/claude-code-termux/bootstrap.sh"
  out=$(PREFIX="$fake" GLIBC_PREFIX="$fake/glibc" CLAUDE_CODE_VERSION=9.9.9 \
    "$boot" --force 2>&1)
  assertNotEquals 'preflight aborts with non-zero status' 0 "$?"
  assertContains 'preflight surfaces the cannot-run message' \
    "$out" "can't run on this device"
  assertNotContains 'preflight aborts before downloading' "$out" 'Downloading'
  rm -rf "$fake"
}

# --- State-mutating checks (kept last; order matters) -----------------------
# Self-heal: the update reconciles ~/.local/bin/claude → the launcher (via
# link-native.sh) before updating, so a clobbered symlink recovers without a
# reinstall. Pinned to the installed version so it short-circuits the fetch.
test_update_self_heals_native_symlink() {
  ln -sfn /nonexistent "$native_link"
  CLAUDE_CODE_VERSION="${installed#claude-}" claude-code-termux-update >/dev/null 2>&1
  assertEquals 'update self-heals the native symlink' \
    "$PREFIX/bin/claude" "$(readlink "$native_link")"
}

# Binary cache: when CLAUDE_CODE_CACHE_DIR is set the initial install populated
# it, so a forced re-fetch reuses the cached bytes ("Using cached") rather than
# re-download — while still re-patching. Skipped (the --force is not even run)
# when no cache dir is configured, e.g. a bare local invocation.
test_forced_refetch_reuses_cache() {
  if [ -z "${CLAUDE_CODE_CACHE_DIR:-}" ]; then
    echo "skip: CLAUDE_CODE_CACHE_DIR unset — not exercising the cache path" >&2
    return 0
  fi
  local out
  out=$(CLAUDE_CODE_VERSION="${installed#claude-}" claude-code-termux-update --force 2>&1)
  assertEquals 'forced re-fetch exits successfully' 0 "$?"
  assertContains 'forced re-fetch reuses the binary cache' "$out" 'Using cached'
}

# ensure repair: ensure must re-patch a present, executable `current` whose ELF
# interpreter was never repointed (a stock/half-patched binary) — a state `[ -x ]`
# alone calls healthy. Corrupt the interpreter, run ensure pinned to the installed
# version, and assert it is restored (reusing the cache when one is configured).
test_ensure_repairs_mis_interpreted_binary() {
  local target out
  target=$(readlink -f "$PREFIX/opt/claude-code-termux/current")
  LD_PRELOAD='' "$patchelf" --set-interpreter /lib/ld-linux-aarch64.so.1 "$target"
  # Guard the setup: if the corruption silently failed, ensure would see a
  # healthy binary and the test would pass without exercising the repair.
  assertEquals 'setup: interpreter corrupted before ensure' /lib/ld-linux-aarch64.so.1 \
    "$(LD_PRELOAD='' "$patchelf" --print-interpreter "$target")"
  out=$(CLAUDE_CODE_VERSION="${installed#claude-}" \
    "$PREFIX/libexec/claude-code-termux/bootstrap.sh" ensure 2>&1)
  assertEquals 'ensure exits successfully' 0 "$?"
  assertEquals 'ensure re-patches a mis-interpreted binary' "$glibc_ld" \
    "$(LD_PRELOAD='' "$patchelf" --print-interpreter "$PREFIX/opt/claude-code-termux/current")"
  if [ -n "${CLAUDE_CODE_CACHE_DIR:-}" ]; then
    assertContains 'ensure repair reuses the binary cache' "$out" 'Using cached'
  fi
}

# shUnit2 parses "$@" for test-name filters; clear the forwarded version arg so
# it runs the whole suite, then hand control to the framework (which discovers
# the test_* functions above and prints the run summary).
set --
# shellcheck source=/dev/null
. ./vendor/shunit2
