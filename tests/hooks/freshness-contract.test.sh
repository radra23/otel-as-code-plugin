#!/usr/bin/env bash
# tests/hooks/freshness-contract.test.sh
# Guards the #30 contract: the scanner's `identityInputs` (agents/repo-context-scanner.md) must be
# EXACTLY the set that /otel-init Step 1's freshness regex (commands/otel-init.md) can reproduce.
# When they disagree, the recomputed set never equals the stored set, so the cache is judged stale
# on every command forever — a cache that can never hit. The two were written independently and
# never cross-checked, which is how that shipped; this test cross-checks them. It also guards #150:
# a service with no identity input to fingerprint (a config-only repo) must always read as stale.
# And the scanner's prose basename list must name the same files as the regex (check 5).
set -uo pipefail
cd "$(dirname "$0")/../.."
source tests/hooks/lib/prose.sh   # prose / flat: phrases match across line breaks (#259)
pass=0; fail=0

SCANNER="agents/repo-context-scanner.md"
INIT="commands/otel-init.md"

# The /otel-init Step 1 freshness regex, kept identical to commands/otel-init.md. If the doc's
# regex legitimately changes, update this line too — that update IS the point of check 0.
REGEX='(^|/)(package\.json|pnpm-workspace\.yaml|pyproject\.toml|requirements\.txt|setup\.py|go\.mod|go\.work|Cargo\.toml|Gemfile|composer\.json|pom\.xml|build\.gradle(\.kts)?|settings\.gradle(\.kts)?|global\.json|Directory\.Packages\.props|[^/]+\.(csproj|fsproj|sln)|([^/]+\.)?Dockerfile(\.[^/]+)?|host\.json|serverless\.yml|CODEOWNERS)$'

# check 0: otel-init.md carries EXACTLY the regex this test mirrors. This compared only a
# prefix before, so appending a new alternative to the doc — the way every new manifest type
# arrives — slipped past silently while the mirror went stale. Compare the whole expression.
if grep -qF "$REGEX" "$INIT"; then
  echo "PASS: /otel-init Step 1 carries exactly the freshness regex this test mirrors"; pass=$((pass+1))
