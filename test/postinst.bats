#!/usr/bin/env bats
#
# Hermetic unit tests for postinst's configuration handling. Each test runs the
# real postinst against a fake PREFIX holding the real config loader and stubs
# for the scripts postinst calls, so nothing touches the network or the
# device's install.

setup() {
  bats_load_library bats-support
  bats_load_library bats-assert
  # Without jq postinst never touches settings.json, so a skip test would pass
  # whether or not the skip works.
  command -v jq >/dev/null || fail 'jq is required: postinst merges settings with it'
  # A developer's own CLAUDE_CODE_SETTINGS would point postinst at their real
  # settings file.
  unset CLAUDE_CODE_SETTINGS CLAUDE_CODE_SKIP_SETTINGS CLAUDE_CODE_VERSION
}

# Builds a fake PREFIX and prints its path. bootstrap.sh appends each mode it
# is called with to $root/bootstrap.modes and exits with $1, so a test can
# stand in a failed fetch.
fake_prefix() { # $1 = bootstrap.sh exit status (default 0)
  local root="$BATS_TEST_TMPDIR/usr" libexec
  libexec="$root/libexec/claude-code-termux"
  mkdir -p "$libexec" "$root/etc/claude-code-termux.conf.d" "$root/lib" \
    "$BATS_TEST_TMPDIR/home/.claude"
  cp "$BATS_TEST_DIRNAME/../package/payload/libexec/config.sh" "$libexec/"
  printf '#!%s\nexit 0\n' "$BASH" >"$libexec/link-native.sh"
  cat >"$libexec/bootstrap.sh" <<EOF
#!$BASH
printf '%s\n' "\$1" >>'$root/bootstrap.modes'
exit ${1:-0}
EOF
  chmod +x "$libexec/link-native.sh" "$libexec/bootstrap.sh"
  printf '%s' "$root"
}

run_postinst() { # $1 = fake PREFIX
  PREFIX="$1" HOME="$BATS_TEST_TMPDIR/home" \
    bash "$BATS_TEST_DIRNAME/../package/postinst" configure
}

@test "a drop-in setting CLAUDE_CODE_SKIP_SETTINGS leaves settings.json untouched" {
  local root settings="$BATS_TEST_TMPDIR/home/.claude/settings.json"
  root=$(fake_prefix)
  printf 'CLAUDE_CODE_SKIP_SETTINGS=1\n' >"$root/etc/claude-code-termux.conf.d/skip.conf"
  printf '{"owned":"by a dotfile manager"}\n' >"$settings"
  run run_postinst "$root"
  assert_success
  assert_equal "$(cat "$settings")" '{"owned":"by a dotfile manager"}'
}

@test "postinst succeeds with the update hint when a pinned fetch fails" {
  local root
  root=$(fake_prefix 1)
  printf 'CLAUDE_CODE_VERSION=2.1.153\n' >"$root/etc/claude-code-termux.conf.d/pin.conf"
  run run_postinst "$root"
  assert_success
  assert_output --partial "Run 'claude-code-termux-update' when online."
}

@test "postinst succeeds with the update hint when an unpinned fetch fails" {
  local root
  root=$(fake_prefix 1)
  run run_postinst "$root"
  assert_success
  assert_output --partial "Run 'claude-code-termux-update' when online."
}

@test "postinst updates to a pinned version before ensuring the binary" {
  local root
  root=$(fake_prefix)
  printf 'CLAUDE_CODE_VERSION=2.1.153\n' >"$root/etc/claude-code-termux.conf.d/pin.conf"
  run_postinst "$root"
  assert_equal "$(cat "$root/bootstrap.modes")" $'update\nensure'
}

@test "postinst only ensures a binary when no version is pinned" {
  local root
  root=$(fake_prefix)
  run_postinst "$root"
  assert_equal "$(cat "$root/bootstrap.modes")" ensure
}
