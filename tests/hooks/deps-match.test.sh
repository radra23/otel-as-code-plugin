#!/usr/bin/env bash
# tests/hooks/deps-match.test.sh
# Locks #370's lockfile check: /otel-evaluate Step 3 must not report a bootstrap's health from
# packages that differ from the lockfile. A field run found @opentelemetry/api 1.9.1 installed with
# 1.10.0 locked, and the check went on to describe code the service does not ship.
# scripts/deps_match.py compares them by reading files only; these trees are what it reads.
set -uo pipefail
cd "$(dirname "$0")/../.."
pass=0; fail=0
check() { if eval "$2"; then echo "PASS: $1"; pass=$((pass+1)); else echo "FAIL: $1"; fail=$((fail+1)); fi; }
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
run() { bash scripts/py.sh scripts/deps_match.py --root "$T/$1" --service-root "$2" --language "$3"; }
field() { python3 -c 'import json,sys; d=json.load(sys.stdin); print(json.dumps(d.get(sys.argv[1])))' "$1"; }

# --- Node.js ---------------------------------------------------------------------------------
mknode() { # <repo> <svc dir> <installed api version or ""> ; lockfile at the repo root (a workspace)
  local r="$T/$1" s="$T/$1/$2"; mkdir -p "$s"
  cat > "$r/package-lock.json" <<'EOF'
{"lockfileVersion": 3, "packages": {
  "": {"name": "root"},
  "node_modules/@opentelemetry/api": {"version": "1.10.0"},
  "node_modules/@opentelemetry/sdk-node": {"version": "0.301.2"},
  "node_modules/@opentelemetry/test-utils": {"version": "0.1.0", "dev": true},
  "node_modules/express": {"version": "5.0.0"},
  "svc/node_modules/@opentelemetry/core": {"version": "2.1.0"},
  "node_modules/svc": {"resolved": "svc", "link": true}
}}
EOF
  mkdir -p "$r/node_modules/@opentelemetry/sdk-node" "$r/svc/node_modules/@opentelemetry/core"
  echo '{"version": "0.301.2"}' > "$r/node_modules/@opentelemetry/sdk-node/package.json"
  echo '{"version": "2.1.0"}' > "$r/svc/node_modules/@opentelemetry/core/package.json"
  if [ -n "$3" ]; then
    mkdir -p "$r/node_modules/@opentelemetry/api"
    echo "{\"version\": \"$3\"}" > "$r/node_modules/@opentelemetry/api/package.json"
  fi
}
mknode node-ok svc 1.10.0
out=$(run node-ok svc nodejs)
check "Node: installed equals locked (hoisted and nested entries, dev entry not installed) -> match true" \
  '[ "$(echo "$out" | field match)" = "true" ]'
check "Node: the lockfile is found above the service root" \
  '[ "$(echo "$out" | field lockfile)" = "\"package-lock.json\"" ]'

mknode node-stale svc 1.9.1
out=$(run node-stale svc nodejs)
check "Node: the field report's case, api 1.9.1 installed with 1.10.0 locked -> match false" \
  '[ "$(echo "$out" | field match)" = "false" ] && echo "$out" | grep -qF "\"package\": \"node_modules/@opentelemetry/api\", \"installed\": \"1.9.1\", \"locked\": \"1.10.0\""'

mknode node-missing svc ""
out=$(run node-missing svc nodejs)
check "Node: a locked runtime package that is not installed -> match false, installed null" \
  'echo "$out" | grep -qF "\"installed\": null, \"locked\": \"1.10.0\""'

mkdir -p "$T/node-nolock/svc"
check "Node: no package-lock.json -> match null with a reason" \
  '[ "$(run node-nolock svc nodejs | field match)" = "null" ] && run node-nolock svc nodejs | grep -qF "no package-lock.json"'

mkdir -p "$T/node-outside/repo/svc"; cp "$T/node-ok/package-lock.json" "$T/node-outside/"
check "Node: never reads a lockfile above --root" \
  '[ "$(run node-outside/repo svc nodejs | field match)" = "null" ]'

# --- Python ----------------------------------------------------------------------------------
mkvenv() { # <repo> <site-packages path under the service> <api version>
  local s="$T/$1/svc/$2"; mkdir -p "$s/opentelemetry_api-$3.dist-info" "$s/opentelemetry_sdk-1.39.0.dist-info" \
    "$s/opentelemetry_instrumentation_fastapi-0.60b0.dist-info" "$s/fastapi-0.120.0.dist-info"
}
reqs='fastapi==0.120.0
opentelemetry-api==1.39.0  # the API
opentelemetry-sdk[grpc]==1.39.0 ; python_version >= "3.9"
opentelemetry-instrumentation-fastapi==0.60b0
opentelemetry-exporter-otlp>=1.39'
mkvenv py-ok .venv/lib/python3.12/site-packages 1.39.0; printf '%s\n' "$reqs" > "$T/py-ok/svc/requirements.txt"
out=$(run py-ok svc python)
check "Python: requirements.txt pins equal the venv (extras, markers, comments, b versions; >= ignored) -> match true" \
  '[ "$(echo "$out" | field match)" = "true" ]'