else
  echo "FAIL: /otel-init Step 1 freshness regex differs from REGEX in this test — update the mirror"; fail=$((fail+1))
  echo "  test mirror: $REGEX"
  echo "  in the doc : $(grep -oE "\(\^\|/\)\([^']*\)\\\$" "$INIT" | head -1)"
fi

# check 1: every path in the scanner's documented identityInputs example is reproducible by the regex.
if python3 - "$SCANNER" "$REGEX" <<'PY'
import json, re, sys
doc = open(sys.argv[1]).read()
m = re.search(r'"identityInputs"\s*:\s*(\[[^\]]*\])', doc)
if not m:
    print("no identityInputs example found in scanner doc"); sys.exit(1)
paths = json.loads(m.group(1))
rx = re.compile(sys.argv[2])
bad = [p for p in paths if not rx.search(p)]
if bad:
    print("identityInputs example not reproducible by the Step 1 regex:", bad); sys.exit(1)
print("ok:", paths); sys.exit(0)
PY
then
  echo "PASS: scanner identityInputs example is reproducible by the Step 1 regex"; pass=$((pass+1))
else
  echo "FAIL: scanner identityInputs example has a path the Step 1 regex cannot produce (#30)"; fail=$((fail+1))
fi

# check 2: the scanner no longer defines identityInputs to include bare service root directories,
# the specific broad-prose bug from #30.
if ! prose "$SCANNER" | grep -q "service root directories themselves"; then
  echo "PASS: scanner no longer includes bare service root directories in identityInputs"; pass=$((pass+1))
else
  echo "FAIL: scanner still lists bare service root directories in identityInputs (#30 regression)"; fail=$((fail+1))
fi

# check 3 (#150): an in-scope service no identity input covers must make the cache STALE. Without
# this rule a repo with zero identity inputs fingerprints the empty set, so both sides are `[]` and
# the cache reads as current forever, whatever happens to its deployment config.
if prose "$INIT" | grep -q "is \*\*uncovered\*\* when no \`identityInputs\` path other than" \
   && tr '\n' ' ' < "$INIT" | tr -s ' ' | grep -qF "\`identityInputs\` and \`extraInputs\` are both empty, the cache is STALE"; then
  echo "PASS: /otel-init Step 1 treats uncovered services / empty identityInputs as stale (#150)"; pass=$((pass+1))
else
  echo "FAIL: /otel-init Step 1 lost the uncovered-service / empty-identityInputs stale rule (#150)"; fail=$((fail+1))
fi
if prose "$SCANNER" | grep -q "An empty list is valid" && prose "$SCANNER" | grep -q "always stale"; then
  echo "PASS: scanner documents empty identityInputs as valid and always-stale (#150)"; pass=$((pass+1))
else
  echo "FAIL: scanner no longer documents the empty-identityInputs contract (#150)"; fail=$((fail+1))
fi

# check 4 (#150): the keycloak-deployment fixture is the repro, a deployment-only service that the
# Step 1 regex can't match at all. If someone adds a manifest to it, the fixture stops exercising
# the empty-set case, and this check says so.
KC_DIR="fixtures/keycloak-deployment"
kc_matches=$(cd "$KC_DIR" && find . -type f | sed 's|^\./||' | grep -E "$REGEX" || true)
if [ -d "$KC_DIR" ] && [ -z "$kc_matches" ]; then
  echo "PASS: $KC_DIR has no identity inputs, so it exercises the empty-set case (#150)"; pass=$((pass+1))
else
  echo "FAIL: $KC_DIR is missing or now has identity inputs ($kc_matches) — it no longer reproduces #150"; fail=$((fail+1))
fi

# check 5: the scanner's prose list of identity basenames and the Step 1 regex name the same
# files, in both directions. Check 1 only covers the JSON example, so the prose drifted:
# pnpm-workspace.yaml, go.work and settings.gradle(.kts) were in the regex and the example but
# missing from the list the scanner is told to follow, so a scanner obeying the prose stored
# fewer paths than Step 1 recomputes and the cache read as stale on every run in those repos.
if python3 - "$SCANNER" "$REGEX" <<'PY'
import re, sys
doc = re.sub(r'\s+', ' ', open(sys.argv[1]).read())  # one line: wrap-independent (#259)
m = re.search(r'basename is one of (.*?)Nothing else', doc)
if not m:
    print("no 'basename is one of ... Nothing else' list found in scanner doc"); sys.exit(1)
# `*.csproj` names a pattern, not a file; test it as a concrete basename.
names = [n.replace('*', 'x') for n in re.findall(r'`([^`]+)`', m.group(1))]
body = sys.argv[2][len('(^|/)('):-len(')$')]
alts, depth, cur = [], 0, ''
for ch in body:  # split on top-level '|' only; nested groups keep theirs
    if ch == '|' and depth == 0:
        alts.append(cur); cur = ''
        continue
    depth += (ch == '(') - (ch == ')')
    cur += ch
alts.append(cur)
unmatched = [n for n in names if not any(re.fullmatch(a, n) for a in alts)]
missing = [a for a in alts if not any(re.fullmatch(a, n) for n in names)]
if unmatched: print("in the prose list but not the regex:", unmatched)
if missing: print("in the regex but not the prose list:", missing)
sys.exit(1 if unmatched or missing else 0)
PY
then
  echo "PASS: scanner prose basename list and the Step 1 regex name the same files"; pass=$((pass+1))
else
  echo "FAIL: scanner prose basename list and the Step 1 regex disagree"; fail=$((fail+1))
fi

# check 6: every fixture holding a language manifest from the scanner's `runtime` evidence table
# (agents/repo-context-scanner.md) has at least one identity input. The regex once omitted Gemfile,
# composer.json and setup.py, so every Ruby, PHP or setup.py-only Python service without a Dockerfile was "uncovered" under the
# #150 rule and re-scanned on every command: the cache could never hit. Fixtures with no manifest
# (java-greenfield is a bare App.java the e2e compiles directly) aren't detected as services at
# all, so they have nothing to cover; keycloak-deployment must stay uncovered (check 4).
MANIFEST='(^|/)(package\.json|pyproject\.toml|requirements\.txt|setup\.py|pom\.xml|build\.gradle(\.kts)?|[^/]+\.(csproj|fsproj)|go\.mod|Gemfile|composer\.json|Cargo\.toml)$'
uncovered=""
for d in fixtures/*/; do
  name=$(basename "$d")
  files=$(cd "$d" && find . -type f | sed 's|^\./||')
  echo "$files" | grep -qE "$MANIFEST" || continue
  if ! echo "$files" | grep -qE "$REGEX"; then
    uncovered="$uncovered $name"
  fi
done
if [ -z "$uncovered" ]; then
  echo "PASS: every fixture with a language manifest has an identity input"; pass=$((pass+1))
else
  echo "FAIL: fixtures with no identity input (cache would always read stale):$uncovered"; fail=$((fail+1))
fi

# --- #208: test projects / tooling-only manifests must be excluded from identityInputs, in
# lockstep between /otel-init Step 1 and the scanner's prose, the same way check 0 guards the
# include regex above. ---
EXCLUDE='(^|/)[^/]*[Tt]ests?\.(csproj|fsproj)$|(^|/)[Tt]ests?/'

if grep -qF "$EXCLUDE" "$INIT"; then
  echo "PASS: /otel-init Step 1 carries exactly the test/tooling EXCLUDE pattern this test mirrors"; pass=$((pass+1))
else
  echo "FAIL: /otel-init Step 1 EXCLUDE pattern differs from this test's mirror — update it (#208)"; fail=$((fail+1))
fi
if grep -qF "$EXCLUDE" "$SCANNER"; then
  echo "PASS: scanner carries exactly the same EXCLUDE pattern, in lockstep with /otel-init (#208)"; pass=$((pass+1))
else
  echo "FAIL: scanner's EXCLUDE pattern differs from /otel-init Step 1 — the two sets will never agree (#208)"; fail=$((fail+1))
fi

# check: applying REGEX then EXCLUDE to the real #94 dotnet-testproject fixture drops its test
# .csproj entirely — proof the pipeline (not just the pattern text) does what #208 asks.
TESTPROJ_DIR="fixtures/dotnet-testproject"
testproj_survivors=$(cd "$TESTPROJ_DIR" && find . -type f | sed 's|^\./||' | grep -E "$REGEX" | grep -vE "$EXCLUDE" || true)
if [ -d "$TESTPROJ_DIR" ] && [ -z "$testproj_survivors" ]; then
  echo "PASS: REGEX+EXCLUDE drops the dotnet-testproject fixture's test .csproj entirely (#208)"; pass=$((pass+1))
else
  echo "FAIL: dotnet-testproject fixture still has identity inputs after EXCLUDE ($testproj_survivors) — #208 regression"; fail=$((fail+1))
fi

# check (#374): a test project the exclude drops must not read as an uncovered service, or #150
# marks the cache stale on every run. Runs the Step 1 rule on a repo with a real service, both
# test-project shapes (a tests/ directory and a joined *WebTests name) and a deployment-only service.
if prose "$INIT" | grep -qF "exclude pattern dropped every one of them (#374)" \
   && grep -qF "exclude pattern dropped (a test project, #374)" "$SCANNER"; then
  echo "PASS: /otel-init Step 1 and the scanner exempt identity-excluded test projects from #150 (#374)"; pass=$((pass+1))
else
  echo "FAIL: the identity-excluded exemption from the uncovered rule is missing on one side (#374)"; fail=$((fail+1))
fi
TREE='src/Api/Api.csproj
src/Api.WebTests/Api.WebTests.csproj
tests/Api.Tests/Api.Tests.csproj
deploy/keycloak/values.yaml
CODEOWNERS'
matched=$(echo "$TREE" | grep -E "$REGEX" | grep -vE '(^|/)CODEOWNERS$' || true)
kept=$(echo "$matched" | grep -vE "$EXCLUDE" || true)
under() { echo "$1" | grep -E "^$2(/|$)" || true; }
uncovered_374=""
for root in src/Api src/Api.WebTests tests/Api.Tests deploy/keycloak; do
  [ -n "$(under "$kept" "$root")" ] && continue          # covered
  [ -n "$(under "$matched" "$root")" ] && continue       # every match excluded on purpose (#374)
  uncovered_374="$uncovered_374 $root"
done
if [ "$uncovered_374" = " deploy/keycloak" ]; then
  echo "PASS: only the deployment-only service is uncovered; excluded test projects are not (#374)"; pass=$((pass+1))
else
  echo "FAIL: uncovered services were [$uncovered_374 ], expected [ deploy/keycloak ] (#374)"; fail=$((fail+1))
fi

# check: otel-init documents identityExclude as ADDITIVE to the defaults, and the scanner says
# the same — a repo adding its own pattern must not accidentally lose the built-in test coverage.
if prose "$INIT" | grep -qiF "identityExclude\` is additive" && prose "$SCANNER" | grep -qF "additive to the two patterns above"; then
  echo "PASS: identityExclude is documented as additive to the defaults on both sides (#208)"; pass=$((pass+1))
else
  echo "FAIL: identityExclude's additive-not-replacing contract is missing on one side (#208)"; fail=$((fail+1))
fi


# --- #225: the fingerprint hash must be shell-neutral (no sha256sum/cut, which don't exist on
# Windows PowerShell), and both files must define it the SAME way ---
# #367: both run the hash through scripts/py.sh (the commands by ${CLAUDE_PLUGIN_ROOT}, the scanner
# by the pyRunnerPath it is passed), so the runner differs in spelling and the algorithm must not.
PY_FINGERPRINT_ALGO='-c "import sys,hashlib; print(hashlib.sha256(sys.stdin.buffer.read()).hexdigest()[:16])"'
INIT_FINGERPRINT_CMD="git hash-object --stdin-paths | bash \"\${CLAUDE_PLUGIN_ROOT}/scripts/py.sh\" $PY_FINGERPRINT_ALGO"
SCANNER_FINGERPRINT_CMD="git hash-object --stdin-paths | bash \"<pyRunnerPath>\" $PY_FINGERPRINT_ALGO"

if ! prose "$INIT" | grep -qF "sha256sum | cut -c1-16" && ! prose "$SCANNER" | grep -qF "sha256sum | cut -c1-16"; then
  echo "PASS: neither file defines the fingerprint via sha256sum/cut any more (#225)"; pass=$((pass+1))
else
  echo "FAIL: sha256sum | cut -c1-16 still appears somewhere — not shell-neutral (#225)"; fail=$((fail+1))
fi

if grep -qF "$INIT_FINGERPRINT_CMD" "$INIT" && grep -qF "$SCANNER_FINGERPRINT_CMD" "$SCANNER"; then
  echo "PASS: otel-init and the scanner define the IDENTICAL fingerprint, both run through scripts/py.sh (#225, #367)"; pass=$((pass+1))
else
  echo "FAIL: the fingerprint command is missing, differs between the two files, or calls python3 directly (#225, #367)"; fail=$((fail+1))
fi

if prose "$INIT" | grep -qF "do not exist on Windows PowerShell"; then
  echo "PASS: otel-init explains python3 replaces sha256sum/cut because they don't exist on PowerShell (#225)"; pass=$((pass+1))
else
  echo "FAIL: otel-init no longer explains why python3 replaces sha256sum/cut (#225)"; fail=$((fail+1))
fi

if prose "$INIT" | grep -qF "read and concatenate each file" && prose "$SCANNER" | grep -qF "read and concatenate the files"; then
  echo "PASS: the non-git-repo fallback (read+concatenate bytes, same sorted order, SHA-256) is defined on both sides (#225)"; pass=$((pass+1))
else
  echo "FAIL: the non-git-repo fallback definition is missing on one side (#225)"; fail=$((fail+1))
fi

# #226 review: the fingerprint command's duplication-with-parity-test is deliberate (mirrors the
# pre-existing identityInputs regex lockstep just above it), not a smell to collapse into a
# Read-able path reference -- both files must say so explicitly, or a later editor "fixes" it
# into an inconsistency with its own sibling rule.
if prose "$SCANNER" | grep -qF "the SAME lockstep" && prose "$SCANNER" | grep -qF "not a new duplication to prune"; then
  echo "PASS: scanner explains the fingerprint duplication mirrors the identityInputs lockstep, on purpose"; pass=$((pass+1))
else
  echo "FAIL: scanner no longer explains why the fingerprint duplication is intentional"; fail=$((fail+1))
fi
if prose "$INIT" | grep -qF "kept as two copies in" && prose "$INIT" | grep -qF "not a reference to it"; then
  echo "PASS: otel-init explains the fingerprint duplication mirrors the identityInputs lockstep, on purpose"; pass=$((pass+1))
else
  echo "FAIL: otel-init no longer explains why the fingerprint duplication is intentional"; fail=$((fail+1))
fi

# Teeth: prove the python3 replacement is actually byte-identical to the old sha256sum|cut
# pipeline it replaces, not just plausible-sounding prose.
OLD_HASH="$(git hash-object .claude/CLAUDE.md AGENTS.md | sha256sum | cut -c1-16)"
NEW_HASH="$(printf '.claude/CLAUDE.md\nAGENTS.md\n' | git hash-object --stdin-paths | bash scripts/py.sh -c "import sys,hashlib; print(hashlib.sha256(sys.stdin.buffer.read()).hexdigest()[:16])")"
if [ "$OLD_HASH" = "$NEW_HASH" ]; then
  echo "PASS: teeth: the python3 fingerprint command reproduces the exact same hash as sha256sum|cut did (#225)"; pass=$((pass+1))
else
  echo "FAIL: teeth: python3 fingerprint ($NEW_HASH) diverges from the old sha256sum|cut result ($OLD_HASH) (#225)"; fail=$((fail+1))
fi

# --- #374 B/C: services the regex cannot see are covered by files the cache names ------------
# A deployment-only workload, or a service in a repo with no manifest, was uncovered, so the cache
# was stale on every run (10-15 min, 230k-315k tokens per re-scan in the field). The scanner now
# stores extraInputs/extraFingerprint/extraDirs/extraListingHash; Step 1 recomputes them. These
# checks run the documented commands, read out of both files, on real git repos.
LIST_INIT=$(grep -F 'git ls-files --cached --others --exclude-standard -- <extraDirs...>' "$INIT" | sed 's/^ *//')
LIST_SCAN=$(grep -F 'git ls-files --cached --others --exclude-standard -- <extraDirs...>' "$SCANNER" | sed 's/^ *//')
FP_INIT=$(grep -F 'git hash-object --stdin-paths | bash "${CLAUDE_PLUGIN_ROOT}/scripts/py.sh"' "$INIT" | head -1 | sed 's/^ *//')
if [ -n "$LIST_INIT" ] && [ "${LIST_INIT//\$\{CLAUDE_PLUGIN_ROOT\}\/scripts\/py.sh/<pyRunnerPath>}" = "$LIST_SCAN" ]; then
  echo "PASS: the extraListingHash command is identical in /otel-init Step 1 and the scanner (#374)"; pass=$((pass+1))
else
  echo "FAIL: the extraListingHash command differs between /otel-init and the scanner, or is missing (#374)"; fail=$((fail+1))
fi
PLUG=$(pwd)
listing() { # <repo> <dirs...>: the documented command, with the dirs substituted
  local repo=$1; shift
  local cmd=${LIST_INIT//\$\{CLAUDE_PLUGIN_ROOT\}/$PLUG}
  cmd=${cmd/<extraDirs...>/$*}
  (cd "$repo" && eval "$cmd")
}
fingerprint() { # <repo> <paths...>
  local repo=$1; shift
  local cmd=${FP_INIT//\$\{CLAUDE_PLUGIN_ROOT\}/$PLUG}
  (cd "$repo" && printf '%s\n' "$@" | eval "$cmd")
}
ck() { if eval "$2"; then echo "PASS: $1"; pass=$((pass+1)); else echo "FAIL: $1"; fail=$((fail+1)); fi; }
R=$(mktemp -d); trap 'rm -rf "$R"' EXIT

# B: a GitOps repo, two deployment-only workloads, no identity input at all.
B="$R/gitops"; mkdir -p "$B/deploy/keycloak" "$B/deploy/grafana" "$B/docs"
git init -q "$B"
printf 'replicas: 1\n' > "$B/deploy/keycloak/values.yaml"; printf 'kind: Deployment\n' > "$B/deploy/keycloak/deployment.yaml"
printf 'replicas: 2\n' > "$B/deploy/grafana/values.yaml"; printf '# ops\n' > "$B/README.md"
B_IN=$( (cd "$B" && { git ls-files; git ls-files --others --exclude-standard; } | grep -E "$REGEX" || true) )
ck "the GitOps repo has no identity input, so before #374 B it was stale on every run" '[ -z "$B_IN" ]'
EXTRA="deploy/grafana/values.yaml deploy/keycloak/deployment.yaml deploy/keycloak/values.yaml"
DIRS="deploy/grafana deploy/keycloak"
# shellcheck disable=SC2086
FP0=$(fingerprint "$B" $EXTRA); LS0=$(listing "$B" $DIRS)
ck "the stored values recompute identically with nothing changed (the cache stays current)" \
  '[ ${#FP0} -eq 16 ] && [ ${#LS0} -eq 16 ] && [ "$(fingerprint "$B" $EXTRA)" = "$FP0" ] && [ "$(listing "$B" $DIRS)" = "$LS0" ]'
printf 'more docs\n' > "$B/docs/runbook.md"; printf '# ops 2\n' > "$B/README.md"
ck "a new file outside extraDirs, and a root file edit, change neither hash" \
  '[ "$(fingerprint "$B" $EXTRA)" = "$FP0" ] && [ "$(listing "$B" $DIRS)" = "$LS0" ]'
printf 'replicas: 3\n' > "$B/deploy/keycloak/values.yaml"
ck "editing a stored values file changes extraFingerprint (stale)" '[ "$(fingerprint "$B" $EXTRA)" != "$FP0" ]'
printf 'replicas: 1\n' > "$B/deploy/keycloak/values.yaml"
printf 'kind: Service\n' > "$B/deploy/keycloak/service.yaml"
ck "a new manifest next to the stored ones changes extraListingHash (stale)" \
  '[ "$(fingerprint "$B" $EXTRA)" = "$FP0" ] && [ "$(listing "$B" $DIRS)" != "$LS0" ]'
rm "$B/deploy/keycloak/service.yaml"
printf 'deploy/keycloak/service.yaml\n' > "$B/.gitignore"; printf 'x\n' > "$B/deploy/keycloak/service.yaml"
git -C "$B" add .gitignore >/dev/null; LS0=$(listing "$B" $DIRS)  # .gitignore sits at the root, outside extraDirs
ck "a git-ignored file next to them does not count" '[ -e "$B/deploy/keycloak/service.yaml" ] && [ "$(listing "$B" $DIRS)" = "$LS0" ]'
rm "$B/deploy/grafana/values.yaml"
ck "a removed stored file is detected (Step 1 checks existence first; the listing changes too)" \
  '[ ! -e "$B/deploy/grafana/values.yaml" ] && [ "$(listing "$B" $DIRS)" != "$LS0" ]'

# C: a TypeScript repo with no manifest; the root folder is never listed.
C="$R/ts"; mkdir -p "$C/src"; git init -q "$C"
printf '{}\n' > "$C/tsconfig.json"; printf 'export {}\n' > "$C/src/index.ts"
FPC=$(fingerprint "$C" src/index.ts tsconfig.json); LSC=$(listing "$C" src)
printf 'x\n' > "$C/NOTES.md"
ck "manifest-less repo: a new root-level file does not mark it stale (the root is never in extraDirs)" \
  '[ "$(fingerprint "$C" src/index.ts tsconfig.json)" = "$FPC" ] && [ "$(listing "$C" src)" = "$LSC" ]'
printf '{"strict":true}\n' > "$C/tsconfig.json"
ck "manifest-less repo: editing a stored root file changes extraFingerprint (stale)" \
  '[ "$(fingerprint "$C" src/index.ts tsconfig.json)" != "$FPC" ]'

# The prose rules on both sides.
ck "Step 1: extraInputs covers a service (under its rootDir, or one of its deployment.configFiles)" \
  'prose "$INIT" | grep -qF "A service is **not** uncovered either when \`freshness.extraInputs\` covers it (#374)"'
ck "Step 1: a missing extraInputs path, a different extraFingerprint or extraListingHash is STALE" \
  'prose "$INIT" | grep -qF "If any \`extraInputs\` path no longer exists, the cache is STALE" \
   && prose "$INIT" | grep -qF "Recompute \`extraFingerprint\` with the SAME command as step 4" \
   && prose "$INIT" | grep -qF "recompute \`extraListingHash\`. A different value"'
ck "Step 1 no longer claims re-scanning an uncovered service is cheap" '! prose "$INIT" | grep -qF "Re-scanning such a service is"'
ck "the scanner stores the four fields, with the root left out of extraDirs" \
  'for f in extraInputs extraFingerprint extraDirs extraListingHash; do grep -qF "\"$f\":" "$SCANNER" || exit 1; done \
   && prose "$SCANNER" | grep -qF "leaving out the repo root"'
ck "the scanner never adds an identityInputs path or a covered service to extraInputs" \
  'prose "$SCANNER" | grep -qF "Never add a path that is already in \`identityInputs\`, and nothing for a covered service"'

echo ""
echo "Results: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
