#!/usr/bin/env bash
# tests/e2e/evaluate-health.sh
# Runs /otel-evaluate Step 3's Node.js bootstrap-health snippet, read out of
# commands/otel-evaluate.md, against the golden Node.js bootstrap and real packages (#369). The
# API returns a ProxyTracerProvider whatever is registered, so a check on the proxy reported
# `traces: false` for every healthy service, and the SDK now registers logs through
# `@opentelemetry/api` rather than `@opentelemetry/api-logs`. Needs node, npm and network access
# to the npm registry; no Docker. Usage: bash tests/e2e/evaluate-health.sh
set -uo pipefail
cd "$(dirname "$0")/../.."
ROOT=$PWD
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
pass=0; fail=0

# The JS between `node -e "` and the closing `  "` of the Node.js block in Step 3.
awk '/^- \*\*Node\.js\*\*/{f=1} f&&/^  node -e "$/{j=1; next} j&&/^  "$/{exit} j{sub(/^  /,""); print}' \
  commands/otel-evaluate.md > "$WORK/health.cjs"
if grep -qF "require('./tracing.js');" "$WORK/health.cjs" && grep -qF 'console.log(JSON.stringify(report));' "$WORK/health.cjs"; then
  echo "PASS: read the Node.js health snippet out of commands/otel-evaluate.md"; pass=$((pass+1))
else
  echo "FAIL: could not read the Node.js health snippet out of commands/otel-evaluate.md"; exit 1
fi
grep -vF "require('./tracing.js');" "$WORK/health.cjs" > "$WORK/health-unloaded.cjs"

cp tests/snapshots/instrument/nodejs/package.json tests/snapshots/instrument/nodejs/tracing.js "$WORK/"
cd "$WORK"
echo "installing the golden Node.js bootstrap's packages..."
# The snippet requires @opentelemetry/api, which an app that imports it declares itself.
npm install --no-audit --no-fund --loglevel=error >/dev/null \
  && npm install --no-audit --no-fund --loglevel=error @opentelemetry/api@1.10.0 >/dev/null \
  || { echo "FAIL: npm install" >&2; exit 1; }

# check <label> <expected JSON> <script> [ENV=VAL ...]
check() {
  local label=$1 want=$2 script=$3; shift 3
  local got
  got=$(env "$@" node "$script" 2>/dev/null | tail -1)
  if [ "$got" = "$want" ]; then
    echo "PASS: $label: $got"; pass=$((pass+1))
  else
    echo "FAIL: $label: got '$got', want '$want'"; fail=$((fail+1))
  fi
}
EP=OTEL_EXPORTER_OTLP_ENDPOINT=http://127.0.0.1:4317
check "SDK registered, logs off by default (Development)" '{"traces":true,"metrics":true,"logs":false}' health.cjs "$EP"
check "SDK registered with OTEL_LOGS_EXPORTER=otlp" '{"traces":true,"metrics":true,"logs":true}' health.cjs "$EP" OTEL_LOGS_EXPORTER=otlp
check "bootstrap not loaded: every provider is the default" '{"traces":false,"metrics":false,"logs":false}' health-unloaded.cjs "$EP"

echo
echo "Results: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
