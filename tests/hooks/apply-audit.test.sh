#!/usr/bin/env bash
# tests/hooks/apply-audit.test.sh
# Locks #373: /otel-evaluate Step 5 applies the auditor's `otel-writeback` block with
# scripts/apply_audit.py instead of reading statuses out of the report's prose. Across 9 field
# audits the prose route dropped notes promoted to findings, splits, category moves, refuted or
# corrected notes, and a PI entry stored in conformanceIssues. Each of those is a case below, run
# through the real script and then through write_context.py, the way Step 5 runs them.
set -uo pipefail
cd "$(dirname "$0")/../.."
pass=0; fail=0
check() { if eval "$2"; then echo "PASS: $1"; pass=$((pass+1)); else echo "FAIL: $1"; fail=$((fail+1)); fi; }
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
NOW=$(date -u +%Y-%m-%dT%H:%M:%SZ)
VERSION=$(python3 -c "import json; print(json.load(open('.claude-plugin/plugin.json'))['version'])")
apply() { python3 scripts/apply_audit.py --cache "$T/cache.json" --now "$NOW" --out "$T/out.json"; }
q() { python3 -c "import json,sys; d=json.load(open(sys.argv[1])); print(json.dumps(eval(sys.argv[2])))" "$T/out.json" "$1"; }

# A cache scanned three days ago (still current by fingerprint), as in the field.
cat > "$T/cache.json" <<EOF
{"schemaVersion": "2", "scannedAt": "2026-11-28T10:11:12Z", "pluginVersion": "0.25.3", "businessAttrs": [],
 "services": [
  {"id": "api", "name": "api", "derived": {"derivedAt": "2026-11-28T10:11:12Z",
   "conformanceIssues": [
     {"file": "deploy/api.yaml", "line": 4, "violation": "exports telemetry with no configured OTLP endpoint", "severity": "warning", "source": "scanner"},
     {"file": "src/attrs.ts", "line": 9, "violation": "custom attributes lack a namespace prefix", "severity": "warning", "source": "scanner"},
     {"file": "src/log.ts", "line": 3, "violation": "user.email set as a log attribute", "severity": "warning", "source": "scanner"},
     {"file": "src/metrics.ts", "line": 20, "violation": "histogram records duration and size", "severity": "warning", "source": "scanner"}],
   "highCardinalityAttributes": ["user.id", "session"],
   "notes": ["handler wrapper exports withSpan but nothing imports it",
             "OTEL_EXPORTER_OTLP_HEADERS probably ignored by the gRPC exporter",
             "18 route registrations found"]}},
  {"id": "worker", "name": "worker", "derived": {"derivedAt": "2026-11-28T10:11:12Z",
   "conformanceIssues": [], "highCardinalityAttributes": [], "notes": []}}]}
EOF
cat > "$T/block.json" <<'EOF'
[
 {"id": "WR-telemetry0-withspan", "service": "api", "status": "new", "target": "conformanceIssues",
  "value": {"file": "src/telemetry.ts", "line": 0, "violation": "withSpan is exported and imported by 0 files", "severity": "HIGH"},
  "replaces": [{"target": "notes", "match": "handler wrapper exports withSpan but nothing imports it"}]},
 {"id": "CV-attrs9-orderid", "service": "api", "status": "new", "target": "conformanceIssues",
  "value": {"file": "src/attrs.ts", "line": 9, "violation": "orderId has no namespace prefix", "severity": "MINOR"},
  "replaces": [{"target": "conformanceIssues", "match": {"file": "src/attrs.ts", "violation": "custom attributes lack a namespace prefix"}}]},
 {"id": "CV-attrs11-cartid", "service": "api", "status": "new", "target": "conformanceIssues",
  "value": {"file": "src/attrs.ts", "line": 11, "violation": "cartId has no namespace prefix", "severity": "MINOR"},
  "replaces": [{"target": "conformanceIssues", "match": {"file": "src/attrs.ts", "violation": "custom attributes lack a namespace prefix"}}]},
 {"id": "CF-otelexporterotlpendpoint", "service": "api", "status": "refuted", "target": "conformanceIssues",
  "match": {"file": "deploy/api.yaml", "violation": "exports telemetry with no configured OTLP endpoint"},
  "reason": "recategorised:CF"},
 {"id": "PI-log3-useremail", "service": "api", "status": "refuted", "target": "conformanceIssues",
  "match": {"file": "src/log.ts", "violation": "user.email set as a log attribute"}, "reason": "recategorised:PI"},
 {"id": "CF-otelexporterotlpheaders", "service": "api", "status": "refuted", "target": "notes",
  "match": "OTEL_EXPORTER_OTLP_HEADERS probably ignored by the gRPC exporter", "reason": "the installed exporter reads it"},
 {"id": "WR-discovery0-routes", "service": "api", "status": "corrected", "target": "notes",
  "match": "18 route registrations found", "value": "22 route registrations: 12 in discovery.ts, 10 in routes.ts"},
 {"id": "CV-metrics20-duration", "service": "api", "status": "corrected", "target": "conformanceIssues",
  "match": {"file": "src/metrics.ts", "violation": "histogram records duration and size"},
  "value": {"line": 21, "violation": "one histogram records both duration (s) and payload size (By)"}},
 {"id": "CR-dtlbot103-tenantid", "service": "api", "status": "new", "target": "highCardinalityAttributes", "value": "tenant.id"},
 {"id": "CR-dtlbot104-userid", "service": "api", "status": "new", "target": "highCardinalityAttributes", "value": "user.id"},
 {"id": "CR-session0-session", "service": "api", "status": "refuted", "target": "highCardinalityAttributes", "match": "session"},
 {"id": "SC-metrics", "service": "api", "status": "new", "target": "none"},
 {"id": "CV-tracing12-servicename", "service": "api", "status": "confirmed", "target": "conformanceIssues",
  "match": {"file": "src/tracing.ts", "violation": "service.name as span attribute"}},
 {"id": "CV-gone1-x", "service": "api", "status": "refuted", "target": "conformanceIssues",
  "match": {"file": "src/gone.ts", "violation": "not in the cache"}},
 {"id": "CV-x1-y", "service": "nosuch", "status": "new", "target": "notes", "value": "n"}
]
EOF
OUT=$(apply < "$T/block.json" 2>&1); rc=$?
check "the field report's block applies (exit 0) and says how much changed" \
  '[ $rc -eq 0 ] && echo "$OUT" | grep -qF "OK: 11 change(s) to 1 service(s)"'

