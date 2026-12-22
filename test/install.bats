#!/usr/bin/env bats
#
# Hermetic unit tests for install.sh's pure helpers. Sources install.sh with
# CLAUDE_CODE_INSTALL_LIB set so its main() does NOT run (no network, no apt),
# then drives the helpers directly. Runs anywhere via `mise run test:bats:fast`
# — no Termux, no Docker, milliseconds.

setup() {
  bats_load_library bats-support
  bats_load_library bats-assert
  # The guard keeps main(), and the strict mode it sets, from running
  # shellcheck source=/dev/null
  CLAUDE_CODE_INSTALL_LIB=1 . "$BATS_TEST_DIRNAME/../install.sh"
}

# A release-JSON shape mirroring GitHub's, with a decoy asset (no .deb suffix,
# its own distinct digest) ordered before the aarch64 .deb so the selectors must
# discriminate by asset — not just grab the first url/digest in the document.
release_json() {
  cat <<'EOF'
{
  "assets": [
    {
      "name": "release-notes.txt",
      "browser_download_url": "https://github.com/gtbuchanan/claude-code-termux/releases/download/v2026.6.19/release-notes.txt",
      "digest": "sha256:1111111111111111111111111111111111111111111111111111111111111111"
    },
    {
      "name": "claude-code-termux_2026.6.19_aarch64.deb",
      "browser_download_url": "https://github.com/gtbuchanan/claude-code-termux/releases/download/v2026.6.19/claude-code-termux_2026.6.19_aarch64.deb",
      "digest": "sha256:6c5280d0a9fa52138097035b298e03fcb40e61001350a3492a8d70c35b2805a8"
    }
  ]
}
EOF
}

# Runs a helper under pipefail, as main() does. A helper that prints nothing and
# exits 0 here proves its `|| true` guard: without it the no-match grep's
# non-zero status would trip pipefail and abort the install.
with_pipefail() {
  set -o pipefail
  "$@"
}

@test "asset_url picks the aarch64 .deb download URL over a decoy asset" {
  run asset_url "$(release_json)"
  assert_success
  assert_output 'https://github.com/gtbuchanan/claude-code-termux/releases/download/v2026.6.19/claude-code-termux_2026.6.19_aarch64.deb'
}

@test "asset_digest extracts the .deb asset's sha256 as bare hex" {
  run asset_digest "$(release_json)"
  assert_success
  assert_output '6c5280d0a9fa52138097035b298e03fcb40e61001350a3492a8d70c35b2805a8'
}

@test "asset_url is empty when the release has no aarch64 .deb asset" {
  run with_pipefail asset_url '{"assets":[{"browser_download_url":"https://example.com/x.txt"}]}'
  assert_success
  assert_output ''
}

@test "asset_url is empty on a non-JSON blob" {
  run with_pipefail asset_url 'this is not json'
  assert_success
  assert_output ''
}

@test "asset_digest is empty when the .deb asset has no digest" {
  run with_pipefail asset_digest '{"assets":[{"browser_download_url":"https://example.com/x_aarch64.deb"}]}'
  assert_success
  assert_output ''
}

@test "play_build marks a googleplay. version as the Play build" {
  run play_build googleplay.2026.06.21
  assert_success
}

@test "play_build does not take a termux.net source alone as the Play build" {
  run play_build 0.118.3 'deb https://termux.net stable main'
  assert_failure
}

@test "play_build does not take another version as the Play build" {
  run play_build 0.118.3
  assert_failure
}

@test "play_build does not take an unset version as the Play build" {
  run play_build ''
  assert_failure
}

@test "glibc_repo_missing_reason blames the mirror after a refresh" {
  run glibc_repo_missing_reason 0
  assert_output --partial 'no glibc-repo'
  refute_output --partial 'update failed'
}

@test "glibc_repo_missing_reason reports a failed refresh as such" {
  run glibc_repo_missing_reason 100
  assert_output --partial 'update failed'
  refute_output --partial 'no glibc-repo'
}
