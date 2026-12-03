#!/usr/bin/env bash
# tests/e2e/enrich.sh
# Proves /otel-enrich's spans end to end, for Node.js, TypeScript, Python, Go and Java, against the pinned
# grafana/otel-lgtm stack from the golden compose file:
#   - Node: tests/enrich/node-app + the golden tracing.js; spans around an async function, an
#     arrow function and a class method (scripts/enrich.py span).
#   - TypeScript: tests/enrich/ts-app + the same tracing.js; spans around a Next.js-shaped route
#     handler, a NestJS-shaped class method and a typed arrow function, plus the counter, built
#     with the project's own tsc before it runs.
#   - Python: fixtures/python-greenfield + the golden tracing.py; a span around a FastAPI route
#     handler, which must keep its signature (the request body still validates).
#   - Go: tests/enrich/go-app + the golden tracing.go, go.mod and go.sum; spans around a net/http
#     handler (from the request's context), a func and a method (from their ctx), and the counter
#     and the histogram, built with the real go.opentelemetry.io/otel the golden pins, behind
#     otelhttp (#321).
#   - Java: tests/enrich/java-app under the pinned OpenTelemetry Java agent; @WithSpan on a method,
#     a static method and a nested class's method, nested under the agent's server span, and the
#     thrown exception recorded on the span; and the counter, the histogram and a gauge, compiled
#     against the real opentelemetry-api the agent is built on and bridged by the agent (#321).
# Asserts, reading back the way /otel-enrich does (scripts/lgtm_check.py span, Tempo through
# Grafana's datasource proxy): each span arrives, nested where the code nests it; a thrown error
# is recorded on the span and still reaches the caller; and `enrich.py remove` restores every file
# byte for byte.
#
# Business metrics (scripts/enrich.py metric, names from tests/enrich/context.json): the Node app
# emits the counter and the histogram the Grafana golden has panels for, and the panels' OWN
# queries, read out of tests/snapshots/grafana/main.tf.snap, must return data from the stack's
# Prometheus. The Python app does the same against the documented query shapes.
# Needs Docker with compose, Node 18+, Python 3.9+ with venv, Go 1.26+, a JDK 11+, and network for
# the image, npm, pip, the Go module proxy, Maven Central and the agent's GitHub release.
set -euo pipefail
cd "$(dirname "$0")/../.."
SRC=$PWD
WORK=$(mktemp -d)
APP_PID=""
stop() { [ -n "$APP_PID" ] && { kill "$APP_PID" 2>/dev/null || true; wait "$APP_PID" 2>/dev/null || true; }; APP_PID=""; }
cleanup() {
  stop
  (cd "$WORK/stack" && docker compose -f otel-local.compose.yaml down -v >/dev/null 2>&1) || true
  rm -rf "$WORK"
}
trap cleanup EXIT
enrich() { python3 "$SRC/scripts/enrich.py" "$@"; }
span() { python3 "$SRC/scripts/lgtm_check.py" span --grafana "http://localhost:$GRAFANA_PORT" --wait 90 "$@"; }
CTX="$SRC/tests/enrich/context.json"
metric() { python3 "$SRC/scripts/enrich.py" metric --context "$CTX" "$@"; }
ln_of() { grep -n -F -- "$2" "$1" | head -1 | cut -d: -f1; }
# panel_ok <name> <promql> <names regex> [--positive]: the query returns a number; on failure show
# what Prometheus has under similar names, and with which job labels.
panel_ok() {
  local name="$1" expr="$2" names="$3"; shift 3
  if python3 "$SRC/scripts/lgtm_check.py" query --grafana "http://localhost:$GRAFANA_PORT" --expr "$expr" --wait 120 --names "$names" "$@"; then
    ok "$name"
  else
    bad "$name"
    curl -s -G "http://localhost:$GRAFANA_PORT/api/datasources/proxy/uid/prometheus/api/v1/query" \
      --data-urlencode "query=count by (__name__, job) ({__name__=~\"$names\"})" | head -c 1500; echo
  fi
}
# golden_expr <text the expr contains> <job>: one panel query from the Grafana golden, ready to run.
golden_expr() {
  python3 - "$SRC/tests/snapshots/grafana/main.tf.snap" "$1" "$2" <<'PY'
import re, sys
snap, needle, job = sys.argv[1:4]
for line in open(snap, encoding="utf-8"):
    m = re.match(r'\s*expr\s*=\s*"(.*)"\s*$', line)
    if m and needle in m.group(1):
        print(m.group(1).replace('\\"', '"').replace("${var.service_name}", job))
        break
else:
    sys.exit(f"no panel query containing {needle!r} in {snap}")
PY
}
failed=0
ok() { echo "PASS: $1"; }
bad() { echo "FAIL: $1"; failed=1; }

