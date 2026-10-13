#!/usr/bin/env bash
# Optional PreToolUse word match. This is deliberately not a shell parser.
set -euo pipefail
python3 -c '
import json
import re
import sys
cursor = len(sys.argv) > 1 and sys.argv[1] == "cursor"
message = "Run builds and test suites through heavy: heavy <command...>"
def verdict(denied=False):
    if cursor:
        result = {"permission": "deny" if denied else "allow"}
        if denied:
            result.update(user_message=message, agent_message=message)
        print(json.dumps(result))
        sys.exit(0)
    if denied:
        print(message, file=sys.stderr)
        sys.exit(2)
    sys.exit(0)
try:
    payload = json.load(sys.stdin)
    command = payload.get("command", "") if cursor else payload.get("tool_input", {}).get("command", "")
except (ValueError, AttributeError):
    verdict()
if not isinstance(command, str):
    verdict()
# Check simple command segments; quoting, substitutions and aliases can evade this.
pattern = re.compile(r"^(?:(?:npx\s+)?(?:tsc|jest|vitest)|pytest|cargo\s+(?:build|test)|go\s+test|make|(?:npm|pnpm|yarn)\s+(?:run\s+)?(?:test|build))(?:\s|$)")
for segment in re.split(r"&&|\|\||[;\n]", command):
    segment = segment.strip()
    if not pattern.match(segment):
        continue
    words = segment.split()
    probe_words = words[:words.index("--")] if "--" in words else words
    if any(word in {"--version", "--help"} for word in probe_words):
        continue
    if "-n" in probe_words and (words[0] == "make" or words[:2] == ["go", "test"]):
        continue
    verdict(True)
verdict()
' "${1:-}"