mkvenv py-win .venv/Lib/site-packages 1.38.0; printf '%s\n' "$reqs" > "$T/py-win/svc/requirements.txt"
out=$(run py-win svc python)
check "Python: a Windows-layout venv (Lib/site-packages) is read, and a stale package -> match false" \
  'echo "$out" | grep -qF "\"package\": \"opentelemetry-api\", \"installed\": \"1.38.0\", \"locked\": \"1.39.0\""'

mkvenv py-missing venv/lib/python3.11/site-packages 1.39.0
printf '%s\nopentelemetry-exporter-otlp-proto-http==1.39.0\n' "$reqs" > "$T/py-missing/svc/requirements.txt"
check "Python: a pinned requirement that is not installed -> match false (venv/ also found)" \
  'run py-missing svc python | grep -qF "\"package\": \"opentelemetry-exporter-otlp-proto-http\", \"installed\": null"'

mkvenv py-uv .venv/lib/python3.12/site-packages 1.38.0
cat > "$T/py-uv/uv.lock" <<'EOF'
version = 1
[[package]]
name = "opentelemetry-api"
version = "1.39.0"
[[package]]
name = "opentelemetry-exporter-gcp"
version = "1.0.0"
EOF
printf 'opentelemetry-api==1.38.0\n' > "$T/py-uv/svc/requirements.txt"
out=$(run py-uv svc python)
if python3 -c 'import tomllib' 2>/dev/null && bash scripts/py.sh -c 'import tomllib' 2>/dev/null; then
  check "Python: uv.lock wins over requirements.txt; an entry not installed is not counted" \
    'echo "$out" | grep -qF "\"installed\": \"1.38.0\", \"locked\": \"1.39.0\"" && ! echo "$out" | grep -qF exporter-gcp && echo "$out" | grep -qF "\"lockfile\": \"uv.lock\""'
else
  echo "SKIP: uv.lock case needs Python 3.11+ (tomllib)"
fi

mkdir -p "$T/py-novenv/svc/.venv"; printf 'opentelemetry-api==1.39.0\n' > "$T/py-novenv/svc/requirements.txt"
check "Python: a venv with no site-packages -> match null" \
  '[ "$(run py-novenv svc python | field match)" = "null" ]'
mkvenv py-noreq .venv/lib/python3.12/site-packages 1.39.0
check "Python: no lockfile and no requirements.txt -> match null with a reason" \
  'run py-noreq svc python | grep -qF "\"match\": null, \"reason\": \"no uv.lock, poetry.lock or requirements.txt\""'

check "a service root outside --root is a usage error (exit 2)" \
  '! run py-ok ../.. python >/dev/null 2>&1; [ "$(run py-ok ../.. python >/dev/null 2>&1; echo $?)" = 2 ]'

# --- the command runs it before the health snippet -------------------------------------------
EVAL=commands/otel-evaluate.md
flat() { tr '\n' ' ' < "$1" | tr -s ' '; }
line_of() { grep -nF "$1" "$EVAL" | head -1 | cut -d: -f1; }
check "/otel-evaluate Step 3 runs deps_match.py through py.sh" \
  'grep -qF "bash \"\${CLAUDE_PLUGIN_ROOT}/scripts/py.sh\" \"\${CLAUDE_PLUGIN_ROOT}/scripts/deps_match.py\" --root <repo root> --service-root <rootDir> --language <nodejs|python>" "$EVAL"'
check "a mismatch records checked:false with the lockfile reason and skips the snippet" \
  'flat "$EVAL" | grep -qF "On \`\"match\": false\`, do not run the check: record \`{\"checked\": false, \"reason\": \"installed deps differ from lockfile:"'
check "the lockfile check comes after Step 3 starts and before the health snippets" \
  '[ "$(line_of "scripts/deps_match.py")" -gt "$(line_of "## Step 3:")" ] && [ "$(line_of "scripts/deps_match.py")" -lt "$(line_of "OTEL_EXPORTER_OTLP_ENDPOINT=http://127.0.0.1:9 <venv-python>")" ]'

echo
echo "deps-match: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