mkdir -p "$WORK/stack"
cp tests/snapshots/local-stack/otel-local.compose.yaml tests/snapshots/local-stack/otel-local.env "$WORK/stack/"
GRAFANA_PORT=$(sed -nE 's/.*"127\.0\.0\.1:([0-9]+):3000".*/\1/p' "$WORK/stack/otel-local.compose.yaml")
(cd "$WORK/stack" && docker compose -f otel-local.compose.yaml up -d)
for _ in $(seq 1 90); do curl -fsS "http://localhost:$GRAFANA_PORT/api/health" >/dev/null 2>&1 && break; sleep 2; done
curl -fsS "http://localhost:$GRAFANA_PORT/api/health" >/dev/null || { echo "FAIL: Grafana never answered"; exit 1; }
ok "local stack up, Grafana on :$GRAFANA_PORT"

# ---------------------------------------------------------------- Node.js
mkdir -p "$WORK/node"
cp -R tests/enrich/node-app/. "$WORK/node/"
cp tests/snapshots/instrument/nodejs/tracing.js "$WORK/node/tracing.js"
cd "$WORK/node"
npm install --no-audit --no-fund --loglevel=error
npm install --no-audit --no-fund --loglevel=error --save @opentelemetry/api    # the dependency note
cp -R "$WORK/node" "$WORK/node-before"
enrich span --root . --file lib/orders.js --function checkout --span-name orders.checkout --tracer-name enrich-orders >/dev/null
enrich span --root . --file lib/orders.js --function loadLines --span-name orders.loadLines --tracer-name enrich-orders >/dev/null
enrich span --root . --file lib/pricing.js --function Pricing.total --span-name pricing.total --tracer-name enrich-orders >/dev/null
RET="return { cartId, lines, status: 'confirmed' };"
metric --root . --file lib/orders.js --function checkout --at "$(ln_of lib/orders.js "$RET")" --where before \
  --name com.example.checkout.order_placed --meter-name enrich-orders >/dev/null
metric --root . --file lib/orders.js --function checkout --at "$(ln_of lib/orders.js "$RET")" --where before \
  --name com.example.checkout.payment_duration --value "(Date.now() - startedAt) / 1000" --meter-name enrich-orders >/dev/null
(set -a; . "$WORK/stack/otel-local.env"; set +a; export OTEL_SERVICE_NAME=enrich-orders PORT=3900; exec node -r ./tracing.js index.js) \
  > app.log 2>&1 & APP_PID=$!
