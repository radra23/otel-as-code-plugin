#!/usr/bin/env bash
# tests/e2e/evaluate-health.sh
# Runs /otel-evaluate Step 3's bootstrap-health snippets, read out of commands/otel-evaluate.md
# together with the environment their command line sets, against the golden Node.js and Python
# bootstraps and real packages. #369: the API returns a ProxyTracerProvider whatever is
# registered, so a check on the proxy reported `traces: false` for every healthy Node.js service,
# and the SDK now registers logs through `@opentelemetry/api` rather than
# `@opentelemetry/api-logs`. #370: both goldens turn export off when no endpoint is set, so a
# check run without one reported all-false for a healthy bootstrap; the documented command sets
# a dummy endpoint, and every case here runs with none in the environment; scripts/deps_match.py
# must agree with a real npm lockfile and catch a stale @opentelemetry/api under it. Needs node, npm,
# python3 (3.10+) and network access to npm and PyPI; no Docker.
# Usage: bash tests/e2e/evaluate-health.sh
set -uo pipefail
cd "$(dirname "$0")/../.."
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
pass=0; fail=0

# snippet <bullet> <command regex> <out file>: the body between the command line ending in `-c "`
# or `-e "` and the closing `  "` of that bullet's block. Prints the command line's leading
# VAR=value assignments, which every run below applies exactly as written.
snippet() {
  awk -v bullet="$1" -v cmd="$2" -v out="$3" '
    index($0, bullet) == 1 {f=1}
    f && !j && $0 ~ cmd {j=1; line=$0; sub(/^  /, "", line); n=split(line, w, " ");
      for (i=1; i<=n && w[i] ~ /^[A-Z_]+=/; i++) printf "%s ", w[i]; next}
    j && /^  "$/ {exit}
    j {sub(/^  /, ""); print > out}' commands/otel-evaluate.md
}
NODE_ENV_SET=$(snippet "- **Node.js**" 'node -e "$' "$WORK/health.cjs")
PY_ENV_SET=$(snippet "- **Python**" '<venv-python> -I -c "$' "$WORK/health.py.tmpl")
for f in health.cjs health.py.tmpl; do
  if [ -s "$WORK/$f" ] && grep -qE 'JSON.stringify\(report\)|json.dumps\(report\)' "$WORK/$f"; then
    echo "PASS: read the $f health snippet out of commands/otel-evaluate.md"; pass=$((pass+1))
  else
    echo "FAIL: could not read the $f health snippet out of commands/otel-evaluate.md"; exit 1
  fi
done
for v in "$NODE_ENV_SET" "$PY_ENV_SET"; do
  case "$v" in
    *OTEL_EXPORTER_OTLP_ENDPOINT=*) echo "PASS: the documented command sets a dummy endpoint: $v"; pass=$((pass+1)) ;;
    *) echo "FAIL: the documented command sets no OTEL_EXPORTER_OTLP_ENDPOINT (#370): '$v'"; fail=$((fail+1)) ;;
  esac
done
grep -vF "require('./tracing.js');" "$WORK/health.cjs" > "$WORK/health-unloaded.cjs"
sed 's/<bootstrap_module>/tracing/' "$WORK/health.py.tmpl" > "$WORK/health.py"
sed '/^import <bootstrap_module>$/d' "$WORK/health.py.tmpl" > "$WORK/health-unloaded.py"

mkdir -p "$WORK/node" "$WORK/py"
cp tests/snapshots/instrument/nodejs/package.json tests/snapshots/instrument/nodejs/tracing.js "$WORK/node/"
mv "$WORK/health.cjs" "$WORK/health-unloaded.cjs" "$WORK/node/"
cp tests/snapshots/instrument/python/requirements.txt tests/snapshots/instrument/python/tracing.py "$WORK/py/"

echo "installing the golden Node.js bootstrap's packages..."
# The snippet requires @opentelemetry/api, which an app that imports it declares itself.
(cd "$WORK/node" && npm install --no-audit --no-fund --loglevel=error >/dev/null \
  && npm install --no-audit --no-fund --loglevel=error @opentelemetry/api@1.10.0 >/dev/null) \
  || { echo "FAIL: npm install" >&2; exit 1; }
