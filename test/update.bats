#!/usr/bin/env bats
#
# Hermetic unit tests for claude-code-termux-update's DSC operations. Each test
# runs the real update command and bootstrap.sh against a fake PREFIX: the
# installed "binary" is a text file naming its interpreter, which a stub
# patchelf reads back, so nothing touches the network or the device's install.

setup() {
  bats_load_library bats-support
  bats_load_library bats-assert
  unset CLAUDE_CODE_CACHE_DIR CLAUDE_CODE_VERSION
  root="$BATS_TEST_TMPDIR/usr"
  glibc="$root/glibc"
  opt="$root/opt/claude-code-termux"
  libexec="$root/libexec/claude-code-termux"
  loader="$glibc/lib/ld-linux-aarch64.so.1"
  mkdir -p "$root/bin" "$libexec" "$glibc/bin" "$glibc/lib" "$opt" \
    "$root/etc/claude-code-termux.conf.d" "$BATS_TEST_TMPDIR/home"
  local src="$BATS_TEST_DIRNAME/../package/payload"
  cp "$src/libexec/bootstrap.sh" "$src/libexec/config.sh" "$libexec/"
  cp "$src/bin/claude-code-termux-update" "$root/bin/"
  : >"$loader"
  # Records each call, so a test can show the native symlink was left alone.
  cat >"$libexec/link-native.sh" <<EOF
#!$BASH
: >'$BATS_TEST_TMPDIR/link-native.called'
EOF
  cat >"$glibc/bin/patchelf" <<EOF
#!$BASH
case "\$1" in
--print-interpreter) head -n 1 "\$2" ;;
--version) echo 'patchelf stub' ;;
esac
EOF
  # The scripts name Termux's bash in their shebang, which a host doesn't have,
  # and the repo keeps them without their execute bit; build-deb.sh sets it.
  sed -i "1s|.*|#!$BASH|" "$libexec/bootstrap.sh" "$root/bin/claude-code-termux-update"
  chmod +x "$libexec/bootstrap.sh" "$root/bin/claude-code-termux-update" \
    "$libexec/link-native.sh" "$glibc/bin/patchelf"
}

# Installs a fake Claude Code binary whose interpreter is $2.
install_binary() { # $1 = version, $2 = interpreter (default: the glibc loader)
  printf '%s\n' "${2:-$loader}" >"$opt/claude-$1"
  ln -sfn "claude-$1" "$opt/current"
}

dsc() { # $1 = operation, $2 = instance JSON
  PREFIX="$root" GLIBC_PREFIX="$glibc" HOME="$BATS_TEST_TMPDIR/home" \
    bash "$root/bin/claude-code-termux-update" --dsc "$1" <<<"$2"
}

@test "dsc get reports the installed version" {
  install_binary 2.1.153
  run dsc get '{"version":"2.1.153"}'
  assert_equal "$(jq -r .version <<<"$output")" 2.1.153
}

@test "dsc get reports a binary patched to the glibc loader" {
  install_binary 2.1.153
  run dsc get '{"version":"2.1.153"}'
  assert_equal "$(jq -r .patched <<<"$output")" true
}

@test "dsc get reports a binary with another interpreter as unpatched" {
  install_binary 2.1.153 /lib/ld-linux-aarch64.so.1
  run dsc get '{"version":"2.1.153"}'
  assert_equal "$(jq -r .patched <<<"$output")" false
}

@test "dsc get reports a missing binary as not existing" {
  run dsc get '{"version":"2.1.153"}'
  assert_equal "$(jq -r ._exist <<<"$output")" false
}

@test "dsc get reports an installed binary as existing" {
  install_binary 2.1.153
  run dsc get '{"version":"2.1.153"}'
  assert_equal "$(jq -r ._exist <<<"$output")" true
}

@test "dsc test is in desired state for a missing binary that shouldn't exist" {
  run dsc test '{"_exist":false}'
  assert_equal "$(jq -r ._inDesiredState <<<"$output")" true
}

@test "dsc test is out of desired state for a binary that shouldn't exist" {
  install_binary 2.1.153
  run dsc test '{"_exist":false}'
  assert_equal "$(jq -r ._inDesiredState <<<"$output")" false
}

@test "dsc set removes a binary that shouldn't exist" {
  install_binary 2.1.153
  dsc set '{"_exist":false}'
  assert [ ! -e "$opt/current" ]
}

@test "dsc test is in desired state for the pinned, patched version" {
  install_binary 2.1.153
  run dsc test '{"version":"2.1.153"}'
  assert_equal "$(jq -r ._inDesiredState <<<"$output")" true
}

@test "dsc test is out of desired state for another version" {
  install_binary 2.1.100
  run dsc test '{"version":"2.1.153"}'
  assert_equal "$(jq -r ._inDesiredState <<<"$output")" false
}

@test "dsc test is out of desired state for an unpatched binary" {
  install_binary 2.1.153 /lib/ld-linux-aarch64.so.1
  run dsc test '{"version":"2.1.153"}'
  assert_equal "$(jq -r ._inDesiredState <<<"$output")" false
}

# An unpinned instance would have to resolve the latest release, so every test
# would reach the network.
@test "dsc rejects an instance without a version" {
  install_binary 2.1.153
  run dsc test '{}'
  assert_failure
}

# get and test only read state; the update's symlink reconcile writes.
@test "dsc test leaves the native symlink alone" {
  install_binary 2.1.153
  dsc test '{"version":"2.1.153"}'
  assert [ ! -e "$BATS_TEST_TMPDIR/link-native.called" ]
}

# Replaces bootstrap.sh with a stub that records each mode and the version it
# sees, and fails `update` with status $1, standing in for a failed fetch.
stub_bootstrap() { # $1 = update's exit status (default 0)
  cat >"$libexec/bootstrap.sh" <<STUB
#!$BASH
printf '%s %s\n' "\$1" "\${CLAUDE_CODE_VERSION:-}" >>'$BATS_TEST_TMPDIR/bootstrap.calls'
case "\$1" in
status) echo '{"patched":true}' ;;
update) exit ${1:-0} ;;
esac
STUB
}

@test "dsc set updates to the instance's version before ensuring the binary" {
  stub_bootstrap
  dsc set '{"version":"2.1.153"}'
  assert_equal "$(grep -v '^status' "$BATS_TEST_TMPDIR/bootstrap.calls")" \
    $'update 2.1.153\nensure 2.1.153'
}

@test "dsc set fails when the fetch fails" {
  stub_bootstrap 1
  run dsc set '{"version":"2.1.153"}'
  assert_failure
}

# get only reports state, so it needs no version; dsc runs it with no input.
@test "dsc get reports the installed state without a version" {
  install_binary 2.1.153
  run dsc get '{}'
  assert_equal "$(jq -r .version <<<"$output")" 2.1.153
}

@test "dsc reports an unknown operation as unknown" {
  run dsc export '{}'
  assert_output --partial "unknown DSC operation 'export'"
}

@test "dsc reports malformed JSON as invalid input" {
  run dsc test '{version: 2.1.153'
  assert_output --partial 'not valid JSON'
}
