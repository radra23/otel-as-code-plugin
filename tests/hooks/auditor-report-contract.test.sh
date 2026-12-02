#!/usr/bin/env bash
# tests/hooks/auditor-report-contract.test.sh
# Locks #226, six gaps in brownfield-auditor's output contract:
#   1. Finding IDs were "a short hash" with no actual algorithm an auditor (no Bash, no code
#      execution) can compute deterministically -- replaced with a MECHANICAL substring-copying
#      construction that needs no arithmetic.
#   2. The severity scale (CRITICAL/HIGH/MEDIUM/MINOR) never said how it maps onto
#      semconv-discipline's own error/warning/acceptable cardinality tiers -- added an explicit
#      mapping (error->HIGH, warning->MEDIUM).
#   3. The report template lacked fix kind (code/config/infra), latent-vs-live,
#      "unverifiable from source", and "deliberate decision confirmed" as structured annotations.
#   4. A zero-match search read as a clean result with no way to tell a broken search from a
#      genuinely clean one -- added a positive-control requirement.
#   5. A scanner rescan silently dropped auditor-sourced derived.* entries (nothing left to
#      re-verify) and a `refuted` CV finding was hard-deleted (no retained history) -- scanner now
#      unions auditor-sourced/refuted entries forward across a rescan; otel-evaluate now sets
#      refuted:true/refutedAt on a CV entry instead of deleting it.
#   6. Nothing stamped the auditor's own `Scanned:` line from a real clock -- otel-evaluate now
#      passes a real scanTime, and the auditor is told to use it verbatim, never invent a date.
set -uo pipefail
cd "$(dirname "$0")/../.."
source tests/hooks/lib/prose.sh   # prose / flat: phrases match across line breaks (#259)
pass=0; fail=0
check() { if eval "$2"; then echo "PASS: $1"; pass=$((pass+1)); else echo "FAIL: $1"; fail=$((fail+1)); fi; }

AUDITOR="agents/brownfield-auditor.md"
EVAL="commands/otel-evaluate.md"
SCANNER="agents/repo-context-scanner.md"
INSTR="commands/otel-instrument.md"

# --- item 1: deterministic, mechanical (non-hash) stable IDs ---
check "auditor explains it has no tool to compute a real hash, so the ID is mechanical substring-copying" \
  'prose "$AUDITOR" | grep -qF "you have no tool to compute" \
   && prose "$AUDITOR" | grep -qF "pure substring-copying"'
check "auditor's ID construction is a numbered, reproducible 3-step procedure using FULL strings (no truncation)" \
  'prose "$AUDITOR" | grep -qF "Take the finding'"'"'s basename: the file'"'"'s basename with its last extension removed" \
   && prose "$AUDITOR" | grep -qF "Append the line number if the finding is anchored to one, else \`0\`" \
   && prose "$AUDITOR" | grep -qF "the finding'"'"'s distinguishing keyword, in full"'
check "the no-truncation choice is explained as a deliberate collision-avoidance decision" \
  'prose "$AUDITOR" | grep -qiF "never truncated" && grep -qiF "collisions" "$AUDITOR" \
   && grep -qF "http.method\`/\`http.mime\`" "$AUDITOR"'
check "worked example no longer uses sequence-looking IDs (SC-1/SC-2/CV-1..4) that contradict the rule" \
  '! prose "$AUDITOR" | grep -qF "[SC-1] Metrics" && ! prose "$AUDITOR" | grep -qF "[CV-1] tracing.js" \
   && ! prose "$AUDITOR" | grep -qF "[CV-2] tracing.js" && ! prose "$AUDITOR" | grep -qF "[CV-4] tracing.js"'
check "worked example no longer uses the old truncated IDs either" \
  '! grep -qF "[CV-tra12-serv]" "$AUDITOR" && ! grep -qF "[CR-dtl103-user]" "$AUDITOR"'
check "worked example uses the full (untruncated) mechanical ID for the tracing.js:12 service.name finding" \
  'prose "$AUDITOR" | grep -qF "[CV-tracing12-servicename] tracing.js:12"'
check "SC (signal coverage) findings use the signal-name exception, not the file+line formula" \
  'prose "$AUDITOR" | grep -qF "SC-metrics\`, \`SC-logs\`" \
   && prose "$AUDITOR" | grep -qF "[SC-metrics] Metrics"'