echo "installing the golden Python bootstrap's packages into a virtualenv..."
(cd "$WORK/py" && python3 -m venv .venv && .venv/bin/pip install -q -r requirements.txt >/dev/null) \
  || { echo "FAIL: pip install" >&2; exit 1; }

# #370: the lockfile check on a real npm install and a real virtualenv. npm wrote the lockfile, so
# the fresh install matches it; a downgraded @opentelemetry/api (the field report's shape) does not.
deps() { bash scripts/py.sh scripts/deps_match.py --root "$WORK" --service-root "$1" --language "$2"; }
lockcheck() {
  if echo "$2" | grep -qF "$3"; then echo "PASS: $1"; pass=$((pass+1)); else echo "FAIL: $1: $2"; fail=$((fail+1)); fi
}
lockcheck "deps_match: a fresh npm install matches its package-lock.json" "$(deps node nodejs)" '"match": true'
lockcheck "deps_match: the golden requirements.txt pins nothing with ==, so there is nothing to compare" \
  "$(deps py python)" '"match": null'
# node_modules goes stale when the lockfile moves on without a reinstall; npm itself refuses 1.9.0
# here (the SDK's peer range), so the real 1.9.0 package is unpacked over the installed one.
cp -R "$WORK/node" "$WORK/node-stale"
(cd "$WORK" && npm pack --silent @opentelemetry/api@1.9.0 >/dev/null && rm -rf node-stale/node_modules/@opentelemetry/api \
  && mkdir node-stale/node_modules/@opentelemetry/api && tar -xzf opentelemetry-api-1.9.0.tgz --strip-components=1 \
  -C node-stale/node_modules/@opentelemetry/api) || { echo "FAIL: unpack @opentelemetry/api 1.9.0" >&2; exit 1; }
lockcheck "deps_match: @opentelemetry/api downgraded under the lockfile -> mismatch" \
  "$(deps node-stale nodejs)" '"installed": "1.9.0", "locked": "1.10.0"'
rm -rf "$WORK/node-stale"

# check <label> <expected JSON> <dir> <command...>: runs with no endpoint in the environment, plus
# the documented VAR=value assignments, exactly as the command in Step 3 does.
check() {
  local label=$1 want=$2 dir=$3; shift 3
  local got
  got=$(cd "$dir" && env -u OTEL_EXPORTER_OTLP_ENDPOINT "$@" 2>/dev/null | tail -1)
  if [ "$got" = "$want" ]; then
    echo "PASS: $label: $got"; pass=$((pass+1))
  else
    echo "FAIL: $label: got '$got', want '$want'"; fail=$((fail+1))
  fi
}
# shellcheck disable=SC2086 # the documented assignments are separate words on purpose
check "Node.js, no endpoint in the environment, logs off by default (Development)" \
  '{"traces":true,"metrics":true,"logs":false}' "$WORK/node" $NODE_ENV_SET node health.cjs
# shellcheck disable=SC2086
check "Node.js with OTEL_LOGS_EXPORTER=otlp" \
  '{"traces":true,"metrics":true,"logs":true}' "$WORK/node" $NODE_ENV_SET OTEL_LOGS_EXPORTER=otlp node health.cjs
# shellcheck disable=SC2086
check "Node.js bootstrap not loaded: every provider is the default" \
  '{"traces":false,"metrics":false,"logs":false}' "$WORK/node" $NODE_ENV_SET node health-unloaded.cjs
# shellcheck disable=SC2086
check "Python, no endpoint in the environment, in the service's own virtualenv" \
  '{"traces": true, "metrics": true, "logs": false}' "$WORK/py" $PY_ENV_SET .venv/bin/python -I -c "$(cat "$WORK/health.py")"
# shellcheck disable=SC2086
check "Python bootstrap not loaded: every provider is the default" \
  '{"traces": false, "metrics": false, "logs": false}' "$WORK/py" $PY_ENV_SET .venv/bin/python -I -c "$(cat "$WORK/health-unloaded.py")"

echo
echo "Results: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
