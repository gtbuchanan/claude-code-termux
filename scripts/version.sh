#!/usr/bin/env bash
#
# Print the package version — CalVer YYYY.M.<counter>, where <counter> is the
# CI run number offset past the retired release workflow's (monotonic + unique)
# or 0 for local builds. Single source of the version format.
#
set -euo pipefail

# The counter of the last release before release.yml took over, v2026.12.110.
# release.yml's run numbers restart at 1, so v2026.12.12 shipped below it and
# dpkg, apt and Renovate all took it for a downgrade. Moving releases to
# another workflow again needs this raised past the last counter released.
retired_runs=110

counter=0
if [ -n "${GITHUB_RUN_NUMBER:-}" ]; then
  counter=$((GITHUB_RUN_NUMBER + retired_runs))
fi

# Unpadded month: leading zeros read oddly in versions and some parsers reject
# them. 10# forces base 10 so "08"/"09" aren't parsed as invalid octal.
printf '%s.%s.%s\n' "$(date -u +%Y)" "$((10#$(date -u +%m)))" "$counter"
