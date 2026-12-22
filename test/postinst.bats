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
  run_postinst_with "$1" configure
}

run_postinst_with() { # $1 = fake PREFIX, $2... = postinst arguments
  PREFIX="$1" HOME="$BATS_TEST_TMPDIR/home" \
    bash "$BATS_TEST_DIRNAME/../package/postinst" "${@:2}"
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

# prerm takes the shim out of settings.json before dpkg deletes anything, so a
# removal that fails afterwards must put it back.
@test "postinst abort-remove restores the launcher shim to LD_PRELOAD" {
  local root settings="$BATS_TEST_TMPDIR/home/.claude/settings.json"
  root=$(fake_prefix)
  : >"$root/lib/libtermux-exec-ld-preload.so"
  printf '{"env":{"LD_PRELOAD":"%s"}}\n' "$root/lib/libtermux-exec-ld-preload.so" >"$settings"
  run_postinst_with "$root" abort-remove
  assert_equal "$(jq -r '.env.LD_PRELOAD' "$settings")" \
    "$root/lib/claude-code-termux/launcher-redirect.so:$root/lib/libtermux-exec-ld-preload.so"
}

@test "postinst abort-remove leaves the binary alone" {
  local root
  root=$(fake_prefix)
  run_postinst_with "$root" abort-remove
  assert [ ! -e "$root/bootstrap.modes" ]
}

# A dotfile manager can link settings.json into its own repo, so the merge
# writes through the link rather than replacing it.
@test "postinst keeps a symlinked settings.json a symlink" {
  local root settings="$BATS_TEST_TMPDIR/home/.claude/settings.json"
  root=$(fake_prefix)
  printf '{}\n' >"$BATS_TEST_TMPDIR/dotfiles-settings.json"
  ln -s "$BATS_TEST_TMPDIR/dotfiles-settings.json" "$settings"
  run_postinst "$root"
  assert [ -L "$settings" ]
}

@test "postinst writes the merge to a symlinked settings.json's target" {
  local root settings="$BATS_TEST_TMPDIR/home/.claude/settings.json"
  root=$(fake_prefix)
  printf '{}\n' >"$BATS_TEST_TMPDIR/dotfiles-settings.json"
  ln -s "$BATS_TEST_TMPDIR/dotfiles-settings.json" "$settings"
  run_postinst "$root"
  assert_equal "$(jq -c .autoUpdates "$BATS_TEST_TMPDIR/dotfiles-settings.json")" false
}

@test "postinst keeps settings.json's mode" {
  local root settings="$BATS_TEST_TMPDIR/home/.claude/settings.json"
  root=$(fake_prefix)
  printf '{}\n' >"$settings"
  chmod 0644 "$settings"
  run_postinst "$root"
  assert_equal "$(stat -c %a "$settings")" 644
}

# Root ignores file modes, so a permission test would pass without exercising
# the path it names.
skip_as_root() {
  [ "$(id -u)" != 0 ] || skip 'root ignores file modes'
}

@test "postinst merges into a linked settings.json whose directory isn't writable" {
  skip_as_root
  local root settings="$BATS_TEST_TMPDIR/home/.claude/settings.json"
  root=$(fake_prefix)
  mkdir "$BATS_TEST_TMPDIR/readonly"
  printf '{}\n' >"$BATS_TEST_TMPDIR/readonly/settings.json"
  chmod 0555 "$BATS_TEST_TMPDIR/readonly"
  ln -s "$BATS_TEST_TMPDIR/readonly/settings.json" "$settings"
  run_postinst "$root"
  chmod 0755 "$BATS_TEST_TMPDIR/readonly"
  assert_equal "$(jq -c .autoUpdates "$BATS_TEST_TMPDIR/readonly/settings.json")" false
}

# A tool that owns a read-only settings.json, such as one in the Nix store,
# keeps it; the warning names the keys to add instead.
@test "postinst leaves a read-only settings.json unchanged" {
  skip_as_root
  local root settings="$BATS_TEST_TMPDIR/home/.claude/settings.json"
  root=$(fake_prefix)
  printf '{}\n' >"$settings"
  chmod 0444 "$settings"
  run_postinst "$root"
  assert_equal "$(cat "$settings")" '{}'
}

@test "postinst succeeds when settings.json is a link into a missing directory" {
  local root settings="$BATS_TEST_TMPDIR/home/.claude/settings.json"
  root=$(fake_prefix)
  ln -s "$BATS_TEST_TMPDIR/not-cloned-yet/settings.json" "$settings"
  run run_postinst "$root"
  assert_success
}
