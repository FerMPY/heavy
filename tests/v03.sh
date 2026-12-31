#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$(realpath -- "$0")")/lib.sh" v03
export TEST_TMP TEST_ROOT
check '0.3 behavioral acceptance' python3 "$TEST_ROOT/tests/v03.py"
