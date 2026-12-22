#!/usr/bin/env bats
#
# Hermetic unit tests for the configuration loader (libexec/config.sh): which
# source a key's value comes from when the environment, the drop-ins and the
# conffile disagree. Each test builds its configuration in a temp directory.

setup() {
  bats_load_library bats-support
  bats_load_library bats-assert
  unset CLAUDE_CODE_CACHE_DIR CLAUDE_CODE_VERSION
  conf="$BATS_TEST_TMPDIR/claude-code-termux.conf"
  dropins="$BATS_TEST_TMPDIR/claude-code-termux.conf.d"
  mkdir -p "$dropins"
  printf 'CLAUDE_CODE_VERSION=1.0.0\n' >"$conf"
  # shellcheck source=/dev/null
  . "$BATS_TEST_DIRNAME/../package/payload/libexec/config.sh"
}

# Prints the version the loader settles on. The caller's environment reaches
# the loader through a prefix assignment on this call.
loaded_version() { # $1 = drop-in directory (default: the test's)
  claude_code_load_config "$conf" "${1:-$dropins}"
  printf '%s' "$CLAUDE_CODE_VERSION"
}

@test "a drop-in overrides the conffile" {
  printf 'CLAUDE_CODE_VERSION=2.0.0\n' >"$dropins/pin.conf"
  run loaded_version
  assert_output 2.0.0
}

@test "a lexically later drop-in overrides an earlier one" {
  printf 'CLAUDE_CODE_VERSION=3.0.0\n' >"$dropins/20-late.conf"
  printf 'CLAUDE_CODE_VERSION=2.0.0\n' >"$dropins/10-early.conf"
  run loaded_version
  assert_output 3.0.0
}

@test "a drop-in without the .conf suffix is ignored" {
  printf 'CLAUDE_CODE_VERSION=2.0.0\n' >"$dropins/pin.conf.dpkg-old"
  run loaded_version
  assert_output 1.0.0
}

@test "the environment overrides a drop-in" {
  printf 'CLAUDE_CODE_VERSION=2.0.0\n' >"$dropins/pin.conf"
  CLAUDE_CODE_VERSION=9.0.0 run loaded_version
  assert_output 9.0.0
}

@test "an empty environment value does not override a drop-in" {
  printf 'CLAUDE_CODE_VERSION=2.0.0\n' >"$dropins/pin.conf"
  CLAUDE_CODE_VERSION='' run loaded_version
  assert_output 2.0.0
}

@test "a missing drop-in directory leaves the conffile's value" {
  run loaded_version "$BATS_TEST_TMPDIR/absent.conf.d"
  assert_output 1.0.0
}

# Loads in a fresh shell under the strict mode bootstrap.sh runs in. A bats
# function can't stand in for it: bats runs tests where errexit is suppressed.
strict_loaded_version() {
  bash -euo pipefail -s -- "$BATS_TEST_DIRNAME/../package/payload/libexec/config.sh" \
    "$conf" "$dropins" <<'SH'
. "$1"
claude_code_load_config "$2" "$3"
printf '%s' "$CLAUDE_CODE_VERSION"
SH
}

@test "a drop-in that expands an unset variable still loads under nounset" {
  cat >"$dropins/pin.conf" <<'CONF'
CLAUDE_CODE_CACHE_DIR=$CLAUDE_CODE_TEST_UNSET/c
CLAUDE_CODE_VERSION=2.0.0
CONF
  run strict_loaded_version
  assert_output 2.0.0
}

@test "a drop-in with a failing command still loads under errexit" {
  printf 'false\nCLAUDE_CODE_VERSION=2.0.0\n' >"$dropins/pin.conf"
  run strict_loaded_version
  assert_output 2.0.0
}
