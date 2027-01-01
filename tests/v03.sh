#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$(realpath -- "$0")")/lib.sh" v03
TEST_UNSHARE=$(PATH=/usr/bin:/bin type -P unshare || echo unshare)
export TEST_TMP TEST_ROOT TEST_UNSHARE
check '0.3 behavioral acceptance' python3 "$TEST_ROOT/tests/v03.py"
