#!/usr/bin/env bash
# tests/hooks/auditor-guidance-gaps.test.sh
# Locks #227, four gaps in brownfield-auditor's guidance:
#   1. No rule on whether an installed package's own source (node_modules / site-packages) may be
#      cited as evidence of what it emits, stronger than inferring behavior from a version number.
#   2. PII dimension (§7) had no canonical personal-data attribute list, unlike the cardinality
#      dimension's canonical high-cardinality identifier list in the same skill file.
#   3. language-maturity's per-language "Auto" row read as covering every bundled instrumentation
#      package at that same maturity, with no instruction to check a specific package that pins
#      below its siblings (the .NET EntityFrameworkCore case was the only named exception).
#   4. The SDK-health table had no row for the serverless freeze/thaw risk: a periodic batch
#      flush cannot be relied on between invocations.
set -uo pipefail
cd "$(dirname "$0")/../.."
source tests/hooks/lib/prose.sh   # prose / flat: phrases match across line breaks (#259)
pass=0; fail=0
check() { if eval "$2"; then echo "PASS: $1"; pass=$((pass+1)); else echo "FAIL: $1"; fail=$((fail+1)); fi; }

AUDITOR="agents/brownfield-auditor.md"
SEMCONV="skills/semconv-discipline/SKILL.md"
MATURITY="skills/language-maturity/SKILL.md"

# --- item 1: node_modules / installed-package source as evidence ---
check "auditor says reading an installed package's own source outranks a version-based heuristic" \
  'prose "$AUDITOR" | grep -qF "Reading an installed package'"'"'s own source is stronger evidence than its version number alone"'
check "auditor distinguishes this (readable JS/Python source) from the #215 DLL case (binary, out of reach)" \
  'prose "$AUDITOR" | grep -qF "ships plain-text source you CAN" && grep -qF "(#215" "$AUDITOR"'
check "auditor warns a zero-match grep against minified/bundled output is not evidence of absence" \
  'prose "$AUDITOR" | grep -qiF "minified/bundled output can" \
   && prose "$AUDITOR" | grep -qF "fall back to the version-based heuristic"'

# --- item 2: canonical PII attribute-pattern list ---
check "semconv-discipline defines a canonical personal-data attribute pattern section" \
  'prose "$SEMCONV" | grep -qF "## Canonical Personal-Data Attribute Patterns (#227)"'
check "the PII section gives both a by-name list and an independent by-value-shape list" \
  'prose "$SEMCONV" | grep -qF "**By attribute name**" && prose "$SEMCONV" | grep -qF "**By value shape**" \
   && prose "$SEMCONV" | grep -qF "matched as an exact key or as the attribute'"'"'s final dotted segment"'
check "the by-name list includes the common personal-data attribute keys" \
  'prose "$SEMCONV" | grep -qF "\`user.email\`, \`user.name\`, \`user.full_name\`, \`user.phone\`"'
check "auditor dimension 7 cross-references the canonical list instead of inventing examples from memory" \
  'prose "$AUDITOR" | grep -qF "Match against the canonical list, not memory (#227)" \
   && grep -qF "Canonical" "$AUDITOR" && prose "$AUDITOR" | grep -qF "Attribute Patterns"'
check "teeth: the new PII section does not disturb semconv-lint's 2-line cardinality-list extraction" \
  '[ "$(grep -A2 "hook'"'"'s extraction depends on its shape" "$SEMCONV" | tail -1)" \
     = "\`user.id\`, \`session.id\`, \`request.id\`, \`order.id\`." ]'

# --- item 3: per-package auto-instrumentation maturity caveat ---
check "language-maturity explains the Auto row is the mechanism's maturity, not every bundled package's" \
  'prose "$MATURITY" | grep -qF "## The \"Auto\" row is the mechanism'"'"'s maturity, not every bundled package'"'"'s (#227)"'
check "it generalizes the .NET EntityFrameworkCore exception as a pattern that can recur anywhere" \
  'prose "$MATURITY" | grep -qiF "the same shape can recur in any ecosystem"'
check "it tells the reader to check a specific installed package rather than trusting the blanket row" \
  'prose "$MATURITY" | grep -qiF "without checking" && prose "$MATURITY" | grep -qF "report it as an \`MB\` finding"'

# --- item 4: serverless row in SDK health ---
check "auditor adds a serverless flush-cannot-be-relied-on check to SDK health (dimension 4)" \
  'prose "$AUDITOR" | grep -qF "Serverless host: a periodic batch flush cannot be relied on (#227)"'
check "it explains the freeze/thaw mechanism, not just asserts a rule" \
  'prose "$AUDITOR" | grep -qiF "execution environment can freeze between" \
   && prose "$AUDITOR" | grep -qiF "cannot fire"'
check "it ties to the already-generated per-invocation flush pattern (CLI shape) rather than inventing a new one" \
  'prose "$AUDITOR" | grep -qF "flush every invocation, not only on"'
check "it classifies the gap as live, not latent, since it recurs on normal operation" \
  'prose "$AUDITOR" | grep -qiF "is a live finding (data loss in normal operation), not a"'

echo
echo "auditor-guidance-gaps: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