for _ in $(seq 1 30); do curl -fsS http://localhost:3900/health >/dev/null 2>&1 && break; sleep 1; done
body=$(curl -fsS -X POST -H 'Content-Type: application/json' -d '{"cartId":"c1"}' http://localhost:3900/checkout)
[ "$(printf '%s' "$body" | python3 -c 'import json,sys; d=json.load(sys.stdin); print(d["status"], d["totalCents"])')" = "confirmed 900" ] \
  && ok "node: the enriched functions still return the same values" || { bad "node: response changed: $body"; cat app.log; }
code=$(curl -s -o /dev/null -w '%{http_code}' -X POST -H 'Content-Type: application/json' -d '{"cartId":"c2","fail":true}' http://localhost:3900/checkout)
[ "$code" = 500 ] && ok "node: a thrown error still reaches the caller (HTTP 500)" || bad "node: expected 500 from the failing checkout, got $code"
# Business metrics, while the app is still exporting (every 5 s with otel-local.env): five more
# successful checkouts in two bursts, so a rate() over the stored samples has something to show.
checkout_ok() { curl -fsS -o /dev/null -X POST -H 'Content-Type: application/json' -d '{"cartId":"c1"}' http://localhost:3900/checkout; }
checkout_ok; checkout_ok; sleep 7; checkout_ok; checkout_ok; checkout_ok
NODE_JOB="storefront/enrich-orders"     # Prometheus's job label is <service.namespace>/<service.name>
panel_ok "node: the golden counter panel's query returns data" \
  "$(golden_expr com_example_checkout_order_placed_total "$NODE_JOB")" "com_example_checkout.*" --positive
# The checkouts take about 5 ms. With the SDK's default buckets every quantile under 5 s reads
# 2.5; the boundaries enrich.py sets for a histogram in seconds must give a real figure.
panel_ok "node: the golden histogram panel's p50 query returns a duration well under a second" \
  "$(golden_expr 'histogram_quantile(0.50, sum(rate(com_example_checkout_payment_duration' "$NODE_JOB")" "com_example_checkout.*" --positive --max 0.1
out=$(python3 "$SRC/scripts/lgtm_check.py" query --grafana "http://localhost:$GRAFANA_PORT" --wait 30 \
        --expr "sum(com_example_checkout_order_placed_total{job=\"$NODE_JOB\"})")
printf '%s' "$out" | grep -q "first value 6$" \
  && ok "node: the counter counted the 6 successful checkouts and not the failing one" || { bad "node: expected the counter at 6"; echo "$out"; }
stop
span --service enrich-orders --name orders.loadLines --parent orders.checkout \
  && ok "node: orders.loadLines arrived, nested under orders.checkout" || bad "node: orders.loadLines missing or not under orders.checkout"
out=$(span --service enrich-orders --name orders.checkout) && ! printf '%s' "$out" | grep -q "a root span" \
  && ok "node: orders.checkout arrived, inside the request's trace" || { bad "node: orders.checkout missing or a root span"; echo "$out"; }
span --service enrich-orders --name pricing.total >/dev/null \
  && ok "node: pricing.total (a class method) arrived" || bad "node: pricing.total missing"
span --service enrich-orders --name orders.checkout --status error >/dev/null \
  && ok "node: the failing checkout's span recorded the error" || bad "node: no orders.checkout span with an error"
enrich remove --root . >/dev/null
rm -f app.log
diff -r "$WORK/node-before" "$WORK/node" >/dev/null \
  && ok "node: enrich.py remove restored every file byte for byte" || { bad "node: files differ after removal"; diff -r "$WORK/node-before" "$WORK/node" | head; }

# ---------------------------------------------------------------- TypeScript
# tests/enrich/ts-app: a NestJS-shaped service method and a Next.js-shaped route handler in .ts,
# enriched, then built with the project's own tsc (strict) and run with the same golden tracing.js.
mkdir -p "$WORK/ts"
cp -R "$SRC/tests/enrich/ts-app/." "$WORK/ts/"
cp "$SRC/tests/snapshots/instrument/nodejs/tracing.js" "$WORK/ts/tracing.js"
cd "$WORK/ts"
npm install --no-audit --no-fund --loglevel=error
cp -R "$WORK/ts" "$WORK/ts-before"
TOR=src/orders.ts
enrich span --root . --file $TOR --function POST --span-name orders.post --tracer-name enrich-ts-orders >/dev/null
enrich span --root . --file $TOR --function OrdersService.checkout --span-name orders.checkout --tracer-name enrich-ts-orders >/dev/null
enrich span --root . --file $TOR --function loadLines --span-name orders.loadLines --tracer-name enrich-ts-orders >/dev/null
metric --root . --file $TOR --function OrdersService.checkout --at "$(ln_of $TOR "return { cartId, lines, status: 'confirmed' };")" --where before \
  --name com.example.checkout.order_placed --meter-name enrich-ts-orders >/dev/null
npm run build --silent && ok "ts: the enriched project builds with its own tsc (strict)" || bad "ts: tsc failed on the enriched project"
(set -a; . "$WORK/stack/otel-local.env"; set +a; export OTEL_SERVICE_NAME=enrich-ts-orders PORT=3901; exec node -r ./tracing.js server.js) \
  > app.log 2>&1 & APP_PID=$!
for _ in $(seq 1 30); do curl -fsS http://localhost:3901/health >/dev/null 2>&1 && break; sleep 1; done
body=$(curl -fsS -X POST -H 'Content-Type: application/json' -d '{"cartId":"c1"}' http://localhost:3901/checkout)
[ "$(printf '%s' "$body" | python3 -c 'import json,sys; d=json.load(sys.stdin); print(d["status"], d["totalCents"])')" = "confirmed 1000" ] \
  && ok "ts: the enriched route handler still returns the same values" || { bad "ts: response changed: $body"; cat app.log; }
code=$(curl -s -o /dev/null -w '%{http_code}' -X POST -H 'Content-Type: application/json' -d '{"cartId":"c2","fail":true}' http://localhost:3901/checkout)
[ "$code" = 500 ] && ok "ts: the route handler still turns a failed checkout into a 500" || bad "ts: expected 500 from the failing checkout, got $code"
ts_ok() { curl -fsS -o /dev/null -X POST -H 'Content-Type: application/json' -d '{"cartId":"c1"}' http://localhost:3901/checkout; }
ts_ok; sleep 7; ts_ok; ts_ok
TS_JOB="storefront/enrich-ts-orders"
panel_ok "ts: the golden counter panel's query returns data" \
  "$(golden_expr com_example_checkout_order_placed_total "$TS_JOB")" "com_example_checkout.*" --positive
out=$(python3 "$SRC/scripts/lgtm_check.py" query --grafana "http://localhost:$GRAFANA_PORT" --wait 30 \
        --expr "sum(com_example_checkout_order_placed_total{job=\"$TS_JOB\"})")
printf '%s' "$out" | grep -q "first value 4$" \
  && ok "ts: the counter counted the 4 successful checkouts and not the failing one" || { bad "ts: expected the counter at 4"; echo "$out"; }
stop
span --service enrich-ts-orders --name orders.loadLines --parent orders.checkout \
  && ok "ts: orders.loadLines (an arrow function) arrived, nested under orders.checkout" || bad "ts: orders.loadLines missing or not under orders.checkout"
span --service enrich-ts-orders --name orders.checkout --parent orders.post \
  && ok "ts: orders.checkout (a class method) arrived, nested under orders.post" || bad "ts: orders.checkout missing or not under orders.post"
out=$(span --service enrich-ts-orders --name orders.post) && ! printf '%s' "$out" | grep -q "a root span" \
  && ok "ts: orders.post (the route handler) arrived, inside the request's trace" || { bad "ts: orders.post missing or a root span"; echo "$out"; }
span --service enrich-ts-orders --name orders.checkout --status error >/dev/null \
  && ok "ts: the failing checkout's span recorded the error" || bad "ts: no orders.checkout span with an error"
enrich remove --root . >/dev/null
rm -rf app.log dist
diff -r "$WORK/ts-before" "$WORK/ts" >/dev/null \
  && ok "ts: enrich.py remove restored every file byte for byte" || { bad "ts: files differ after removal"; diff -r "$WORK/ts-before" "$WORK/ts" | head; }

# ---------------------------------------------------------------- Python
mkdir -p "$WORK/py"
cp -R "$SRC/fixtures/python-greenfield/." "$WORK/py/"
cp "$SRC/tests/snapshots/instrument/python/tracing.py" "$SRC/tests/snapshots/instrument/python/requirements.txt" "$WORK/py/"
cd "$WORK/py"
printf 'import tracing\nfrom app import app\ntracing.instrument_fastapi(app)\n' > main.py
python3 -m venv "$WORK/venv"
"$WORK/venv/bin/pip" install -q --disable-pip-version-check -r requirements.txt
cp app.py "$WORK/app.before.py"
enrich span --root . --file app.py --function reserve_stock --span-name inventory.reserve_stock --tracer-name inventory-api >/dev/null
PRET='return {"reserved": True'
metric --root . --file app.py --function reserve_stock --at "$(ln_of app.py "$PRET")" --where before \
  --name com.example.inventory.reservations --meter-name inventory-api >/dev/null
metric --root . --file app.py --function reserve_stock --at "$(ln_of app.py "$PRET")" --where before \
  --name com.example.inventory.reserved_quantity --value "update.quantity" --meter-name inventory-api >/dev/null
(set -a; . "$WORK/stack/otel-local.env"; set +a; export OTEL_SERVICE_NAME=enrich-inventory; exec "$WORK/venv/bin/uvicorn" main:app --port 8900) \
  > app.log 2>&1 & APP_PID=$!
for _ in $(seq 1 30); do curl -fsS http://localhost:8900/health >/dev/null 2>&1 && break; sleep 1; done
body=$(curl -fsS -X POST -H 'Content-Type: application/json' -d '{"sku":"s1","quantity":2,"warehouse":"w"}' http://localhost:8900/inventory/reserve)
[ "$(printf '%s' "$body" | python3 -c 'import json,sys; print(json.load(sys.stdin)["reserved"])')" = True ] \
  && ok "python: the enriched route handler still answers" || { bad "python: response changed: $body"; cat app.log; }
code=$(curl -s -o /dev/null -w '%{http_code}' -X POST -H 'Content-Type: application/json' -d '{"sku":"s1"}' http://localhost:8900/inventory/reserve)
[ "$code" = 422 ] && ok "python: the handler kept its signature (a bad body is still rejected with 422)" || bad "python: expected 422 for a bad body, got $code"
# Business metrics while the app is still up. The Python bootstrap exports metrics every 30 s, so
# the second burst waits for one export to have gone out.
reserve_ok() { curl -fsS -o /dev/null -X POST -H 'Content-Type: application/json' -d '{"sku":"s1","quantity":2,"warehouse":"w"}' http://localhost:8900/inventory/reserve; }
sleep 32; reserve_ok; reserve_ok
PY_JOB="storefront/enrich-inventory"
panel_ok "python: the counter panel query (the documented shape) returns data" \
  "sum(rate(com_example_inventory_reservations_total{job=\"$PY_JOB\"}[5m]))" "com_example_inventory.*" --positive
panel_ok "python: the histogram panel query (no unit suffix for a {item} unit) returns data" \
  "histogram_quantile(0.50, sum(rate(com_example_inventory_reserved_quantity_bucket{job=\"$PY_JOB\"}[5m])) by (le))" "com_example_inventory.*"
stop    # the bootstrap flushes on SIGTERM (#295), so the span is read back after the stop
out=$(span --service enrich-inventory --name inventory.reserve_stock) && ! printf '%s' "$out" | grep -q "a root span" \
  && ok "python: inventory.reserve_stock arrived, inside the request's trace" || { bad "python: inventory.reserve_stock missing or a root span"; echo "$out"; cat app.log; }
enrich remove --root . >/dev/null
cmp -s app.py "$WORK/app.before.py" \
  && ok "python: enrich.py remove restored app.py byte for byte" || bad "python: app.py differs after removal"

# ---------------------------------------------------------------- Go
mkdir -p "$WORK/go"
cp "$SRC"/tests/enrich/go-app/*.go "$WORK/go/"
cp "$SRC/tests/snapshots/instrument/go/tracing.go" "$SRC/tests/snapshots/instrument/go/go.mod" \
   "$SRC/tests/snapshots/instrument/go/go.sum" "$WORK/go/"
cd "$WORK/go"
cp -R "$WORK/go" "$WORK/go-before"
GOR=orders.go
out=$(enrich span --root . --file $GOR --function HandleCheckout --span-name orders.handle --tracer-name enrich-go-orders)
printf '%s' "$out" | grep -q "^dependency:" && bad "go: a dependency note although the golden go.mod requires go.opentelemetry.io/otel" \
  || ok "go: no dependency note (the golden go.mod already requires go.opentelemetry.io/otel)"
enrich span --root . --file $GOR --function Checkout --span-name orders.checkout --tracer-name enrich-go-orders >/dev/null
enrich span --root . --file $GOR --function loadLines --span-name orders.loadLines --tracer-name enrich-go-orders >/dev/null
enrich span --root . --file $GOR --function Store.Total --span-name orders.total --tracer-name enrich-go-orders >/dev/null
GRET='return map[string]any{"cartId"'
metric --root . --file $GOR --function Checkout --at "$(ln_of $GOR "$GRET")" --where before \
  --name com.example.checkout.order_placed --meter-name enrich-go-orders >/dev/null
metric --root . --file $GOR --function Checkout --at "$(ln_of $GOR "$GRET")" --where before \
  --name com.example.checkout.payment_duration --value "float64(len(lines)) / 1000" --meter-name enrich-go-orders >/dev/null
go build -o "$WORK/go-app" . && ok "go: the enriched app builds against the pinned go.opentelemetry.io/otel" \
  || bad "go: go build failed on the enriched app"
go vet . && ok "go: go vet is clean on the enriched code" || bad "go: go vet reports the enriched code"
(set -a; . "$WORK/stack/otel-local.env"; set +a; export OTEL_SERVICE_NAME=enrich-go-orders PORT=8901; exec "$WORK/go-app") \
  > app.log 2>&1 & APP_PID=$!
for _ in $(seq 1 30); do curl -fsS http://localhost:8901/health >/dev/null 2>&1 && break; sleep 1; done
body=$(curl -fsS "http://localhost:8901/checkout?cart=c1")
[ "$(printf '%s' "$body" | python3 -c 'import json,sys; d=json.load(sys.stdin); print(d["status"], d["totalCents"])')" = "confirmed 900" ] \
  && ok "go: the enriched handler still returns the same values" || { bad "go: response changed: $body"; cat app.log; }
code=$(curl -s -o /dev/null -w '%{http_code}' "http://localhost:8901/checkout?cart=")
[ "$code" = 400 ] && ok "go: a returned error still reaches the caller (HTTP 400)" || bad "go: expected 400 for an empty cart, got $code"
# Business metrics, while the app is still exporting (every 5 s with otel-local.env).
go_ok() { curl -fsS -o /dev/null "http://localhost:8901/checkout?cart=c1"; }
go_ok; go_ok; sleep 7; go_ok; go_ok
GO_JOB="storefront/enrich-go-orders"
panel_ok "go: the golden counter panel's query returns data" \
  "$(golden_expr com_example_checkout_order_placed_total "$GO_JOB")" "com_example_checkout.*" --positive
panel_ok "go: the golden histogram panel's p50 query returns a duration well under a second" \
  "$(golden_expr 'histogram_quantile(0.50, sum(rate(com_example_checkout_payment_duration' "$GO_JOB")" "com_example_checkout.*" --positive --max 0.1
out=$(python3 "$SRC/scripts/lgtm_check.py" query --grafana "http://localhost:$GRAFANA_PORT" --wait 30 \
        --expr "sum(com_example_checkout_order_placed_total{job=\"$GO_JOB\"})")
printf '%s' "$out" | grep -q "first value 5$" \
  && ok "go: the counter counted the 5 successful checkouts and not the failing one" || { bad "go: expected the counter at 5"; echo "$out"; }
stop    # SIGTERM: main returns and the bootstrap's deferred shutdown flushes the spans
span --service enrich-go-orders --name orders.loadLines --parent orders.checkout \
  && ok "go: orders.loadLines arrived, nested under orders.checkout" || bad "go: orders.loadLines missing or not under orders.checkout"
span --service enrich-go-orders --name orders.total --parent orders.checkout \
  && ok "go: orders.total (a method) arrived, nested under orders.checkout" || bad "go: orders.total missing or not under orders.checkout"
span --service enrich-go-orders --name orders.checkout --parent orders.handle \
  && ok "go: orders.checkout arrived, nested under the handler's span (r.WithContext)" || bad "go: orders.checkout missing or not under orders.handle"
out=$(span --service enrich-go-orders --name orders.handle) && ! printf '%s' "$out" | grep -q "a root span" \
  && ok "go: orders.handle arrived, inside the request's trace (otelhttp's server span)" || { bad "go: orders.handle missing or a root span"; echo "$out"; cat app.log; }
enrich remove --root . >/dev/null
rm -f app.log
diff -r "$WORK/go-before" "$WORK/go" >/dev/null \
  && ok "go: enrich.py remove restored every file byte for byte" || { bad "go: files differ after removal"; diff -r "$WORK/go-before" "$WORK/go" | head; }

# ---------------------------------------------------------------- Java
# tests/enrich/java-app compiled against the real annotations artifact at the agent's version (and
# the opentelemetry-api version that artifact's POM names), run under the pinned Java agent, which
# makes the @WithSpan spans and exports the metrics. Nothing of the agent's version is written here:
# it is read from the generator, as tests/e2e/log-trace-ids.sh does, and enrich.py's own pins (the
# versions its dependency note names) must agree with it and with the agent's POM.
mkdir -p "$WORK/java"
cp -R "$SRC/tests/enrich/java-app/." "$WORK/java/"
cd "$WORK/java"
cp -R "$WORK/java" "$WORK/java-before"
JAVA_AGENT_VERSION=$(sed -n 's/^OTEL_JAVA_AGENT_VERSION = //p' "$SRC/agents/instrumentation-gen.md")
MVN=https://repo1.maven.org/maven2
ANN="$MVN/io/opentelemetry/instrumentation/opentelemetry-instrumentation-annotations/$JAVA_AGENT_VERSION/opentelemetry-instrumentation-annotations-$JAVA_AGENT_VERSION"
mkdir -p "$WORK/jlib"
curl -fsSLo "$WORK/jlib/agent.jar" \
  "https://github.com/open-telemetry/opentelemetry-java-instrumentation/releases/download/v${JAVA_AGENT_VERSION}/opentelemetry-javaagent.jar"
curl -fsSLo "$WORK/jlib/annotations.jar" "$ANN.jar"
API_VERSION=$(curl -fsSL "$ANN.pom" | python3 -c '
import re, sys
pom = sys.stdin.read()
m = re.search(r"<artifactId>opentelemetry-api</artifactId>\s*<version>([^<]+)</version>", pom)
print(m.group(1) if m else "")')
[ -n "$API_VERSION" ] || bad "java: the annotations POM names no opentelemetry-api version"
pins="$(sed -n 's/^JAVA_AGENT_VERSION = "\(.*\)"$/\1/p' "$SRC/scripts/enrich.py") $(sed -n 's/^JAVA_API_VERSION = "\(.*\)"$/\1/p' "$SRC/scripts/enrich.py")"
[ "$pins" = "$JAVA_AGENT_VERSION $API_VERSION" ] \
  && ok "java: enrich.py's dependency note names agent $JAVA_AGENT_VERSION and opentelemetry-api $API_VERSION, the generator's agent and its API" \
  || bad "java: enrich.py pins agent/API '$pins', but the generator's agent is $JAVA_AGENT_VERSION and its POM names API $API_VERSION"
curl -fsSLo "$WORK/jlib/api.jar" "$MVN/io/opentelemetry/opentelemetry-api/$API_VERSION/opentelemetry-api-$API_VERSION.jar"
# The API's one dependency, which Maven and Gradle bring in with it: GlobalOpenTelemetry needs it.
curl -fsSLo "$WORK/jlib/context.jar" "$MVN/io/opentelemetry/opentelemetry-context/$API_VERSION/opentelemetry-context-$API_VERSION.jar"
JCP="$WORK/jlib/annotations.jar:$WORK/jlib/api.jar:$WORK/jlib/context.jar"
JO=shop/Orders.java
enrich span --root . --file $JO --function checkout --span-name orders.checkout --tracer-name enrich-java-orders >/dev/null
enrich span --root . --file $JO --function loadLines --span-name orders.loadLines --tracer-name enrich-java-orders >/dev/null
enrich span --root . --file $JO --function Pricing.total --span-name orders.total --tracer-name enrich-java-orders >/dev/null
JRET='return Map.of("cartId"'
metric --root . --file $JO --function checkout --at "$(ln_of $JO "$JRET")" --where before \
  --name com.example.checkout.order_placed --meter-name enrich-java-orders >/dev/null
metric --root . --file $JO --function checkout --at "$(ln_of $JO "$JRET")" --where before \
  --name com.example.checkout.payment_duration --value "lines.size() / 1000.0" --meter-name enrich-java-orders >/dev/null
metric --root . --file $JO --function Pricing.total --at "$(ln_of $JO "return sum;")" --where before \
  --name com.example.checkout.cart_lines --value "lines.size()" --meter-name enrich-java-orders >/dev/null
javac -Werror -Xlint:all -d "$WORK/jout" -cp "$JCP" shop/*.java \
  && ok "java: the enriched app compiles against opentelemetry-instrumentation-annotations $JAVA_AGENT_VERSION and opentelemetry-api $API_VERSION, warning-free" \
  || bad "java: javac failed (or warned) on the enriched app"
# The golden agent config first (its resource attributes put the job under storefront/, as the
# dashboards expect), then the local stack's endpoint and export interval.
(set -a; . "$WORK/stack/otel-local.env"; . "$SRC/tests/snapshots/instrument/java/otel-java.env"; . "$WORK/stack/otel-local.env"
 set +a; export OTEL_SERVICE_NAME=enrich-java-orders PORT=8902
 exec java -javaagent:"$WORK/jlib/agent.jar" -cp "$WORK/jout:$JCP" shop.App) > app.log 2>&1 & APP_PID=$!
for _ in $(seq 1 60); do curl -fsS http://localhost:8902/health >/dev/null 2>&1 && break; sleep 1; done
body=$(curl -fsS "http://localhost:8902/checkout?cart=c1")
[ "$body" = '{"status":"confirmed","totalCents":900}' ] \
  && ok "java: the enriched method still returns the same values" || { bad "java: response changed: $body"; tail -40 app.log; }
code=$(curl -s -o /dev/null -w '%{http_code}' "http://localhost:8902/checkout?cart=")
[ "$code" = 400 ] && ok "java: a thrown exception still reaches the caller (HTTP 400)" || bad "java: expected 400 for an empty cart, got $code"
# Business metrics, while the app is still exporting (every 5 s with otel-local.env).
java_ok() { curl -fsS -o /dev/null "http://localhost:8902/checkout?cart=c1"; }
java_ok; java_ok; sleep 7; java_ok; java_ok
JAVA_JOB="storefront/enrich-java-orders"
panel_ok "java: the golden counter panel's query returns data" \
  "$(golden_expr com_example_checkout_order_placed_total "$JAVA_JOB")" "com_example_checkout.*" --positive
panel_ok "java: the golden histogram panel's p50 query returns a duration well under a second" \
  "$(golden_expr 'histogram_quantile(0.50, sum(rate(com_example_checkout_payment_duration' "$JAVA_JOB")" "com_example_checkout.*" --positive --max 0.1
out=$(python3 "$SRC/scripts/lgtm_check.py" query --grafana "http://localhost:$GRAFANA_PORT" --wait 30 \
        --expr "sum(com_example_checkout_order_placed_total{job=\"$JAVA_JOB\"})")
printf '%s' "$out" | grep -q "first value 5$" \
  && ok "java: the counter counted the 5 successful checkouts and not the failing one" || { bad "java: expected the counter at 5"; echo "$out"; }
out=$(python3 "$SRC/scripts/lgtm_check.py" query --grafana "http://localhost:$GRAFANA_PORT" --wait 30 \
        --expr "max(com_example_checkout_cart_lines{job=\"$JAVA_JOB\"})")
printf '%s' "$out" | grep -q "first value 2$" \
  && ok "java: the gauge (from a nested class's method) holds the last value set, 2" || { bad "java: expected the gauge at 2"; echo "$out"; }
stop    # the agent flushes from its JVM shutdown hook on SIGTERM
span --service enrich-java-orders --name orders.loadLines --parent orders.checkout \
  && ok "java: orders.loadLines arrived, nested under orders.checkout" || bad "java: orders.loadLines missing or not under orders.checkout"
span --service enrich-java-orders --name orders.total --parent orders.checkout \
  && ok "java: orders.total (a nested class's method) arrived, nested under orders.checkout" || bad "java: orders.total missing or not under orders.checkout"
span --service enrich-java-orders --name orders.checkout --parent "GET /checkout" \
  && ok "java: orders.checkout arrived, inside the request's trace (the agent's server span)" || { bad "java: orders.checkout missing or not under GET /checkout"; tail -40 app.log; }
span --service enrich-java-orders --name orders.loadLines --status error \
  && ok "java: the thrown exception is recorded on the span (error status)" || bad "java: no orders.loadLines span with an error"
enrich remove --root . >/dev/null
rm -f app.log
diff -r "$WORK/java-before" "$WORK/java" >/dev/null \
  && ok "java: enrich.py remove restored every file byte for byte" || { bad "java: files differ after removal"; diff -r "$WORK/java-before" "$WORK/java" | head; }

[ "$failed" -eq 0 ] && echo "ENRICH E2E PASS: every added span and metric reached the local stack, and removal restored the code"
exit "$failed"
