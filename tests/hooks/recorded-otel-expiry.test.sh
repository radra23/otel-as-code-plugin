#!/usr/bin/env bash
# tests/hooks/recorded-otel-expiry.test.sh
# Locks #371: an `existingOtel` entry /otel-instrument recorded ("source": "recorded-by-command")
# must not outlive its files. The scanner kept such an entry whenever it found no OTel on disk, so
# after /otel-instrument ran on a branch that was never merged, the cache still claimed traces and
# metrics on a checkout with no bootstrap file, and /otel-evaluate, which only double-checked the
# "no OTel" direction, went on to read paths that did not exist.
set -uo pipefail
cd "$(dirname "$0")/../.."
pass=0; fail=0
check() { if eval "$2"; then echo "PASS: $1"; pass=$((pass+1)); else echo "FAIL: $1"; fail=$((fail+1)); fi; }

SCANNER="agents/repo-context-scanner.md"
EVAL="commands/otel-evaluate.md"
flat() { tr '\n' ' ' < "$1" | tr -s ' '; }

check "scanner keeps a recorded-by-command entry only while one of its bootstrapFiles exists" \
  'flat "$SCANNER" | grep -qF "AND at least one of the prior entry'"'"'s \`bootstrapFiles\` still exists, keep the prior entry"'
check "scanner never keeps the entry on 'no OTel found' alone (the pre-#371 wording is gone)" \
  '! flat "$SCANNER" | grep -qF "you found no OTel on disk for that service, keep the prior entry"'
check "scanner drops an entry whose every bootstrap file is gone, and records why in derived.notes" \
  'flat "$SCANNER" | grep -qF "the entry has expired (#371" \
   && flat "$SCANNER" | grep -qF "naming the vanished \`bootstrapFiles\`"'

check "a kept entry keeps only the bootstrapFiles that still exist (no vanished path written back)" \
  'flat "$SCANNER" | grep -qF "but with only the \`bootstrapFiles\` that still exist" \
   && flat "$SCANNER" | grep -qF "Never write a \`bootstrapFiles\` path that does not exist"'

check "/otel-evaluate Step 1 verifies the 'has OTel' direction too" \
  'grep -qF "Verify the other direction too (#371)" "$EVAL"'
check "the check corrects the flags and bootstrapFiles instead of only warning" \
  'flat "$EVAL" | grep -qF "set its three flags to \`false\` and its \`bootstrapFiles\` to \`[]\`"'
check "evaluate prunes vanished paths in every case, including a dependency with no bootstrap file left" \
  'flat "$EVAL" | grep -qF "In every other case, still drop the paths that do not exist" \
   && flat "$EVAL" | grep -qF "When none exists but the manifest still declares an OTel dependency, keep the flags, set \`bootstrapFiles\` to \`[]\`"'
check "Step 2 never reads a bootstrap path the check did not find" \
  'grep -qF "Step 2 never reads a path this" "$EVAL"'
check "the reverse check sits in Step 1, before Step 2 builds the read list" \
  '[ "$(grep -n "Verify the other direction too (#371)" "$EVAL" | cut -d: -f1)" -lt "$(grep -n "^## Step 2:" "$EVAL" | cut -d: -f1)" ] \
   && [ "$(grep -n "Verify the other direction too (#371)" "$EVAL" | cut -d: -f1)" -gt "$(grep -n "^## Step 1:" "$EVAL" | cut -d: -f1)" ]'

echo
echo "recorded-otel-expiry: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
