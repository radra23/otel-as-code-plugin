#!/usr/bin/env bash
# tests/hooks/keycloak-telemetry-endpoint.test.sh
# Locks #196: Keycloak 26 shares one OTLP endpoint across traces/logs/metrics
# (KC_TELEMETRY_ENDPOINT), and natively exports logs and metrics over OTLP too, not just
# traces — confirmed against Keycloak's own `start --help-all` / docs, not assumed.
set -uo pipefail
cd "$(dirname "$0")/../.."
source tests/hooks/lib/prose.sh   # prose / flat: phrases match across line breaks (#259)
pass=0; fail=0
check() { if eval "$2"; then echo "PASS: $1"; pass=$((pass+1)); else echo "FAIL: $1"; fail=$((fail+1)); fi; }

SKILL="skills/deployment-remediation/SKILL.md"
GEN="agents/deployment-remediation-gen.md"

check "skill documents the shared KC_TELEMETRY_ENDPOINT across all three signals" \
  'prose "$SKILL" | grep -qF "All three signals share one endpoint" \
   && grep -qF "KC_TELEMETRY_ENDPOINT" "$SKILL" \
   && prose "$SKILL" | grep -qF "is inherited from the \`telemetry-endpoint\` option"'
check "skill tells the generator to propose KC_TELEMETRY_ENDPOINT, not KC_TRACING_ENDPOINT alone" \
  'prose "$SKILL" | grep -qF "Propose \`KC_TELEMETRY_ENDPOINT\`, not \`KC_TRACING_ENDPOINT\`"'
check "skill's tracing table row is KC_TELEMETRY_ENDPOINT, not the old KC_TRACING_ENDPOINT-only row" \
  'prose "$SKILL" | grep -qF "| \`KC_TELEMETRY_ENDPOINT\` | Shared OTLP endpoint for traces, logs and metrics |"'

check "skill documents native OTLP logs with the opentelemetry-logs Preview feature flag" \
  'grep -qF "KC_TELEMETRY_LOGS_ENABLED=true" "$SKILL" \
   && grep -qF "opentelemetry-logs" "$SKILL" \
   && grep -qi "Preview" "$SKILL"'
check "skill documents native OTLP metrics requiring BOTH the feature flag AND KC_METRICS_ENABLED" \
  'grep -qF "KC_TELEMETRY_METRICS_ENABLED=true" "$SKILL" \
   && grep -qF "opentelemetry-metrics" "$SKILL" \
   && prose "$SKILL" | grep -qi "BOTH the \`opentelemetry-metrics\` feature flag"'
check "skill frames native OTLP logs/metrics as an optional mention, not a required finding, when console/Prometheus already works" \
  'prose "$SKILL" | grep -qF "Neither is a finding when the target already"'
check "skill says the feature flag is a build-time arg, not an env var, so it never lands in the env: diff" \
  'prose "$SKILL" | grep -qi "not an env var"'

check "deployment-remediation-gen's worked example proposes KC_TELEMETRY_ENDPOINT, not KC_TRACING_ENDPOINT" \
  'prose "$GEN" | grep -qF "name: KC_TELEMETRY_ENDPOINT" && ! prose "$GEN" | grep -qF "name: KC_TRACING_ENDPOINT"'
check "deployment-remediation-gen's example mentions the native OTLP logs/metrics option next to the already-configured KC_METRICS_ENABLED line" \
  'prose "$GEN" | grep -qF "KC_METRICS_ENABLED=true — no change needed. Keycloak can also export metrics"'
check "deployment-remediation-gen's Not-proposed section explains WHY it must be the shared endpoint var" \
  'prose "$GEN" | grep -qF "This is the SHARED endpoint for traces,"'

echo ""
echo "Results: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