check "a note promoted to a finding is written as new, and the note goes (#373)" \
  '[ "$(q "[c[\"source\"] for c in d[\"services\"][0][\"derived\"][\"conformanceIssues\"] if c[\"file\"]==\"src/telemetry.ts\"]")" = "[\"auditor\"]" ] \
   && [ "$(q "\"handler wrapper exports withSpan but nothing imports it\" in d[\"services\"][0][\"derived\"][\"notes\"]")" = false ]'
check "a split replaces one cached entry with two, both applied (#373)" \
  '[ "$(q "sorted(c[\"line\"] for c in d[\"services\"][0][\"derived\"][\"conformanceIssues\"] if c[\"file\"]==\"src/attrs.ts\")")" = "[9, 11]" ] \
   && [ "$(q "[c for c in d[\"services\"][0][\"derived\"][\"conformanceIssues\"] if c[\"violation\"]==\"custom attributes lack a namespace prefix\"]")" = "[]" ]'
check "auditor severities map to the cache's scale (HIGH -> error, MINOR -> warning)" \
  '[ "$(q "sorted([c[\"line\"], c[\"severity\"]] for c in d[\"services\"][0][\"derived\"][\"conformanceIssues\"] if c[\"file\"] in (\"src/telemetry.ts\", \"src/attrs.ts\"))")" = "[[0, \"error\"], [9, \"warning\"], [11, \"warning\"]]" ]'
check "a category move keeps the entry, refuted, with refutedAt and reason recategorised:CF (#373, #226)" \
  '[ "$(q "[(c[\"refuted\"], c[\"refutedAt\"], c[\"reason\"]) for c in d[\"services\"][0][\"derived\"][\"conformanceIssues\"] if c[\"file\"]==\"deploy/api.yaml\"]")" = "[[true, \"$NOW\", \"recategorised:CF\"]]" ]'
check "a PI finding stored in conformanceIssues can be retired too: rules key on target, not category (#373)" \
  '[ "$(q "[c.get(\"reason\") for c in d[\"services\"][0][\"derived\"][\"conformanceIssues\"] if c[\"file\"]==\"src/log.ts\"]")" = "[\"recategorised:PI\"]" ]'
check "a refuted note is removed and a corrected note replaced in place (#373)" \
  '[ "$(q "d[\"services\"][0][\"derived\"][\"notes\"]")" = "[\"22 route registrations: 12 in discovery.ts, 10 in routes.ts\"]" ]'
check "a corrected conformanceIssues entry is updated in place, keeping its file and source" \
  '[ "$(q "[(c[\"line\"], c[\"source\"]) for c in d[\"services\"][0][\"derived\"][\"conformanceIssues\"] if c[\"file\"]==\"src/metrics.ts\"]")" = "[[21, \"scanner\"]]" ]'
check "CR: a new key is added once, an existing key is not duplicated, a refuted key is removed" \
  '[ "$(q "d[\"services\"][0][\"derived\"][\"highCardinalityAttributes\"]")" = "[\"user.id\", \"tenant.id\"]" ]'
