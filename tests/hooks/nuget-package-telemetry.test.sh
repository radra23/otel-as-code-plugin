#!/usr/bin/env bash
# tests/hooks/nuget-package-telemetry.test.sh
# Locks #215: a Meter/ActivitySource registered by name (AddMeter/AddSource) that isn't defined
# in this repo's own source may live inside a referenced NuGet package. The scanner (which has
# Bash) checks the local NuGet cache; the auditor (which does not have Bash) only ever surfaces
# what the scanner already recorded, never re-attempts the check itself.
set -uo pipefail
cd "$(dirname "$0")/../.."
source tests/hooks/lib/prose.sh   # prose / flat: phrases match across line breaks (#259)
pass=0; fail=0
check() { if eval "$2"; then echo "PASS: $1"; pass=$((pass+1)); else echo "FAIL: $1"; fail=$((fail+1)); fi; }

SCANNER="agents/repo-context-scanner.md"
AUDITOR="agents/brownfield-auditor.md"

check "scanner defines the AddMeter/AddSource-by-name detection rule" \
  'prose "$SCANNER" | grep -qF ".NET meters/sources registered BY NAME from a referenced package (#215)"'
check "scanner checks the local NuGet cache path convention before attempting anything" \
  'grep -qF "~/.nuget/packages/<id>/" "$SCANNER"'
check "scanner requires grep -a (or strings), not plain grep, against a binary DLL — the exact empirically-confirmed gotcha" \
  'prose "$SCANNER" | grep -qF "grep -a -o" \
   && prose "$SCANNER" | grep -qiF "plain \`grep\` with no binary override silently" \
   && prose "$SCANNER" | grep -qiF "confirmed empirically"'
check "scanner records all three outcomes in derived.notes: confirmed, not-cached, cached-but-absent" \
  'prose "$SCANNER" | grep -qF "confirmed defined in package" \
   && prose "$SCANNER" | grep -qF "present in the local NuGet cache" \
   && prose "$SCANNER" | grep -qF "not found in package"'
check "scanner is explicit this reads literal string constants, not decompilation" \
  'prose "$SCANNER" | grep -qi "not decompiling anything"'

check "auditor states it has no Bash tool and so cannot inspect a DLL itself" \
  'prose "$AUDITOR" | grep -qF "You have no \`Bash\` tool" && prose "$AUDITOR" | grep -qiF "cannot inspect a NuGet-cached DLL yourself"'
check "auditor surfaces the scanner's derived.notes verbatim rather than re-attempting or second-guessing" \
  'prose "$AUDITOR" | grep -qiF "rather than re-attempting or second-guessing it"'
check "auditor treats a confirmed match as a plain fact, not a finding needing a severity/ID" \
  'prose "$AUDITOR" | grep -qiF "is a plain fact worth noting"'
check "auditor says to name the specific attribute/package, not a generic could-not-verify line" \
  "prose \"\$AUDITOR\" | grep -qiF \"don't just say\" && prose \"\$AUDITOR\" | grep -qiF 'some telemetry could not be verified'"

echo ""
echo "Results: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
