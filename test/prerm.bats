#!/usr/bin/env bats
#
# Hermetic unit tests for prerm's settings.json cleanup. Each test runs the real
# prerm against a fake PREFIX holding the real config loader, so nothing touches
# the device's install or the developer's own settings.

setup() {
  bats_load_library bats-support
  bats_load_library bats-assert
  # Without jq prerm never touches settings.json, so a skip test would pass
  # whether or not the skip works.
  command -v jq >/dev/null || fail 'jq is required: prerm edits settings with it'
  # A developer's own CLAUDE_CODE_SETTINGS would point prerm at their real
  # settings file.
  unset CLAUDE_CODE_SETTINGS CLAUDE_CODE_SKIP_SETTINGS
  root="$BATS_TEST_TMPDIR/usr"
  shim="$root/lib/claude-code-termux/launcher-redirect.so"
  settings="$BATS_TEST_TMPDIR/home/.claude/settings.json"
  mkdir -p "$root/libexec/claude-code-termux" "$root/etc/claude-code-termux.conf.d" \
    "$BATS_TEST_TMPDIR/home/.claude"
  cp "$BATS_TEST_DIRNAME/../package/payload/libexec/config.sh" \
    "$root/libexec/claude-code-termux/"
}

run_prerm() { # $1 = settings JSON
  printf '%s\n' "$1" >"$settings"
  PREFIX="$root" HOME="$BATS_TEST_TMPDIR/home" \
    bash "$BATS_TEST_DIRNAME/../package/prerm" remove
}

@test "prerm keeps every preload entry but the launcher shim" {
  run_prerm "{\"env\":{\"LD_PRELOAD\":\"$shim:/x/libtermux-exec-ld-preload.so:/y/user.so\"}}"
  assert_equal "$(jq -r '.env.LD_PRELOAD' "$settings")" \
    '/x/libtermux-exec-ld-preload.so:/y/user.so'
}

# Both linkers also split LD_PRELOAD on spaces, so a hand-edited value can hold
# the shim between space-separated entries.
@test "prerm drops a space-separated launcher shim" {
  run_prerm "{\"env\":{\"LD_PRELOAD\":\"/w/first.so $shim /y/user.so:/x/libtermux-exec-ld-preload.so\"}}"
  assert_equal "$(jq -r '.env.LD_PRELOAD' "$settings")" \
    '/w/first.so:/y/user.so:/x/libtermux-exec-ld-preload.so'
}

@test "prerm deletes LD_PRELOAD once only the shim was in it" {
  run_prerm "{\"env\":{\"FOO\":\"bar\",\"LD_PRELOAD\":\"$shim\"}}"
  assert_equal "$(jq -c '.env' "$settings")" '{"FOO":"bar"}'
}

@test "prerm leaves settings.json alone when the environment sets the skip" {
  local json="{\"env\":{\"LD_PRELOAD\":\"$shim\"}}"
  CLAUDE_CODE_SKIP_SETTINGS=1 run_prerm "$json"
  assert_equal "$(jq -c . "$settings")" "$json"
}

@test "prerm leaves settings.json alone when a drop-in sets the skip" {
  local json="{\"env\":{\"LD_PRELOAD\":\"$shim\"}}"
  printf 'CLAUDE_CODE_SKIP_SETTINGS=1\n' >"$root/etc/claude-code-termux.conf.d/skip.conf"
  run_prerm "$json"
  assert_equal "$(jq -c . "$settings")" "$json"
}

# prerm also runs on upgrade, when the shim stays installed.
@test "prerm leaves settings.json alone on upgrade" {
  local json="{\"env\":{\"LD_PRELOAD\":\"$shim\"}}"
  printf '%s\n' "$json" >"$settings"
  PREFIX="$root" HOME="$BATS_TEST_TMPDIR/home" \
    bash "$BATS_TEST_DIRNAME/../package/prerm" upgrade 1.0
  assert_equal "$(jq -c . "$settings")" "$json"
}

# A failing prerm blocks removal, so nothing a drop-in does can be allowed to
# end it.
@test "prerm succeeds when a drop-in exits" {
  printf 'exit 1\n' >"$root/etc/claude-code-termux.conf.d/broken.conf"
  run run_prerm "{\"env\":{\"LD_PRELOAD\":\"$shim\"}}"
  assert_success
}