check "confirmed and target:none entries write nothing" \
  'echo "$OUT" | grep -qF "SKIP: api:SC-metrics (new, none)" && echo "$OUT" | grep -qF "SKIP: api:CV-tracing12-servicename (confirmed"'
check "an entry whose match is not cached is skipped with a WARN, never guessed" \
  'echo "$OUT" | grep -qF "WARN: api:CV-gone1-x (refuted, conformanceIssues) -- its match is not in the cache"'
check "an entry for a service the cache does not have is skipped with a WARN" \
  'echo "$OUT" | grep -qF "WARN: nosuch:CV-x1-y" '
check "derivedAt is set on the changed service only; scannedAt and pluginVersion are untouched" \
  '[ "$(q "[s[\"derived\"][\"derivedAt\"] for s in d[\"services\"]]")" = "[\"$NOW\", \"2026-11-28T10:11:12Z\"]" ] \
   && [ "$(q "(d[\"scannedAt\"], d[\"pluginVersion\"])")" = "[\"2026-11-28T10:11:12Z\", \"0.25.3\"]" ]'

# A replaces that is not in the cache skips its entry whole: the new entry is not written either.
printf '[{"id":"CV-a1-b","service":"api","status":"new","target":"conformanceIssues","value":{"file":"a.ts","line":1,"violation":"v"},"replaces":[{"target":"notes","match":"no such note"}]}]' > "$T/b2.json"
rm -f "$T/out.json"; OUT2=$(apply < "$T/b2.json" 2>&1)
check "an entry with a replaces that is not cached is skipped whole, and nothing is written" \
  'echo "$OUT2" | grep -qF "a '"'"'replaces'"'"' entry is not in the cache" && echo "$OUT2" | grep -qF "nothing to write" && [ ! -e "$T/out.json" ]'
printf '[{"id":"CV-a1-b","service":"api","status":"confirmed","target":"conformanceIssues","match":{"file":"a","violation":"b"},"replaces":[{"target":"notes","match":"18 route registrations found"}]}]' > "$T/b3.json"
check "a confirmed entry with replaces is a WARN: a promoted note is new, never confirmed" \
  'apply < "$T/b3.json" 2>&1 | grep -qF "a finding promoted from a note is '"'"'new'"'"'"'

# Malformed blocks are refused whole.
for bad in 'not json' '{"id":"x"}' '[{"id":"x","service":"api","status":"fixed","target":"notes"}]' \
           '[{"id":"x","service":"api","status":"new","target":"derived"}]' '[{"service":"api","status":"new","target":"none"}]' \
           '[{"id":"x","service":"api","status":"refuted","target":"notes"}]'; do
  rm -f "$T/out.json"
  if ! echo "$bad" | apply >/dev/null 2>"$T/err" && [ ! -e "$T/out.json" ] && grep -q '^REFUSED: ' "$T/err" && ! grep -q Traceback "$T/err"; then
    echo "PASS: malformed block refused with one line, nothing written: $bad"; pass=$((pass+1))
  else
    echo "FAIL: malformed block not refused cleanly: $bad"; fail=$((fail+1))
  fi
done

# The whole report on stdin: the last otel-writeback fence is the block.
{ echo "## OTel Coverage Audit"; echo '```otel-writeback'; echo '[]'; echo '```'; echo "text"
  echo '```otel-writeback'; echo '[{"id":"CR-a0-b","service":"worker","status":"new","target":"highCardinalityAttributes","value":"order.id"}]'; echo '```'; } > "$T/report.md"
rm -f "$T/out.json"; apply < "$T/report.md" >/dev/null 2>&1
check "a whole report on stdin uses its last otel-writeback block" \
  '[ "$(q "d[\"services\"][1][\"derived\"][\"highCardinalityAttributes\"]")" = "[\"order.id\"]" ]'

# The auditor's documented example block is valid, and applies to a cache that holds its matches.
awk '/^```otel-writeback$/{f=1;next} f&&/^```$/{exit} f' agents/brownfield-auditor.md > "$T/example.json"
python3 - "$T/example.json" > "$T/excache.json" <<'PY'
import json, sys
b = json.load(open(sys.argv[1]))
ci = [dict(e["match"], line=1, severity="warning", source="scanner") for e in b
      if e["target"] == "conformanceIssues" and e["status"] in ("corrected", "refuted")]
notes = [e["match"] for e in b if e["target"] == "notes" and "match" in e]
print(json.dumps({"schemaVersion": "2", "scannedAt": "2026-11-28T10:11:12Z", "pluginVersion": "0.25.3",
  "services": [{"id": "api", "derived": {"conformanceIssues": ci, "highCardinalityAttributes": [], "notes": notes}}]}))
