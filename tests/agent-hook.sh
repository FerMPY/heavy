#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$(realpath -- "$0")")/lib.sh" agent-hook
hook=$TEST_ROOT/examples/agent-hook.sh
payload() { jq -nc --arg command "$1" '{tool_input:{command:$command}}'; }
run_hook() { payload "$1" | "$hook"; }
for command in tsc 'npx tsc' jest 'npx jest' vitest 'npx vitest run' pytest 'cargo build' 'cargo test' 'go test' make 'npm test' 'npm run test' 'npm build' 'npm run build' 'pnpm test' 'pnpm run test' 'pnpm build' 'pnpm run build' 'yarn test' 'yarn run test' 'yarn build' 'yarn run build'; do
  check "denies $command" expect_rc 2 run_hook "$command"
  check "message names heavy for $command" grep -Fq heavy "$TEST_TMP/err"
  check "accepts heavy $command" expect_rc 0 run_hook "heavy $command"
done
for command in ls 'git status' 'npm --version' 'echo jest' 'heavylight' 'heavy -- cargo test' 'tsc --version' 'npx jest --help' 'vitest --help' 'make -n' 'go test -n' 'npm run build --help'; do
  check "accepts light or wrapped command $command" expect_rc 0 run_hook "$command"
done
check 'denies simple chained build' expect_rc 2 run_hook 'git status && npm test'
check 'accepts wrapped chained build' expect_rc 0 run_hook 'git status && heavy npm test'
for separator in ';' '||' $'\n'; do
  check "denies build after separator $separator" expect_rc 2 run_hook "ls $separator npx jest"
  check "accepts wrapped build after separator $separator" expect_rc 0 run_hook "ls $separator heavy npx jest"
done
for command in 'tsc --version && npm test' 'npm test; tsc --version'; do
  check "probe allowance applies only to its segment: $command" expect_rc 2 run_hook "$command"
done
check 'probe flag must be a whole word' expect_rc 2 run_hook 'make -not-a-probe'
for command in 'pytest -n auto' 'pytest -n 8 tests/' 'npm test -- -n 4' 'cargo test -- --help' 'npm test -- --version' 'make -- -n' 'go test -- -n' 'tsc -- --version'; do
  check "denies real run with probe-like arguments: $command" expect_rc 2 run_hook "$command"
done
cursor_hook() { jq -nc --arg command "$1" '{command:$command,cwd:"/project",workspace_roots:["/project"]}' | "$hook" cursor; }
for command in 'npm test' 'npx jest' 'npx vitest run' 'pnpm run build' 'yarn build' 'ls; cargo test' 'pytest -n auto' 'pytest -n 8 tests/' 'npm test -- -n 4' 'cargo test -- --help' 'npm test -- --version' 'make -- -n' 'go test -- -n' 'tsc -- --version' 'tsc --version && npm test'; do
  check "Cursor deny exits zero for $command" expect_rc 0 cursor_hook "$command"
  check "Cursor deny JSON for $command" jq -e 'keys == ["agent_message","permission","user_message"] and .permission == "deny" and (.user_message|contains("heavy")) and (.agent_message|contains("heavy"))' "$TEST_TMP/out"
done
for command in 'heavy npm test' 'ls' 'tsc --version' 'npm --version' 'make -n' 'go test -n' 'git status || heavy npx jest'; do
  check "Cursor allow exits zero for $command" expect_rc 0 cursor_hook "$command"
  check "Cursor allow JSON for $command" jq -e '. == {permission:"allow"}' "$TEST_TMP/out"
done
check 'Cursor malformed payload exits zero' expect_rc 0 bash -c 'printf "invalid" | "$1" cursor' _ "$hook"
check 'Cursor malformed payload allows' jq -e '. == {permission:"allow"}' "$TEST_TMP/out"
check 'missing command accepted' expect_rc 0 bash -c 'printf "{}" | "$1"' _ "$hook"
check 'malformed payload accepted' expect_rc 0 bash -c 'printf "invalid" | "$1"' _ "$hook"
