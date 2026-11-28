#!/usr/bin/env bash
# tests/hooks/py-runner.test.sh
# Locks #367: the commands run Python through scripts/py.sh, which reuses the hooks' probe
# (hooks/otel-python.sh), never `python3` by name. On Windows `python3` is often the Microsoft
# Store App Execution Alias stub: on PATH, but it exits 49. Here a stub of that shape is put first
# on PATH and the real script is run through the wrapper.
set -uo pipefail
cd "$(dirname "$0")/../.."
pass=0; fail=0
check() { if eval "$2"; then echo "PASS: $1"; pass=$((pass+1)); else echo "FAIL: $1"; fail=$((fail+1)); fi; }
TMPD="$(mktemp -d)"
trap 'rm -rf "$TMPD"' EXIT
REAL="$(command -v python3)"
stub() { printf '#!/bin/sh\necho "Python was not found; run without arguments to install from the Microsoft Store, or disable this shortcut from Settings > Apps > Advanced app settings > App execution aliases." >&2\nexit 49\n' > "$1"; chmod +x "$1"; }

mkdir -p "$TMPD/store" "$TMPD/none"
stub "$TMPD/store/python3"; ln -s "$REAL" "$TMPD/store/python"
stub "$TMPD/none/python3"; stub "$TMPD/none/python"

check "the stub really is what a bare python3 would run (the failure this fixes)" \
  '! PATH="$TMPD/store:$PATH" python3 -c pass 2>/dev/null'
check "with python3 a stub and a working python, a plugin script runs through py.sh" \
  'PATH="$TMPD/store:$PATH" bash scripts/py.sh scripts/otel_force.py --help >/dev/null 2>&1'
check "stdin reaches the script (the fingerprint and write_context.py read it)" \
  '[ "$(printf abc | PATH="$TMPD/store:$PATH" bash scripts/py.sh -c "import sys,hashlib; print(hashlib.sha256(sys.stdin.buffer.read()).hexdigest()[:16])")" = ba7816bf8f01cfea ]'
check "the exit status of the script comes back" \
  'PATH="$TMPD/store:$PATH" bash scripts/py.sh -c "import sys; sys.exit(3)"; [ $? = 3 ]'
check "with no working Python it exits 127 and says why" \
  'out=$(PATH="$TMPD/none:$PATH" bash scripts/py.sh -c pass 2>&1); rc=$?; [ $rc = 127 ] && printf "%s" "$out" | grep -q "no working Python 3 found"'
check "OTEL_HOOK_PYTHON points it at an interpreter off PATH, as it does for the hooks" \
  'mkdir -p "$TMPD/off" && ln -sf "$REAL" "$TMPD/off/python3" && PATH="$TMPD/none:$PATH" OTEL_HOOK_PYTHON="$TMPD/off/python3" bash scripts/py.sh -c pass'

# Every command runs plugin scripts through the wrapper. A user project's own interpreter
# (`python -m unittest`, the smoke checks) is the project's choice and is not matched here.
check "no command or agent runs a plugin script or the fingerprint with python3 by name" \
  '! grep -rnE "python3 (\"?\\\$\\{CLAUDE_PLUGIN_ROOT\\}|-c \"import (sys,hashlib|json,sys))" commands agents'
check "every command that dispatches the scanner passes pyRunnerPath" \
  'for c in $(grep -l "contextSchemaPath" commands/*.md); do grep -q "pyRunnerPath" "$c" || { echo "  missing in $c"; exit 1; }; done'
check "the scanner declares pyRunnerPath and what to do without it" \
  'grep -qF -- "- \`pyRunnerPath\` — the absolute path to \`scripts/py.sh\`" agents/repo-context-scanner.md'

echo "py-runner: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
