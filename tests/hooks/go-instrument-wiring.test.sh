#!/usr/bin/env bash
# tests/hooks/go-instrument-wiring.test.sh
# Locks Go's wiring into commands/otel-instrument.md and agents/instrumentation-gen.md (#115):
# the command must recognize the language and know its build-verification command; the generator
# must actually define what the command's summary text promises.
set -uo pipefail
cd "$(dirname "$0")/../.."
source tests/hooks/lib/prose.sh   # prose / flat: phrases match across line breaks (#259)
source tests/hooks/lib/supported-languages.sh   # supported_languages, read by meaning (#259)
pass=0; fail=0
check() { if eval "$2"; then echo "PASS: $1"; pass=$((pass+1)); else echo "FAIL: $1"; fail=$((fail+1)); fi; }

CMD="commands/otel-instrument.md"
GEN="agents/instrumentation-gen.md"

check "otel-instrument recognizes go as a supported language" \
  'supported_languages | grep -qx go'
check "otel-instrument documents go build ./... as the smoke check" \
  'grep -qF "go build ./..." "$CMD"'
check "otel-instrument groups go with the exports-nowhere-until-configured languages" \
  'grep -qE "Node\.js/Python/Go|Node\.js, Python, and Go" "$CMD"'
check "instrumentation-gen defines the Go section the command's summary promises" \
  'grep -q "## Go (manual SDK wiring)" "$GEN"'
check "instrumentation-gen's Go section prints go mod tidy as the required follow-up" \
  'grep -qF "go mod tidy" "$GEN"'

# --- #414: flush on SIGTERM, and the golden is the template ---
check "golden tracing.go is the generator's template, filled in with the golden's values" \
  'python3 - "$GEN" tests/snapshots/instrument/go/tracing.go <<PY
import json, re, sys
gen, gold = open(sys.argv[1]).read(), open(sys.argv[2]).read()
block = re.search(r"\x60\x60\x60go\n(.*?)\x60\x60\x60", gen[gen.index("### \x60tracing.go\x60 (service root"):], re.S).group(1)
semconv = re.search(r"SEMCONV_VERSION[^0-9]*([0-9]+\.[0-9]+\.[0-9]+)", open("skills/semconv-discipline/SKILL.md").read()).group(1)
fill = {"<PLUGIN_VERSION>": json.load(open(".claude-plugin/plugin.json"))["version"], "<SEMCONV_VERSION>": semconv,
        "<SERVICE_NAME>": "search-api", "<SERVICE_VERSION>": "2.0.0", "<SERVICE_NAMESPACE>": "storefront",
        "<DEPLOYMENT_ENV>": "development"}
for k, v in fill.items():
    block = block.replace(k, v)
sys.exit(0 if block == gold else 1)
PY'
check "tracing.go defines ShutdownOnSignal: bounded flush, the same signal raised again, ignored signals left alone" \
  'grep -qF "func ShutdownOnSignal(shutdowns ...func(context.Context) error) {" tests/snapshots/instrument/go/tracing.go \
   && grep -qF "context.WithTimeout(context.Background(), 5*time.Second)" tests/snapshots/instrument/go/tracing.go \
   && grep -qF "if !signal.Ignored(s) {" tests/snapshots/instrument/go/tracing.go \
   && grep -qF "p.Signal(sig) != nil" tests/snapshots/instrument/go/tracing.go'
check "the printed wiring calls ShutdownOnSignal right after the defer, and the summary repeats it" \
  '[ "$(grep -c "^ *ShutdownOnSignal(shutdown) // flush on SIGTERM/Ctrl-C: the defer above never runs then$" "$GEN")" = 2 ]'
check "the generator does not print it for a main.go that handles signals itself, and says what to print instead" \
  'prose "$GEN" | grep -qF "if it already handles signals (\`signal.Notify\`, \`signal.NotifyContext\`), do NOT print the line" \
   && prose "$GEN" | grep -qF "call shutdown(ctx) with a // timeout"'
check "with the logs lines, logsShutdown is flushed on the signal too" \
  'grep -qF "// and pass logsShutdown to the ShutdownOnSignal line too: ShutdownOnSignal(shutdown, logsShutdown)" "$GEN" \
   && grep -qx "	ShutdownOnSignal(shutdown, logsShutdown)" fixtures/go-greenfield/main.go'

echo "Results: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
