#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$(realpath -- "$0")")/lib.sh" denylist
hook=$TEST_ROOT/githooks/denylist-check
literal=zz"corp"
mkdir -p "$TEST_TMP/cfg"
printf '# fixture literal\n%s\n' "$literal" > "$TEST_TMP/cfg/denylist"
unset AW_DENYLIST
export AW_CONFIG=$TEST_TMP/cfg/machine.toml
repo_init "$TEST_TMP/repo"
cd "$TEST_TMP/repo"
printf 'see %s notes\n' "${literal^^}" > b.txt
git add b.txt
check 'literal from config-relative denylist' expect_rc 1 "$hook" staged
check 'literal output masked' bash -c '! grep -iq "$1" "$2" && grep -q "machine denylist literal" "$2"' _ "$literal" "$TEST_TMP/err"
git reset -q --hard
git mv README.md "$literal-notes.txt"
check 'rename-only path blocked' expect_rc 1 "$hook" staged
git reset -q --hard
printf '\0\1\2' > "bin-$literal.dat"
git add "bin-$literal.dat"
check 'binary path blocked' expect_rc 1 "$hook" staged
git reset -q --hard
key=AB"C-"123
printf 'fixes %s\n' "$key" > c.txt
git add c.txt
check 'ticket shape blocked' expect_rc 1 "$hook" staged
printf 'hash with SHA-256, text in UTF-16, dates in ISO-8601\n' > c.txt
git add c.txt
check 'standard names allowed' expect_rc 0 "$hook" staged
git reset -q --hard
printf '\0\1\2%s\0' "$literal" > blob.bin
git add blob.bin
check 'binary content blocked' expect_rc 1 "$hook" staged
check 'binary diagnostic' grep -Fq 'binary content' "$TEST_TMP/err"
git reset -q --hard
python3 -c 'import sys; from pathlib import Path; Path("wide.bin").write_bytes(bytes([0,0])+sys.argv[1].encode("utf-16-le"))' "$literal"
git add wide.bin
check 'UTF-16 binary content blocked' expect_rc 1 "$hook" staged
git reset -q --hard
printf 'mention %s\n# comments ignored\n' "$literal" > "$TEST_TMP/msg"
check 'commit message blocked' expect_rc 1 "$hook" message "$TEST_TMP/msg"
printf '# %s\nsafe message\n' "$literal" > "$TEST_TMP/msg"
check 'commit comments ignored' expect_rc 0 "$hook" message "$TEST_TMP/msg"
# Build home paths at runtime so the repository contains no personal path.
for base in home Users; do
  printf '/%s/%s/notes\n' "$base" fixture > home.txt
  git add home.txt
  check "$base directory blocked" expect_rc 1 "$hook" staged
done
git reset -q --hard
printf 'safe\n' > clean.txt
git add clean.txt
check 'clean tree passes' expect_rc 0 "$hook" tree
printf '%s\n' "$literal" > clean.txt
check 'tracked working tree scanned' expect_rc 1 "$hook" tree
printf 'alternate\n' > "$TEST_TMP/alternate-denylist"
printf 'alternate\n' > clean.txt
git add clean.txt
check 'explicit machine denylist wins' expect_rc 1 env AW_DENYLIST="$TEST_TMP/alternate-denylist" "$hook" staged
# README hook setup is exercised in a fixture repository, never this checkout.
git reset -q --hard
ln -s "$TEST_ROOT/githooks" githooks
git config core.hooksPath githooks
mkdir -p "$HOME/.config"
printf '%s\n' "$literal" > "$HOME/.config/private-denylist"
export AW_DENYLIST="$HOME/.config/private-denylist"
check 'README contributing scan' expect_rc 0 githooks/denylist-check tree
head_before=$(git rev-parse HEAD)
printf '%s\n' "$literal" > blocked.txt
git add blocked.txt
check 'pre-commit rejects staged literal' expect_rc 1 git commit -m 'unsafe fixture'
check 'rejected staged commit preserves HEAD' test "$(git rev-parse HEAD)" = "$head_before"
git reset -q --hard
check 'commit-msg rejects literal' expect_rc 1 git commit --allow-empty -m "mention $literal"
check 'rejected message preserves HEAD' test "$(git rev-parse HEAD)" = "$head_before"
printf 'safe\n' > clean.txt
git add clean.txt
check 'enabled hooks accept clean commit' expect_rc 0 git commit -m 'clean fixture'
check 'clean commit advances HEAD' test "$(git rev-parse HEAD)" != "$head_before"
