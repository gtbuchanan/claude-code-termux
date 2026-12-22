#!/usr/bin/env bats
#
# Unit tests for the package version (scripts/version.sh): the counter that
# ends the CalVer, which has to keep rising across a change of the workflow
# that releases.

setup() {
  bats_load_library bats-support
  bats_load_library bats-assert
  version="$BATS_TEST_DIRNAME/../scripts/version.sh"
}

@test "a CI build continues the retired release workflow's run numbers" {
  GITHUB_RUN_NUMBER=13 run bash "$version"
  assert_output --regexp '^[0-9]{4}\.[0-9]{1,2}\.123$'
}

@test "a local build counts 0" {
  unset GITHUB_RUN_NUMBER
  run bash "$version"
  assert_output --regexp '^[0-9]{4}\.[0-9]{1,2}\.0$'
}