check "a third exception covers other file-less findings (MB/CF with a distinguishing name but no file)" \
  'prose "$AUDITOR" | grep -qiF "No file at all, but one clear distinguishing name exists" \
   && grep -qF "CF-otelsemconvstabilityoptin" "$AUDITOR"'
check "EX findings use the parent directory name as the keyword, consistently across both worked examples" \
  'prose "$AUDITOR" | grep -qiF "use the PARENT DIRECTORY name as the keyword" \
   && grep -qF "EX-overview0-dashboards" "$AUDITOR" && grep -qF "EX-api0-alerts" "$AUDITOR"'
check "otel-instrument's --fix example IDs match the new untruncated mechanical scheme" \
  'grep -qF "CV-tracing12-servicename,SH-tracing0-simplespanprocessor" "$INSTR"'

# Teeth: extract the Semconv Violations worked example's file/line/attribute AND its shown ID
# directly from the doc (not hardcoded test literals), independently recompute the ID per the
# stated procedure, and confirm they match -- this is tied to the actual file under test, so it
# would catch the worked example and the stated ID drifting apart from each other, not just
# re-assert a fixed assumption about what the doc currently says.
check "teeth: the stated mechanical procedure, applied to values extracted from the doc itself, reproduces the doc's own worked ID" \
  'python3 -c "
