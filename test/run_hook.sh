#!/usr/bin/env bash
# Feeds a synthetic PostToolUse payload into the hook, exactly as Claude Code would.
#
# Usage: test/run_hook.sh [path-to-ruby-file]
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TARGET="${1:-$ROOT/test/fixture_smelly.rb}"
TARGET="$(cd "$(dirname "$TARGET")" && pwd)/$(basename "$TARGET")"

# Analyzers resolve .rubocop.yml / .reek.yml relative to cwd, so cwd must be the target
# file's project root — not this repo — or a cross-project run reads the wrong config.
PROJECT="$(cd "$(dirname "$TARGET")" && git rev-parse --show-toplevel 2>/dev/null || echo "$ROOT")"

payload=$(TARGET="$TARGET" ROOT="$PROJECT" python -c '
import json, os
print(json.dumps({
    "session_id": "test",
    "hook_event_name": "PostToolUse",
    "cwd": os.environ["ROOT"],
    "tool_name": "Edit",
    "tool_input": {"file_path": os.environ["TARGET"]},
    "tool_response": {"success": True},
}))')

echo "--- payload ---"
echo "$payload"
echo "--- hook stdout (raw) ---"
out=$(printf '%s' "$payload" | ruby "$ROOT/hooks/gate.rb")
code=$?
echo "$out"
echo "--- exit code: $code ---"
echo "--- additionalContext (what Claude actually sees) ---"
if [ -n "$out" ]; then
  printf '%s' "$out" | python -c 'import json,sys; print(json.load(sys.stdin)["hookSpecificOutput"]["additionalContext"])'
else
  echo "(no output — nothing to report)"
fi
