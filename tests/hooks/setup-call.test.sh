#!/usr/bin/env bash
# tests/hooks/setup-call.test.sh
# Locks #370 items 1 and 5: a bootstrap that only DEFINES a setup function (configure_telemetry(),
# called by function_app.py), or whose setup lives in an installed OTel distro package, read as
# all-false or was never checked at all. The scanner records the call as existingOtel.setupCall,
# and /otel-evaluate makes that call. tests/e2e/evaluate-health.sh runs the blocks on real
# installs; this checks, offline, that the scanner, the schema and both Steps agree.
set -uo pipefail
cd "$(dirname "$0")/../.."
source tests/hooks/lib/prose.sh   # prose / flat: phrases match across line breaks (#259)
pass=0; fail=0
check() { if eval "$2"; then echo "PASS: $1"; pass=$((pass+1)); else echo "FAIL: $1"; fail=$((fail+1)); fi; }
SCANNER=agents/repo-context-scanner.md; EVAL=commands/otel-evaluate.md

check "the scanner defines setupCall with module, function, calledFrom and package" \
  'prose "$SCANNER" | grep -qF "\`setupCall\` (#370): \`null\`, unless the SDK is configured inside a function the app has to call" \
   && prose "$SCANNER" | grep -qF "\"calledFrom\": \"<repo-relative file>:<line>\", \"package\":"'
check "the scanner's Output template carries setupCall (null for a generated bootstrap)" \
  'prose "$SCANNER" | grep -qF "\"setupCall\": null,"'
check "the scanner records only a call it found, never one it expects" \
  'prose "$SCANNER" | grep -qF "Record the call you found in the app'"'"'s code, never one you expect"'
check "context-schema.json types existingOtel.setupCall as an object" \
  'python3 -c "import json; assert json.load(open(\"scripts/context-schema.json\"))[\"services\"][\"types\"][\"existingOtel.setupCall\"] == \"object\""'
check "Step 3 runs for a service with a setupCall even when bootstrapFiles is empty" \
  'prose "$EVAL" | grep -qF "For each service with a non-empty \`existingOtel.bootstrapFiles\`, or with an \`existingOtel.setupCall\`"'
check "Step 1's reverse check keeps a setupCall service whose calledFrom file exists" \
  'prose "$EVAL" | grep -qF "A service whose \`existingOtel.setupCall\` is set and whose \`setupCall.calledFrom\` file exists passes this check"'
check "Step 3 has a Python and a Node.js block that replace the import line" \
  'prose "$EVAL" | grep -qF -- "- **Python, \`setupCall\` set** (replaces \`import <bootstrap_module>\`):" \
   && prose "$EVAL" | grep -qF -- "- **Node.js, \`setupCall\` set** (replaces \`require('"'"'./tracing.js'"'"');\`;"'
check "a setup function with required parameters is never called with invented arguments" \
  'prose "$EVAL" | grep -qF "A function with required parameters is not called with invented arguments" \
   && prose "$EVAL" | grep -qF "if (setup.length > 0)" && grep -qF "inspect.signature(setup)" "$EVAL"'
check "a setup package that is not installed is checked:false with the package named" \
  'prose "$EVAL" | grep -qF "\"setup package <package> is not installed\""'
check "the Node.js snippet runs in an async function, so the setup block can await" \
  'awk "/^- \*\*Node.js\*\* \(adjust/,/^  \"\$/" "$EVAL" | grep -qxF "  (async () => {"'

echo
echo "setup-call: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