import re
text = open(\"$AUDITOR\").read()
# Extract the worked Semconv Violations example line for the service.name finding.
m = re.search(r\"\[CV-([a-z0-9-]+)\] (\S+):(\d+) [^\n]*?(service\.name) set as span attribute\", text)
assert m, \"could not find the tracing.js:12 service.name worked example in the doc\"
shown_id, file_part, line_part, attr = m.group(1), m.group(2), m.group(3), m.group(4)
basename = re.sub(r\"[^a-z0-9]\", \"\", file_part.rsplit(\".\", 1)[0].lower())
keyword = re.sub(r\"[^a-z0-9]\", \"\", attr.lower())
computed = f\"{basename}{line_part}-{keyword}\"
assert computed == shown_id, f\"computed {computed!r} != doc'"'"'s own shown id {shown_id!r}\"
print(\"ok\")
"'

# #375: files that share a basename take parent directories, nearest first, until unique. Teeth:
# implement the rule and require it to give the doc's own examples and distinct IDs for the two
# real collision shapes (per-environment values files; __init__.py).
check "auditor disambiguates files that share a basename by their parent directories (#375)" \
  'prose "$AUDITOR" | grep -qF "When two files give the same basename (#375)"'
check "teeth: the #375 rule gives the doc's own examples and distinct IDs for both collision shapes" \
  'python3 -c "
import re
text = re.sub(r\"\s+\", \" \", open(\"$AUDITOR\").read())
strip = lambda s: re.sub(r\"[^a-z0-9]\", \"\", s.lower())
def ids(paths):
    out = {}
    for p in paths:
        parts = p.split(\"/\")
        base = strip(parts[-1].rsplit(\".\", 1)[0])
        dirs = [strip(d) for d in parts[:-1]][::-1]
        others = [q for q in paths if q != p and strip(q.split(\"/\")[-1].rsplit(\".\", 1)[0]) == base]
        def key(q, n):
            qd = [strip(d) for d in q.split(\"/\")[:-1]][::-1]
            return \"\".join(reversed(qd[:n]))
        n = 0
        while others and any(key(q, n) == \"\".join(reversed(dirs[:n])) for q in others) and n < len(dirs):
            n += 1
        out[p] = \"\".join(reversed(dirs[:n])) + base
    return out
vals = [\"environments/int/values/app.yaml\", \"environments/pre-prod/values/app.yaml\", \"environments/sbx/values/app.yaml\", \"src/tracing.js\"]
got = ids(vals)
assert got[\"environments/int/values/app.yaml\"] == \"intvaluesapp\", got
assert got[\"environments/pre-prod/values/app.yaml\"] == \"preprodvaluesapp\", got
assert got[\"src/tracing.js\"] == \"tracing\", got
assert len(set(got.values())) == len(vals), got
init = ids([\"api/orders/__init__.py\", \"api/users/__init__.py\"])
assert sorted(init.values()) == [\"ordersinit\", \"usersinit\"], init
for shown in (\"\`intvaluesapp\` and \`sbxvaluesapp\`\", \"\`ordersinit\` and \`usersinit\`\"):
    assert shown in text, shown
print(\"ok\")
"'

# --- item 2: cardinality tier -> severity mapping ---
check "auditor maps semconv-discipline error/warning cardinality tiers onto HIGH/MEDIUM" \
  'prose "$AUDITOR" | grep -qF "Cardinality tier → severity mapping (#226)" \
   && prose "$AUDITOR" | grep -qF "metric dimension) → **HIGH**" \
   && prose "$AUDITOR" | grep -qF "warning\` (span attribute) → **MEDIUM**"'

# --- item 3: richer report fields (annotations) ---
check "auditor defines fix: code/config/infra, latent/live, unverifiable, deliberate-decision annotations" \
  'prose "$AUDITOR" | grep -qF "**\`fix: code\` / \`fix: config\` / \`fix: infra\`**" \
   && prose "$AUDITOR" | grep -qF "**\`latent\` / \`live\`**" \
   && prose "$AUDITOR" | grep -qF "**\`unverifiable from source\`**" \
   && prose "$AUDITOR" | grep -qF "**\`deliberate decision confirmed\`**"'
check "worked example actually uses the new annotations, not just defines them" \
  'prose "$AUDITOR" | grep -qF "fix: code, live" && prose "$AUDITOR" | grep -qF "fix: config" \
   && prose "$AUDITOR" | grep -qF "unverifiable from source"'
check "otel-instrument --fix explicitly skips fix: config / fix: infra findings" \
  'prose "$INSTR" | grep -qF "reported back as skipped too, for the same reason"'

# --- item 4: positive-control requirement for zero-match searches ---
check "auditor requires a positive control before trusting a clean (zero-match) search result" \
  'prose "$AUDITOR" | grep -qF "A zero-match search needs a positive control before you trust it (#226)" \
   && prose "$AUDITOR" | grep -qiF "not independently confirmed"'

# --- item 5: cache retains auditor-sourced / refuted entries across a rescan ---
check "scanner unions auditor-sourced derived entries forward across a rescan instead of replacing" \
  'prose "$SCANNER" | grep -qF "Carry forward \`\"source\": \"auditor\"\` entries across a rescan" \
   && prose "$SCANNER" | grep -qiF "union, never replace"'
check "scanner also carries a refuted:true entry forward the same way" \
  'prose "$SCANNER" | grep -qF "carrying \`\"refuted\": true\`"'
check "the write-back marks a refuted conformanceIssues entry refuted, never deletes it (#226; apply_audit.py since #373)" \
  'tr "\n" " " < "$EVAL" | tr -s " " | grep -qF "and never deletes it (#226" \
   && grep -qF "refuted: keep it," scripts/apply_audit.py && grep -qF "[\"refuted\"] = True" scripts/apply_audit.py'
check "a refuted CR key is still removed (string-list shape has no per-entry history slot)" \
  'grep -qF "highCardinalityAttributes new: add the key; corrected: rename it; refuted: remove it" scripts/apply_audit.py'
check "auditor knows a refuted:true entry it is handed is retained history, not something to re-litigate" \
  'prose "$AUDITOR" | grep -qF "is a claim a PRIOR audit already disproved"'

# --- item 6: real scanTime, never an invented date ---
check "otel-evaluate passes a real scanTime to the auditor before dispatch" \
  'prose "$EVAL" | grep -qF "\`scanTime\`: run \`date -u +%Y-%m-%dT%H:%M:%SZ\` right before this dispatch"'
check "auditor stamps Scanned: from scanTime verbatim, never an invented date" \
  'prose "$AUDITOR" | grep -qF "Stamp the report'"'"'s \`Scanned:\` line with this value" \
   && prose "$AUDITOR" | grep -qF "never a remembered or invented date"'
check "auditor says what to print when scanTime was not provided, rather than guessing one" \
  'prose "$AUDITOR" | grep -qF "not provided — command did not pass scanTime"'

echo
echo "auditor-report-contract: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
