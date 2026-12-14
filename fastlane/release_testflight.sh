#!/bin/bash
set -euo pipefail
umask 077
if [[ "$(locale charmap 2>/dev/null)" != UTF-8 ]]; then
  export LANG=en_US.UTF-8 LC_ALL=en_US.UTF-8
fi

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
REPO_ROOT=$(cd -- "$SCRIPT_DIR/.." && pwd)
cd "$REPO_ROOT"

export FASTLANE_OPT_OUT_USAGE=1 FASTLANE_SKIP_UPDATE_CHECK=1

if [[ "${1:-}" == '--help' || "${1:-}" == '-h' ]]; then
  exec bundle exec ruby fastlane/testflight_release.rb --help
fi

if [[ -z "${JOURNAL_TESTFLIGHT_SIGNING_ACTIVE:-}" ]]; then
  if bundle exec ruby fastlane/testflight_release.rb "$@" --recovery-candidate >/dev/null 2>&1; then
    exec bundle exec ruby fastlane/testflight_release.rb "$@"
  fi
  exec bundle exec ruby fastlane/with_testflight_signing.rb -- \
    /usr/bin/env JOURNAL_TESTFLIGHT_SIGNING_ACTIVE=1 bash "$SCRIPT_DIR/release_testflight.sh" "$@"
fi

exec bundle exec ruby fastlane/testflight_release.rb "$@"