@test "prerm leaves settings.json alone when the conffile sets the skip" {
  local json="{\"env\":{\"LD_PRELOAD\":\"$shim\"}}"
  printf 'CLAUDE_CODE_SKIP_SETTINGS=1\n' >"$root/etc/claude-code-termux.conf"
  run_prerm "$json"
  assert_equal "$(jq -c . "$settings")" "$json"
}

@test "prerm falls back to the environment's skip when the loader is missing" {
  local json="{\"env\":{\"LD_PRELOAD\":\"$shim\"}}"
  rm "$root/libexec/claude-code-termux/config.sh"
  CLAUDE_CODE_SKIP_SETTINGS=1 run run_prerm "$json"
  assert_success
  assert_equal "$(jq -c . "$settings")" "$json"
}

@test "prerm keeps a symlinked settings.json a symlink" {
  printf '{"env":{"LD_PRELOAD":"%s"}}\n' "$shim" >"$BATS_TEST_TMPDIR/dotfiles-settings.json"
  ln -s "$BATS_TEST_TMPDIR/dotfiles-settings.json" "$settings"
  PREFIX="$root" HOME="$BATS_TEST_TMPDIR/home" \
    bash "$BATS_TEST_DIRNAME/../package/prerm" remove
  assert [ -L "$settings" ]
}

@test "prerm writes the cleanup to a symlinked settings.json's target" {
  printf '{"env":{"FOO":"bar","LD_PRELOAD":"%s"}}\n' "$shim" >"$BATS_TEST_TMPDIR/dotfiles-settings.json"
  ln -s "$BATS_TEST_TMPDIR/dotfiles-settings.json" "$settings"
  PREFIX="$root" HOME="$BATS_TEST_TMPDIR/home" \
    bash "$BATS_TEST_DIRNAME/../package/prerm" remove
  assert_equal "$(jq -c .env "$BATS_TEST_TMPDIR/dotfiles-settings.json")" '{"FOO":"bar"}'
}

@test "prerm keeps settings.json's mode" {
  printf '{"env":{"LD_PRELOAD":"%s"}}\n' "$shim" >"$settings"
  chmod 0644 "$settings"
  PREFIX="$root" HOME="$BATS_TEST_TMPDIR/home" \
    bash "$BATS_TEST_DIRNAME/../package/prerm" remove
  assert_equal "$(stat -c %a "$settings")" 644
}

# Root ignores file modes, so a permission test would pass without exercising
# the path it names.
skip_as_root() {
  [ "$(id -u)" != 0 ] || skip 'root ignores file modes'
}

@test "prerm edits a linked settings.json whose directory isn't writable" {
  skip_as_root
  mkdir "$BATS_TEST_TMPDIR/readonly"
  printf '{"env":{"FOO":"bar","LD_PRELOAD":"%s"}}\n' "$shim" >"$BATS_TEST_TMPDIR/readonly/settings.json"
  chmod 0555 "$BATS_TEST_TMPDIR/readonly"
  ln -s "$BATS_TEST_TMPDIR/readonly/settings.json" "$settings"
  PREFIX="$root" HOME="$BATS_TEST_TMPDIR/home" \
    bash "$BATS_TEST_DIRNAME/../package/prerm" remove
  chmod 0755 "$BATS_TEST_TMPDIR/readonly"
  assert_equal "$(jq -c .env "$BATS_TEST_TMPDIR/readonly/settings.json")" '{"FOO":"bar"}'
}

# A failing prerm blocks removal, so a settings.json it can't write is left as
# it is.
@test "prerm leaves a read-only settings.json unchanged" {
  skip_as_root
  local json="{\"env\":{\"LD_PRELOAD\":\"$shim\"}}"
  printf '%s\n' "$json" >"$settings"
  chmod 0444 "$settings"
  run env PREFIX="$root" HOME="$BATS_TEST_TMPDIR/home" \
    bash "$BATS_TEST_DIRNAME/../package/prerm" remove
  assert_success
  assert_equal "$(jq -c . "$settings")" "$json"
}