PY
OUTX=$(python3 scripts/apply_audit.py --cache "$T/excache.json" --now "$NOW" --out "$T/exout.json" < "$T/example.json" 2>&1)
check "the auditor's documented example block parses and applies with no WARN" \
  '[ -s "$T/example.json" ] && echo "$OUTX" | grep -q "^OK: " && ! echo "$OUTX" | grep -q "^WARN"'

# --- the pipeline Step 5 runs: apply_audit.py, then write_context.py --input --edit ----------
G="$T/repo"; git init -q "$G"; mkdir -p "$G/.claude"
python3 - "$T/cache.json" "$VERSION" > "$G/.claude/otel-context.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1])); d["pluginVersion"] = sys.argv[2]; print(json.dumps(d))
PY
(cd "$G" && python3 "$OLDPWD/scripts/apply_audit.py" --cache .claude/otel-context.json --now "$NOW" --out .claude/otel-scan.json < "$T/block.json" >/dev/null)
WC=$(cd "$G" && python3 "$OLDPWD/scripts/write_context.py" --input .claude/otel-scan.json --output .claude/otel-context.json \
  --existing .claude/otel-context.json --plugin-root "$OLDPWD" --edit 2>&1); rcw=$?
check "write_context.py --edit accepts the write-back on a cache scanned three days ago" \
  '[ $rcw -eq 0 ] && python3 -c "import json,sys; d=json.load(open(sys.argv[1])); assert d[\"services\"][0][\"derived\"][\"highCardinalityAttributes\"]==[\"user.id\",\"tenant.id\"]" "$G/.claude/otel-context.json" \
   && [ ! -e "$G/.claude/otel-scan.json" ] && [ -z "$(git -C "$G" status --porcelain --untracked-files=all)" ]'
(cd "$G" && python3 "$OLDPWD/scripts/apply_audit.py" --cache .claude/otel-context.json --now "$NOW" --out .claude/otel-scan.json < "$T/report.md" >/dev/null)
check "without --edit the same write is refused: the old scannedAt fails the #202 clock check" \
  '! (cd "$G" && python3 "$OLDPWD/scripts/write_context.py" --input .claude/otel-scan.json --output .claude/otel-context.json --existing .claude/otel-context.json >/dev/null 2>&1)'
python3 - "$G/.claude/otel-scan.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1])); d["scannedAt"] = "2026-12-01T09:09:09Z"; json.dump(d, open(sys.argv[1], "w"))
PY
check "--edit refuses a scannedAt that differs from the existing cache's (an edit keeps the scan's stamps)" \
  '! (cd "$G" && python3 "$OLDPWD/scripts/write_context.py" --input .claude/otel-scan.json --output .claude/otel-context.json --existing .claude/otel-context.json --edit >/dev/null 2>&1)'
check "--edit without --existing is refused" \
  '! python3 scripts/write_context.py --input "$G/.claude/otel-scan.json" --output "$T/x.json" --edit >/dev/null 2>&1 && [ ! -e "$T/x.json" ]'

# --- the documents ------------------------------------------------------------------------
EVAL=commands/otel-evaluate.md; AUD=agents/brownfield-auditor.md
flat() { tr '\n' ' ' < "$1" | tr -s ' '; }
check "Step 5 runs apply_audit.py through py.sh and writes through write_context.py --input --edit" \
  'grep -qF "\"\${CLAUDE_PLUGIN_ROOT}/scripts/apply_audit.py\" \\" "$EVAL" \
   && flat "$EVAL" | grep -qF -- "--input .claude/otel-scan.json --output .claude/otel-context.json \\ --existing .claude/otel-context.json --edit"'
check "Step 5 no longer carries prose write rules, and writes nothing without a block" \
  '! grep -qF "Apply all four" "$EVAL" && flat "$EVAL" | grep -qF "If the report has no \`otel-writeback\` block, write nothing and say so"'
check "the auditor ends with the block, and a promoted note is new with the note in replaces" \
  'flat "$AUD" | grep -qF "End the report with ONE fenced block tagged \`otel-writeback\`" \
   && flat "$AUD" | grep -qF "**A finding you promoted from a cached \`derived.notes\` entry is \`new\`**"'
check "the auditor documents splits and category moves" \
  'flat "$AUD" | grep -qF "**A split**" && flat "$AUD" | grep -qF "\"reason\": \"recategorised:<CAT>\""'
check "the scanner files a missing OTLP endpoint in notes, never conformanceIssues (#373)" \
  'flat agents/repo-context-scanner.md | grep -qF "It goes in \`notes\`, never \`conformanceIssues\` (#373)"'
check "/otel-enrich's cache edit uses --edit too" 'flat commands/otel-enrich.md | grep -qF "with \`--existing\` and \`--edit\`"'

echo
echo "apply-audit: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
