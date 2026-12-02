#!/usr/bin/env bash
# tests/hooks/existing-observability-as-code.test.sh
# Locks #168: committed Grafana dashboard/alert-rule JSON that ANOTHER system provisions must not
# be invisible to the auditor or silently duplicated by /otel-backend.
set -uo pipefail
cd "$(dirname "$0")/../.."
source tests/hooks/lib/prose.sh   # prose / flat: phrases match across line breaks (#259)
pass=0; fail=0
check() { if eval "$2"; then echo "PASS: $1"; pass=$((pass+1)); else echo "FAIL: $1"; fail=$((fail+1)); fi; }

AUDITOR="agents/brownfield-auditor.md"
CMD="commands/otel-backend.md"
FX="fixtures/nodejs-existing-dashboards"

check "brownfield-auditor defines the Existing observability-as-code dimension (EX)" \
  'prose "$AUDITOR" | grep -qF "### 10. Existing observability-as-code (\`EX\`, #168)"'
check "auditor's detection requires BOTH a dashboards/alerts-style path AND real Grafana-shape JSON keys, not path alone" \
  'prose "$AUDITOR" | grep -qF "before trusting a match" \
   && prose "$AUDITOR" | grep -qiF "is not a finding"'
check "auditor extracts what existing coverage already includes (panel/rule titles + metric names)" \
  'prose "$AUDITOR" | grep -qiF "extract what it already covers"'
check "auditor treats existing coverage as informational by default, not a manufactured finding" \
  'prose "$AUDITOR" | grep -qF "Existing observability-as-code working correctly is success, not a finding to manufacture"'
check "EX category is registered in the stable-ID category list" \
  'prose "$AUDITOR" | grep -qF "\`EX\` existing observability-as-code"'
check "auditor's output template shows a worked EX example" \
  'prose "$AUDITOR" | grep -qF "### Existing Observability-as-code" && grep -qF "[EX-" "$AUDITOR"'

check "otel-backend checks for existing observability-as-code beyond its own output_dir (#168)" \
  'prose "$CMD" | grep -qF "Separately check for observability-as-code" \
   && prose "$CMD" | grep -qF "not just \`<output_dir>\`"'
check "otel-backend explicitly defers to the auditor's heuristic rather than reimplementing it" \
  'prose "$CMD" | grep -qF "do not restate or" && prose "$CMD" | grep -qiF "the one place that can drift"'
check "otel-backend warns (non-blocking) rather than refusing when a duplicate-coverage hit is found" \
  'prose "$CMD" | grep -qF "Generating anyway — review whether this duplicates"'

check "nodejs-existing-dashboards fixture matches the issue's own repro shape" \
  'grep -qF "\"panels\":" "$FX/observability/grafana/dashboards/overview.json" \
   && grep -qF "\"targets\":" "$FX/observability/grafana/dashboards/overview.json" \
   && grep -qF "\"rules\":" "$FX/observability/grafana/alerts/api.json" \
   && grep -qF "http_server_request_duration_seconds" "$FX/observability/grafana/dashboards/overview.json" \
   && grep -qF "http_server_request_duration_seconds" "$FX/observability/grafana/alerts/api.json"'
check "nodejs-existing-dashboards fixture is a real Node HTTP service" \
  'grep -qF "\"name\": \"api\"" "$FX/package.json" && grep -qF "app.listen" "$FX/index.js"'

echo ""
echo "Results: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
