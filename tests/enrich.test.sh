#!/usr/bin/env bash
# tests/enrich.test.sh: tests of scripts/enrich.py, which makes /otel-enrich's edits to
# hand-written code. Real files in a temp project. The enriched code is then RUN against a stub
# OpenTelemetry API that records what it does, so "the function still behaves the same" is
# observed, not assumed. No SDK. Needs node (for `node --check` and the Node runs), and npm with
# network for the TypeScript cases only (typescript and @opentelemetry/api, at the end).
set -uo pipefail
cd "$(dirname "$0")/.."
ROOT=$PWD
pass=0; fail=0
check() { if eval "$2"; then echo "PASS: $1"; pass=$((pass+1)); else echo "FAIL: $1"; fail=$((fail+1)); fi; }
enrich() { python3 "$ROOT/scripts/enrich.py" "$@"; }
TMPD=$(mktemp -d); trap 'rm -rf "$TMPD"' EXIT
N="$TMPD/node"; P="$TMPD/py"
fresh() { rm -rf "$N"; mkdir -p "$N"; cp -R tests/enrich/node-app/. "$N/"; }
snap() { (cd "$1" && find . -type f -not -path "./node_modules/*" -exec shasum {} + | sort) > "$TMPD/snap"; }
same() { (cd "$1" && find . -type f -not -path "./node_modules/*" -exec shasum {} + | sort) | cmp -s - "$TMPD/snap"; }
# refused <name> <dir> <expected words> <enrich args...>: exit 2, one REFUSED line with those
# words, and nothing written.
refused() {
  local name="$1" dir="$2" words="$3" msg rc; shift 3
  snap "$dir"
  msg=$(enrich "$@" 2>&1); rc=$?
  check "$name" '[ "$rc" -eq 2 ] && echo "$msg" | grep -q "^REFUSED: " && echo "$msg" | grep -qi -- "$words" && same "$dir"'
}
# insert_only <original> <edited>: the edit only ADDED lines (the original is what is left when
# the added lines go).
insert_only() {
  python3 - "$1" "$2" <<'PY'
import difflib, sys
a = open(sys.argv[1], newline="").read().splitlines(keepends=True)
b = open(sys.argv[2], newline="").read().splitlines(keepends=True)
ops = [t for t in difflib.SequenceMatcher(None, a, b, autojunk=False).get_opcodes() if t[0] != "equal"]
sys.exit(0 if ops and all(t[0] == "insert" for t in ops) else 1)
PY
}
SPAN=(--span-name orders.checkout --tracer-name enrich-orders)

# ================================================================== Node.js
fresh; snap "$N"
out=$(enrich span --root "$N" --file lib/orders.js --function checkout "${SPAN[@]}" --dry-run); rc=$?
check "node: --dry-run prints the diff, exits 1, writes nothing" \
  '[ "$rc" -eq 1 ] && echo "$out" | grep -q "^+.*startActiveSpan(.orders.checkout." && same "$N"'
check "node: the dry run names the missing direct dependency" \
  'echo "$out" | grep -q "^dependency: add \"@opentelemetry/api\" to dependencies in package.json"'
out=$(enrich span --root "$N" --file lib/orders.js --function checkout "${SPAN[@]}"); rc=$?
check "node: span applies (exit 0) and prints the same diff" '[ "$rc" -eq 0 ] && echo "$out" | grep -q "^OK: added span"'
check "node: the edit is insert-only (no original line changed or moved)" \
  'insert_only tests/enrich/node-app/lib/orders.js "$N/lib/orders.js"'
check "node: both blocks and the tracer block carry begin and end markers" \
  '[ "$(grep -c "otel-as-code: enrich begin orders-checkout" "$N/lib/orders.js")" = 2 ] && [ "$(grep -c "otel-as-code: enrich end orders-checkout" "$N/lib/orders.js")" = 2 ] && [ "$(grep -c "enrich begin otel-tracer" "$N/lib/orders.js")" = 1 ]'
check "node: the tracer goes after the 'use strict' directive, not before it" \
  '[ "$(head -1 "$N/lib/orders.js")" = "'"'"'use strict'"'"';" ] && sed -n 2p "$N/lib/orders.js" | grep -q "enrich begin otel-tracer"'
check "node: a CommonJS file gets require(), not import" 'grep -q "require(.@opentelemetry/api.)" "$N/lib/orders.js"'
enrich span --root "$N" --file lib/orders.js --function loadLines --span-name orders.loadLines --tracer-name enrich-orders >/dev/null
check "node: a second enrichment in the file reuses the tracer block" '[ "$(grep -c "enrich begin otel-tracer" "$N/lib/orders.js")" = 1 ]'
out=$(enrich span --root "$N" --file lib/orders.js --function describe --span-name orders.describe --tracer-name enrich-orders)
check "node: a non-async function gets a sync wrapper and the promise note" \
  'echo "$out" | grep -q "^note: .describe. is not async" && grep -q "startActiveSpan(.orders.describe., (otelSpan) =>" "$N/lib/orders.js"'
out=$(enrich span --root "$N" --file lib/pricing.js --function Pricing.total --span-name pricing.total --tracer-name enrich-orders)
check "node: Class.method picks the method, not the function of the same name" \
  'sed -n "/^  total(lines) {/,/^  }/p" "$N/lib/pricing.js" | grep -q "pricing.total" && ! sed -n "/^function total/,/^}/p" "$N/lib/pricing.js" | grep -q "otel"'
check "node: list shows every enrichment with its file and line" \
  '[ "$(enrich list --root "$N" | grep -c "orders-checkout\|orders-loadlines\|orders-describe\|pricing-total")" = 4 ]'

# The enriched code, run against a stub API.
mkdir -p "$N/node_modules/@opentelemetry/api"
cat > "$N/node_modules/@opentelemetry/api/index.js" <<'JS'
const spans = [];
const stack = [];
module.exports = {
  SpanStatusCode: { ERROR: 2 },
  trace: { getTracer: (scope) => ({ startActiveSpan: (name, fn) => {
    const s = { scope, name, parent: stack.length ? stack[stack.length - 1].name : null, status: null,
      ended: false, errors: 0, setStatus(x) { this.status = x.code; }, recordException() { this.errors++; },
      end() { this.ended = true; } };
    spans.push(s); stack.push(s);
    let r;
    try { r = fn(s); } finally { stack.pop(); }
    return r; } }) },
  _spans: spans,
};
JS
run=$(cd "$N" && node -e "
const orders = require('./lib/orders'); const { Pricing } = require('./lib/pricing'); const api = require('@opentelemetry/api');
(async () => {
  const ok = await orders.checkout('c1', false);
  let msg = null; try { await orders.checkout('c2', true); } catch (e) { msg = e.message; }
  const label = orders.describe(ok); const total = new Pricing(10).total(ok.lines);
  const s = api._spans;
  console.log(JSON.stringify({ status: ok.status, lines: ok.lines.length, msg, label, total,
    names: s.map((x) => x.name), ended: s.every((x) => x.ended), scope: [...new Set(s.map((x) => x.scope))],
    errors: s.filter((x) => x.status === 2 && x.errors === 1).map((x) => x.name) }));
})();" 2>&1)
check "node: enriched functions return what they returned before" \
  'echo "$run" | grep -q "\"status\":\"confirmed\",\"lines\":2" && echo "$run" | grep -q "\"label\":\"c1: sku-1x1, sku-2x2\",\"total\":900"'
check "node: a thrown error reaches the caller unchanged and is recorded on its span" \
  'echo "$run" | grep -q "\"msg\":\"cart c2 could not be charged\"" && echo "$run" | grep -q "\"errors\":\[\"orders.checkout\"\]"'
check "node: every span ends (async, sync, method, and the failing one), under the tracer name" \
  'echo "$run" | grep -q "\"ended\":true,\"scope\":\[\"enrich-orders\"\]" && echo "$run" | grep -q "\"names\":\[\"orders.checkout\",\"orders.loadLines\",\"orders.checkout\",\"orders.loadLines\",\"orders.describe\",\"pricing.total\"\]"'
rm -rf "$N/node_modules"

# semconv-lint, strict: the enriched files must not trip a severe rule.
lint_ok() {
  python3 -c "import json,sys; print(json.dumps({'tool_name':'Write','tool_input':{'file_path':sys.argv[1],'content':open(sys.argv[1]).read()}}))" "$1" \
    | OTEL_STRICT=1 bash hooks/semconv-lint.sh >/dev/null 2>&1
}
check "node: the enriched files pass semconv-lint in strict mode" 'lint_ok "$N/lib/orders.js" && lint_ok "$N/lib/pricing.js"'

# --- removal ---
snap "$N"
out=$(enrich remove --root "$N" --dry-run); rc=$?
check "node: remove --dry-run lists what would go, exits 1, writes nothing" \
  '[ "$rc" -eq 1 ] && echo "$out" | grep -q "would remove: .*orders-checkout.* from lib/orders.js" && same "$N"'
enrich remove --root "$N" --id orders-describe >/dev/null
check "node: remove --id takes one enrichment and leaves the others and the tracer" \
  '! grep -q "orders-describe" "$N/lib/orders.js" && grep -q "orders-checkout" "$N/lib/orders.js" && grep -q "enrich begin otel-tracer" "$N/lib/orders.js"'
refused "node: remove --id with an unknown id is refused" "$N" "no enrichment with id nope" remove --root "$N" --id nope
printf '\n// a later edit by the user\n' >> "$N/lib/orders.js"
check "node: remove takes everything that is left" 'enrich remove --root "$N" | grep -q "^OK: removed 3 enrichment(s) from 2 file(s)"'
check "node: the user's own later edit survives, and the rest is byte for byte the original" \
  'tail -1 "$N/lib/orders.js" | grep -q "a later edit by the user" && head -n "$(wc -l < tests/enrich/node-app/lib/orders.js)" "$N/lib/orders.js" | cmp -s - tests/enrich/node-app/lib/orders.js && cmp -s "$N/lib/pricing.js" tests/enrich/node-app/lib/pricing.js'
check "node: remove with nothing left is a no-op (exit 0)" 'enrich remove --root "$N" | grep -q "nothing to remove"'

# A symlink in the tree that points outside the project is never read for removal or written.
fresh; mkdir -p "$TMPD/outside"
printf '// otel-as-code: enrich begin x-y\nconst planted = 1;\n// otel-as-code: enrich end x-y\n' > "$TMPD/outside/victim.js"
cp "$TMPD/outside/victim.js" "$TMPD/victim.orig.js"
ln -s "$TMPD/outside/victim.js" "$N/lib/link.js"
check "node: remove and list ignore a symlink that points outside the project" \
  'enrich remove --root "$N" | grep -q "nothing to remove" && enrich list --root "$N" | grep -q "no enrichment found" && cmp -s "$TMPD/outside/victim.js" "$TMPD/victim.orig.js"'
refused "node: span on a symlink that points outside the project is refused" "$N" "outside the project root" span --root "$N" --file lib/link.js --function f --span-name a.b --tracer-name t
rm "$N/lib/link.js"

# --- removal refusals ---
fresh; enrich span --root "$N" --file lib/orders.js --function checkout "${SPAN[@]}" >/dev/null
python3 - "$N/lib/orders.js" <<'PY'
import sys
p = sys.argv[1]; s = open(p).read()
s = s.replace("  const lines = await loadLines(cartId);\n", "  const lines = await loadLines(cartId);\n  otelSpan.setAttribute('cart.lines', lines.length);\n")
open(p, "w").write(s)
PY
refused "node: removal is refused while the user's own line still uses otelSpan" "$N" "still uses .otelSpan." remove --root "$N"
fresh; enrich span --root "$N" --file lib/orders.js --function checkout "${SPAN[@]}" >/dev/null
python3 - "$N/lib/orders.js" <<'PY'
import sys
p = sys.argv[1]; lines = open(p).read().splitlines(keepends=True)
i = max(n for n, l in enumerate(lines) if "enrich end orders-checkout" in l)
del lines[i]
open(p, "w").writelines(lines)
PY
refused "node: a begin marker without its end is refused, for remove" "$N" "no matching end" remove --root "$N"
refused "node: ... and for a new span in that file" "$N" "no matching end" span --root "$N" --file lib/orders.js --function loadLines --span-name x.y --tracer-name t

# --- span refusals: each writes nothing ---
fresh
refused "node: a generator is refused" "$N" "generator" span --root "$N" --file lib/orders.js --function batches --span-name a.b --tracer-name t
refused "node: an expression-bodied arrow function is refused" "$N" "expression body" span --root "$N" --file lib/orders.js --function subtotal --span-name a.b --tracer-name t
refused "node: a one-line function is refused (an insert-only edit can't split a line)" "$N" "same line" span --root "$N" --file lib/orders.js --function oneLine --span-name a.b --tracer-name t
refused "node: an unknown function is refused" "$N" "no function named" span --root "$N" --file lib/orders.js --function nope --span-name a.b --tracer-name t
refused "node: an ambiguous name is refused and lists the lines" "$N" "defined 2 times.*lines 6, 16" span --root "$N" --file lib/pricing.js --function total --span-name a.b --tracer-name t
refused "node: a constructor is refused" "$N" "constructor" span --root "$N" --file lib/pricing.js --function Pricing.constructor --span-name a.b --tracer-name t
refused "node: a name that only appears in a regex or a string is not a function" "$N" "no function named" span --root "$N" --file lib/orders.js --function not --span-name a.b --tracer-name t
refused "node: a span name that could break out of the string is refused" "$N" "span name" span --root "$N" --file lib/orders.js --function checkout --span-name "x'); evil(" --tracer-name t
refused "node: a file outside the project root is refused" "$N" "outside the project root" span --root "$N" --file ../escape.js --function f --span-name a.b --tracer-name t
mkdir -p "$N/node_modules/dep"; cp "$N/lib/orders.js" "$N/node_modules/dep/index.js"
refused "node: a dependency under node_modules is refused" "$N" "node_modules" span --root "$N" --file node_modules/dep/index.js --function checkout --span-name a.b --tracer-name t
rm -rf "$N/node_modules"
cp tests/snapshots/instrument/nodejs/tracing.js "$N/tracing.js"
refused "node: the generated bootstrap is refused" "$N" "otel-as-code generated" span --root "$N" --file tracing.js --function shutdown --span-name a.b --tracer-name t
rm "$N/tracing.js"
printf 'export function F() {\n  return <p>hi</p>;\n}\n' > "$N/lib/x.tsx"
refused "node: JSX (.tsx) is refused as not supported yet" "$N" "JSX (.tsx, .jsx) is not supported yet" span --root "$N" --file lib/x.tsx --function F --span-name a.b --tracer-name t
rm "$N/lib/x.tsx"
printf 'const otelTracer = 1;\nfunction f() {\n  return otelTracer;\n}\nmodule.exports = { f };\n' > "$N/lib/clash.js"
refused "node: a file that already uses one of the added names is refused" "$N" "already uses the name" span --root "$N" --file lib/clash.js --function f --span-name a.b --tracer-name t
rm "$N/lib/clash.js"
printf 'function f() {\n  return (;\n}\n' > "$N/lib/broken.js"
refused "node: a file that does not parse before the edit is refused" "$N" "does not parse before" span --root "$N" --file lib/broken.js --function f --span-name a.b --tracer-name t
rm "$N/lib/broken.js"
enrich span --root "$N" --file lib/orders.js --function checkout "${SPAN[@]}" >/dev/null
refused "node: the same id twice in a file is refused" "$N" "already has an enrichment with id" span --root "$N" --file lib/orders.js --function loadLines "${SPAN[@]}"
refused "node: a function that is already wrapped is refused" "$N" "already has an enrichment block" span --root "$N" --file lib/orders.js --function checkout --span-name orders.again --tracer-name t
enrich remove --root "$N" >/dev/null

# --- --line, ES modules, CRLF ---
check "node: --line picks one of two definitions with the same name" \
  'enrich span --root "$N" --file lib/pricing.js --function total --line 16 --span-name pricing.count --tracer-name t >/dev/null && sed -n "/^function total/,/^}/p" "$N/lib/pricing.js" | grep -q "pricing.count"'
enrich remove --root "$N" >/dev/null
cat > "$N/lib/files.mjs" <<'JS'
#!/usr/bin/env node
/*
 * Header comment.
 */

import fs from 'node:fs';
import {
  join,
} from 'node:path';

export async function load(dir) {
  const text = await fs.promises.readFile(join(dir, 'x'), 'utf8');
  return text.length;
}
JS
enrich span --root "$N" --file lib/files.mjs --function load --span-name files.load --tracer-name t >/dev/null
check "node: an ES module gets import, placed after its header and its last import" \
  'grep -q "^import { trace as otelTrace, SpanStatusCode as OtelStatus } from .@opentelemetry/api.;" "$N/lib/files.mjs" && [ "$(grep -n "enrich begin otel-tracer" "$N/lib/files.mjs" | cut -d: -f1)" = 10 ]'
printf 'function f(a) {\r\n  return a + 1;\r\n}\r\nmodule.exports = { f };\r\n' > "$N/lib/crlf.js"
enrich span --root "$N" --file lib/crlf.js --function f --span-name crlf.f --tracer-name t >/dev/null
check "node: CRLF line endings are kept on every added line" \
  'python3 -c "import sys; t=open(sys.argv[1],\"rb\").read(); sys.exit(0 if t.count(b\"\\n\") == t.count(b\"\\r\\n\") and b\"enrich begin crlf-f\\r\\n\" in t else 1)" "$N/lib/crlf.js"'

# ================================================================== Python
mkdir -p "$P/pkg"
cp fixtures/python-greenfield/app.py "$P/app.py"
cp tests/snapshots/instrument/python/requirements.txt "$P/requirements.txt"
cat > "$P/pkg/svc.py" <<'PYSRC'
"""Service module."""
from __future__ import annotations

import asyncio
import os


async def fetch(sku):
    await asyncio.sleep(0.001)
    return sku.upper()


class Repo:
    @staticmethod
    def load(sku):
        if sku == "bad":
            raise ValueError("no such sku")
        return {"sku": sku}

    def stream(self):
        yield 1


def outer():
    def inner(x):
        return x * 2
    return inner(21)


def twice():
    return 1


def twice():  # noqa: F811
    return 2
PYSRC
cp "$P/app.py" "$TMPD/app.orig.py"; cp "$P/pkg/svc.py" "$TMPD/svc.orig.py"
out=$(enrich span --root "$P" --file app.py --function reserve_stock --span-name inventory.reserve_stock --tracer-name inventory-api); rc=$?
check "python: span applies and the edit is insert-only" '[ "$rc" -eq 0 ] && insert_only "$TMPD/app.orig.py" "$P/app.py"'
check "python: the decorator sits directly above the def, below the route decorator" \
  'python3 -c "
import sys
l = open(sys.argv[1]).read().splitlines()
i = l.index(\"def reserve_stock(update: StockUpdate):\")
assert l[i-1] == \"# otel-as-code: enrich end inventory-reserve-stock\", l[i-1]
assert l[i-2] == \"@_otel_tracer.start_as_current_span(\\\"inventory.reserve_stock\\\")\", l[i-2]
assert l[i-4] == \"@app.post(\\\"/inventory/reserve\\\")\", l[i-4]
" "$P/app.py"'
check "python: the tracer goes after the last leading import" \
  '[ "$(grep -n "enrich begin otel-tracer" "$P/app.py" | cut -d: -f1)" = 5 ]'
check "python: no dependency note when the SDK is already a declared dependency" '! echo "$out" | grep -q "^dependency:"'
enrich span --root "$P" --file pkg/svc.py --function fetch --span-name svc.fetch --tracer-name svc >/dev/null
enrich span --root "$P" --file pkg/svc.py --function Repo.load --span-name repo.load --tracer-name svc >/dev/null
enrich span --root "$P" --file pkg/svc.py --function outer.inner --span-name svc.inner --tracer-name svc >/dev/null
check "python: the tracer goes after the docstring, __future__ and the imports" \
  'python3 -c "
import sys
l = open(sys.argv[1]).read().splitlines()
assert l[5] == \"# otel-as-code: enrich begin otel-tracer\", l[5]
assert l[4] == \"import os\"
" "$P/pkg/svc.py"'
check "python: a static method's decorator goes under @staticmethod, at the method's indent" \
  'grep -B4 "    def load(sku):" "$P/pkg/svc.py" | head -2 | tr -d "\n" | grep -q "    @staticmethod    # otel-as-code: enrich begin repo-load"'
refused "python: a generator is refused" "$P" "generator" span --root "$P" --file pkg/svc.py --function Repo.stream --span-name a.b --tracer-name t
refused "python: an ambiguous name is refused and lists the lines" "$P" "defined 2 times" span --root "$P" --file pkg/svc.py --function twice --span-name a.b --tracer-name t
refused "python: an unknown function is refused" "$P" "no function named" span --root "$P" --file pkg/svc.py --function nope --span-name a.b --tracer-name t
refused "python: a function that is already wrapped is refused" "$P" "already has an enrichment block" span --root "$P" --file pkg/svc.py --function fetch --span-name svc.again --tracer-name t
check "python: the enriched files pass semconv-lint in strict mode" 'lint_ok "$P/app.py" && lint_ok "$P/pkg/svc.py"'

# The enriched module, run against a stub opentelemetry package whose decorator records calls.
mkdir -p "$P/opentelemetry"
: > "$P/opentelemetry/__init__.py"
cat > "$P/opentelemetry/trace.py" <<'PYSTUB'
import functools, inspect
SPANS = []
class _Tracer:
    def __init__(self, scope): self.scope = scope
    def start_as_current_span(self, name):
        def deco(fn):
            if inspect.iscoroutinefunction(fn):
                @functools.wraps(fn)
                async def wrapper(*a, **k):
                    rec = {"scope": self.scope, "name": name, "error": False}; SPANS.append(rec)
                    try:
                        return await fn(*a, **k)
                    except Exception:
                        rec["error"] = True; raise
                return wrapper
            @functools.wraps(fn)
            def wrapper(*a, **k):
                rec = {"scope": self.scope, "name": name, "error": False}; SPANS.append(rec)
                try:
                    return fn(*a, **k)
                except Exception:
                    rec["error"] = True; raise
            return wrapper
        return deco
def get_tracer(scope): return _Tracer(scope)
PYSTUB
pyrun=$(cd "$P" && python3 -c "
import asyncio, json
from pkg import svc
from opentelemetry.trace import SPANS
a = asyncio.run(svc.fetch('ab'))
b = svc.Repo.load('x')
try:
    svc.Repo.load('bad'); threw = False
except ValueError as e:
    threw = str(e)
c = svc.outer()
print(json.dumps({'a': a, 'b': b, 'threw': threw, 'c': c, 'names': [s['name'] for s in SPANS],
                  'errors': [s['name'] for s in SPANS if s['error']], 'scope': sorted({s['scope'] for s in SPANS})}))" 2>&1)
check "python: enriched functions return what they returned before (async, static, nested)" \
  'echo "$pyrun" | grep -q "\"a\": \"AB\", \"b\": {\"sku\": \"x\"}, \"threw\": \"no such sku\", \"c\": 42"'
check "python: each call made its span, and the failing one is the one marked as an error" \
  'echo "$pyrun" | grep -q "\"names\": \[\"svc.fetch\", \"repo.load\", \"repo.load\", \"svc.inner\"\], \"errors\": \[\"repo.load\"\], \"scope\": \[\"svc\"\]"'
rm -rf "$P/opentelemetry" "$P/pkg/__pycache__"

check "python: remove restores both files byte for byte" \
  'enrich remove --root "$P" | grep -q "^OK: removed 4 enrichment(s) from 2 file(s)" && cmp -s "$P/app.py" "$TMPD/app.orig.py" && cmp -s "$P/pkg/svc.py" "$TMPD/svc.orig.py"'
enrich span --root "$P" --file pkg/svc.py --function fetch --span-name svc.fetch --tracer-name svc >/dev/null
python3 - "$P/pkg/svc.py" <<'PY'
import sys
p = sys.argv[1]; s = open(p).read()
open(p, "w").write(s + "\n\nMY_TRACER = _otel_tracer\n")
PY
refused "python: removal is refused while the user's own line still uses _otel_tracer" "$P" "still uses ._otel_tracer." remove --root "$P"
rm -rf "$P/reqless"; mkdir -p "$P/reqless"; printf 'flask\n' > "$P/reqless/requirements.txt"; printf 'def f():\n    return 1\n' > "$P/reqless/m.py"
out=$(enrich span --root "$P" --file reqless/m.py --function f --span-name m.f --tracer-name t --dry-run)
check "python: the dependency note appears when no OpenTelemetry package is declared" \
  'echo "$out" | grep -q "^dependency: add \"opentelemetry-api\" to reqless/requirements.txt"'

# ================================================================== business metrics
# `enrich.py metric` emits a business metric the user confirmed (tests/enrich/context.json).
CTX="$ROOT/tests/enrich/context.json"
metric() { enrich metric --context "$CTX" "$@"; }
ln_of() { grep -n -F -- "$2" "$1" | head -1 | cut -d: -f1; }   # line number of the first line with this text
OJS=lib/orders.js
M_PLACED=(--name com.example.checkout.order_placed --meter-name enrich-orders)
M_DUR=(--name com.example.checkout.payment_duration --meter-name enrich-orders)
RET="return { cartId, lines, status: 'confirmed' };"

# ---- Node.js
fresh; snap "$N"
out=$(metric --root "$N" --file $OJS --function checkout --at "$(ln_of "$N/$OJS" "$RET")" --where before "${M_PLACED[@]}" --dry-run); rc=$?
check "metric node: --dry-run prints the diff, exits 1, writes nothing" \
  '[ "$rc" -eq 1 ] && echo "$out" | grep -q "^+  otelOrderPlaced.add(1);" && same "$N"'
metric --root "$N" --file $OJS --function checkout --at "$(ln_of "$N/$OJS" "$RET")" --where before "${M_PLACED[@]}" >/dev/null; rc=$?
check "metric node: a counter applies, insert-only" '[ "$rc" -eq 0 ] && insert_only tests/enrich/node-app/lib/orders.js "$N/$OJS"'
check "metric node: kind and unit come from the cache (counter, {order})" \
  'grep -q "^const otelOrderPlaced = otelMeter.createCounter(.com.example.checkout.order_placed., { unit: .{order}. });$" "$N/$OJS"'
check "metric node: the meter block and the instrument sit after the directive, the call site before the return" \
  'sed -n 2p "$N/$OJS" | grep -q "enrich begin otel-meter" && grep -B2 -F "$RET" "$N/$OJS" | head -1 | grep -q "otelOrderPlaced.add(1);"'
metric --root "$N" --file $OJS --function checkout --at "$(ln_of "$N/$OJS" "$RET")" --where before "${M_DUR[@]}" --value "(Date.now() - startedAt) / 1000" >/dev/null
check "metric node: a histogram records the given expression, and reuses the meter block" \
  'grep -q "^  otelPaymentDuration.record((Date.now() - startedAt) / 1000);$" "$N/$OJS" && [ "$(grep -c "enrich begin otel-meter" "$N/$OJS")" = 1 ] && grep -q "createHistogram(.com.example.checkout.payment_duration., { unit: .s., advice: { explicitBucketBoundaries: \[0.005, 0.01, .*, 10\] } });$" "$N/$OJS"'
metric --root "$N" --file $OJS --function checkout --at "$(ln_of "$N/$OJS" "const lines = await loadLines")" --where after --name com.example.checkout.cart_lines --meter-name enrich-orders --value "lines.length" >/dev/null
check "metric node: a gauge with no unit in the cache gets no unit, placed after the named line" \
  'grep -q "^const otelCartLines = otelMeter.createGauge(.com.example.checkout.cart_lines.);$" "$N/$OJS" && grep -A2 "const lines = await loadLines" "$N/$OJS" | tail -1 | grep -q "otelCartLines.record(lines.length);"'
enrich span --root "$N" --file $OJS --function checkout "${SPAN[@]}" >/dev/null
check "metric node: a span can wrap a function that already emits metrics" \
  '[ "$(enrich list --root "$N" | grep -c "metric-com-example-checkout\|orders-checkout")" = 4 ]'
check "metric node: the enriched file passes semconv-lint in strict mode" 'lint_ok "$N/$OJS"'

mkdir -p "$N/node_modules/@opentelemetry/api"
cat > "$N/node_modules/@opentelemetry/api/index.js" <<'JS'
const spans = []; const points = [];
const inst = (kind) => (name, opts) => {
  const rec = (v) => points.push({ kind, name, unit: (opts || {}).unit || null, v });
  return { add: rec, record: rec };
};
module.exports = {
  SpanStatusCode: { ERROR: 2 },
  trace: { getTracer: () => ({ startActiveSpan: (name, fn) => {
    const s = { name, setStatus() {}, recordException() {}, end() {} }; spans.push(s); return fn(s); } }) },
  metrics: { getMeter: (scope) => ({ scope, createCounter: inst('counter'), createHistogram: inst('histogram'), createGauge: inst('gauge') }) },
  _points: points,
};
JS
run=$(cd "$N" && node -e "
const orders = require('./lib/orders'); const api = require('@opentelemetry/api');
(async () => {
  const a = await orders.checkout('c1', false); await orders.checkout('c2', false);
  let threw = false; try { await orders.checkout('c3', true); } catch (e) { threw = true; }
  const p = api._points; const of = (n) => p.filter((x) => x.name.endsWith(n));
  console.log(JSON.stringify({ status: a.status, threw, placed: of('order_placed').map((x) => x.v),
    unit: of('order_placed')[0].unit, dur: of('payment_duration').length,
    durOk: of('payment_duration').every((x) => typeof x.v === 'number' && x.v >= 0 && x.v < 5),
    lines: of('cart_lines').map((x) => x.v) }));
})();" 2>&1)
check "metric node: the counter adds 1 per successful checkout and nothing for the failing one" \
  'echo "$run" | grep -q "\"status\":\"confirmed\",\"threw\":true,\"placed\":\[1,1\],\"unit\":\"{order}\""'
check "metric node: the histogram records a duration in seconds for each success; the gauge records on all three" \
  'echo "$run" | grep -q "\"dur\":2,\"durOk\":true,\"lines\":\[2,2,2\]"'
rm -rf "$N/node_modules"

enrich remove --root "$N" --id metric-com-example-checkout-cart-lines >/dev/null
check "metric node: remove --id takes one metric (instrument and call site), keeps the meter and the rest" \
  '! grep -q "CartLines" "$N/$OJS" && grep -q "enrich begin otel-meter" "$N/$OJS" && grep -q "otelOrderPlaced.add(1);" "$N/$OJS"'
enrich remove --root "$N" --id metric-com-example-checkout-order-placed --id metric-com-example-checkout-payment-duration >/dev/null
check "metric node: the meter block goes with the last metric; the span and its tracer stay" \
  '! grep -q "otelMeter\|otel-meter" "$N/$OJS" && grep -q "enrich begin otel-tracer" "$N/$OJS" && grep -q "orders.checkout" "$N/$OJS"'
enrich remove --root "$N" >/dev/null
check "metric node: after removing everything the file is byte for byte the original" 'cmp -s "$N/$OJS" tests/enrich/node-app/lib/orders.js'

fresh
metric --root "$N" --file $OJS --function checkout --at "$(ln_of "$N/$OJS" "$RET")" --where before "${M_PLACED[@]}" >/dev/null
printf '\nconst again = () => otelOrderPlaced.add(1);\n' >> "$N/$OJS"
refused "metric node: removal is refused while the user's own line still uses the instrument" "$N" "still uses .otelOrderPlaced." remove --root "$N"
fresh
metric --root "$N" --file $OJS --function checkout --at "$(ln_of "$N/$OJS" "$RET")" --where before "${M_PLACED[@]}" >/dev/null
refused "metric node: the same metric twice in a file is refused" "$N" "already emits" metric --context "$CTX" --root "$N" --file $OJS --function checkout --at 9 --where before "${M_PLACED[@]}"
refused "metric node: a line inside an existing enrichment block is refused" "$N" "inside an existing enrichment block" metric --context "$CTX" --root "$N" --file $OJS --function checkout --at "$(ln_of "$N/$OJS" "otelOrderPlaced.add(1);")" --where before "${M_DUR[@]}" --value 1

# The other order: a function that already has a span wrap takes a metric too.
fresh
enrich span --root "$N" --file $OJS --function checkout "${SPAN[@]}" >/dev/null
check "metric node: a metric can be added inside a function that already has a span wrap" \
  'metric --root "$N" --file $OJS --function checkout --at "$(ln_of "$N/$OJS" "$RET")" --where before "${M_PLACED[@]}" >/dev/null && grep -B2 -F "$RET" "$N/$OJS" | head -1 | grep -q "otelOrderPlaced.add(1);"'
check "metric node: ... and removing everything still restores the original" \
  'enrich remove --root "$N" >/dev/null && cmp -s "$N/$OJS" tests/enrich/node-app/lib/orders.js'

# Only what the user confirmed, and only real metrics.
fresh; AT=$(ln_of "$N/$OJS" "$RET")
refused "metric: a name that is not in the cache is refused" "$N" "not a confirmed business attribute" metric --context "$CTX" --root "$N" --file $OJS --function checkout --at "$AT" --where before --name com.example.checkout.invented --meter-name t
refused "metric: an unconfirmed entry is refused" "$N" "not confirmed" metric --context "$CTX" --root "$N" --file $OJS --function checkout --at "$AT" --where before --name com.example.checkout.refunds --meter-name t
refused "metric: a dimension is refused (not emitted from code)" "$N" "dimension" metric --context "$CTX" --root "$N" --file $OJS --function checkout --at "$AT" --where before --name com.example.checkout.customer_tier --meter-name t
refused "metric: a missing cache is refused" "$N" "can.t read the context cache" metric --root "$N" --file $OJS --function checkout --at "$AT" --where before "${M_PLACED[@]}"
refused "metric: a histogram without --value is refused" "$N" "needs --value" metric --context "$CTX" --root "$N" --file $OJS --function checkout --at "$AT" --where before "${M_DUR[@]}"
refused "metric node: a --value that closes the call and adds another is refused" "$N" "not one JavaScript expression" metric --context "$CTX" --root "$N" --file $OJS --function checkout --at "$AT" --where before "${M_DUR[@]}" --value "1); evil("
refused "metric node: a --value with two statements is refused" "$N" "not one JavaScript expression" metric --context "$CTX" --root "$N" --file $OJS --function checkout --at "$AT" --where before "${M_DUR[@]}" --value "1; evil()"
refused "metric node: a --value that is not valid where it lands is refused by the parse check" "$N" "would not parse" metric --context "$CTX" --root "$N" --file $OJS --function checkout --at "$AT" --where before "${M_DUR[@]}" --value "1 +"

# Where the call site may go.
refused "metric node: a line outside the function is refused" "$N" "not inside the body" metric --context "$CTX" --root "$N" --file $OJS --function checkout --at 3 --where before "${M_PLACED[@]}"
refused "metric node: after a return is refused" "$N" "would never run" metric --context "$CTX" --root "$N" --file $OJS --function checkout --at "$AT" --where after "${M_PLACED[@]}"
refused "metric node: after a throw is refused" "$N" "would never run" metric --context "$CTX" --root "$N" --file $OJS --function checkout --at "$(ln_of "$N/$OJS" "throw new Error")" --where after "${M_PLACED[@]}"
refused "metric node: before a closing brace is refused" "$N" "closes a block" metric --context "$CTX" --root "$N" --file $OJS --function checkout --at "$((AT - 1))" --where before "${M_PLACED[@]}"
refused "metric node: after a line that opens a block is refused" "$N" "opens a block" metric --context "$CTX" --root "$N" --file $OJS --function checkout --at "$(ln_of "$N/$OJS" "if (fail) {")" --where after "${M_PLACED[@]}"
cat > "$N/lib/shapes.js" <<'JS'
function build(a, b) {
  const sum = a
    + b;
  const text = `first line
  second line ${a}
  third line`;
  const out = combine(
    sum,
    text,
  );
  return out;
}
function combine(x, y) {
  return [x, y];
}
module.exports = { build };
JS
SH=(--root "$N" --file lib/shapes.js --function build "${M_PLACED[@]}")
refused "metric node: a continuation line of an expression is refused" "$N" "middle of a statement" metric --context "$CTX" "${SH[@]}" --at 3 --where before
refused "metric node: a line inside a template literal is refused" "$N" "middle of a statement" metric --context "$CTX" "${SH[@]}" --at 5 --where before
refused "metric node: a line inside a call's arguments is refused" "$N" "middle of a statement" metric --context "$CTX" "${SH[@]}" --at 9 --where before
check "metric node: the line after a multi-line statement is accepted" \
  'metric "${SH[@]}" --at 10 --where after >/dev/null && grep -A2 "^  );$" "$N/lib/shapes.js" | tail -1 | grep -q "otelOrderPlaced.add(1);"'

# ---- Python
rm -rf "$P"; mkdir -p "$P"; cp fixtures/python-greenfield/app.py "$P/app.py"; cp "$P/app.py" "$TMPD/app.orig.py"
cp tests/snapshots/instrument/python/requirements.txt "$P/requirements.txt"
PRET='return {"reserved": True'
PY_RES=(--name com.example.inventory.reservations --meter-name inventory-api)
PY_QTY=(--name com.example.inventory.reserved_quantity --meter-name inventory-api)
metric --root "$P" --file app.py --function reserve_stock --at "$(ln_of "$P/app.py" "$PRET")" --where before "${PY_RES[@]}" >/dev/null; rc=$?
check "metric python: a counter applies, insert-only" '[ "$rc" -eq 0 ] && insert_only "$TMPD/app.orig.py" "$P/app.py"'
check "metric python: the instrument follows the meter block after the imports; kind and unit from the cache" \
  'python3 -c "
import sys
l = open(sys.argv[1]).read().splitlines()
i = l.index(\"# otel-as-code: enrich begin otel-meter\")
assert i == 4, i
assert l[i+1:i+3] == [\"from opentelemetry import metrics as _otel_metrics\", \"_otel_meter = _otel_metrics.get_meter(\\\"inventory-api\\\")\"]
assert l[i+5] == \"_otel_reservations = _otel_meter.create_counter(\\\"com.example.inventory.reservations\\\", unit=\\\"{reservation}\\\")\", l[i+5]
" "$P/app.py"'
metric --root "$P" --file app.py --function reserve_stock --at "$(ln_of "$P/app.py" "    )")" --where after "${PY_QTY[@]}" --value "update.quantity" >/dev/null
check "metric python: a histogram goes after a multi-line statement, at the statement's indent" \
  'grep -A2 "^    )$" "$P/app.py" | tail -1 | grep -q "^    _otel_reserved_quantity.record(update.quantity)$"'
enrich span --root "$P" --file app.py --function reserve_stock --span-name inventory.reserve_stock --tracer-name inventory-api >/dev/null
check "metric python: a span added afterwards gets its own tracer block, outside the meter block" \
  'python3 -m py_compile "$P/app.py" && [ "$(grep -c "enrich begin otel-tracer\|enrich begin otel-meter" "$P/app.py")" = 2 ]'
out=$(metric --root "$P" --file app.py --function get_stock --at "$(ln_of "$P/app.py" 'return {"sku": sku')" --where before --name com.example.checkout.payment_duration --meter-name t --value "0.01" --dry-run)
check "metric python: a histogram in seconds gets duration bucket boundaries" \
  'echo "$out" | grep -q "create_histogram(\"com.example.checkout.payment_duration\", unit=\"s\", explicit_bucket_boundaries_advisory=\[0.005, 0.01, .*, 10\])$"'
printf 'def h(n):\n    x = n\n    return x\n' > "$P/h.py"
out=$(metric --root "$P" --file h.py --function h --at 2 --where after "${PY_QTY[@]}" --value "n" --dry-run 2>&1)
check "metric python: a histogram in another unit keeps the default buckets and says so" \
  'echo "$out" | grep -q "^note: no bucket boundaries are set for unit .{item}." && echo "$out" | grep -q "create_histogram(\"com.example.inventory.reserved_quantity\", unit=\"{item}\")$"'
rm -f "$P/h.py"
check "metric python: the enriched file passes semconv-lint in strict mode" 'lint_ok "$P/app.py"'
refused "metric python: after a return is refused" "$P" "would never run" metric --context "$CTX" --root "$P" --file app.py --function reserve_stock --at "$(ln_of "$P/app.py" "$PRET")" --where after --name com.example.checkout.order_placed --meter-name t
refused "metric python: after a raise is refused" "$P" "would never run" metric --context "$CTX" --root "$P" --file app.py --function reserve_stock --at "$(ln_of "$P/app.py" "raise HTTPException")" --where after --name com.example.checkout.order_placed --meter-name t
refused "metric python: a line in the middle of a statement is refused" "$P" "does not start a statement" metric --context "$CTX" --root "$P" --file app.py --function reserve_stock --at "$(ln_of "$P/app.py" "update.sku, update.quantity, update.warehouse,")" --where before --name com.example.checkout.order_placed --meter-name t
refused "metric python: a line outside the function is refused" "$P" "does not start a statement" metric --context "$CTX" --root "$P" --file app.py --function reserve_stock --at 1 --where before --name com.example.checkout.order_placed --meter-name t
refused "metric python: a --value that is not one expression is refused" "$P" "not one Python expression" metric --context "$CTX" --root "$P" --file app.py --function get_stock --at "$(ln_of "$P/app.py" "return {\"sku\": sku")" --where before --name com.example.checkout.payment_duration --meter-name t --value "1); evil("

mkdir -p "$P/opentelemetry"; : > "$P/opentelemetry/__init__.py"
cat > "$P/opentelemetry/metrics.py" <<'PYSTUB'
POINTS = []
class _Inst:
    def __init__(self, kind, name, unit): self.kind, self.name, self.unit = kind, name, unit
    def _rec(self, v): POINTS.append((self.kind, self.name, self.unit, v))
    add = record = set = _rec
class _Meter:
    def create_counter(self, name, unit=None): return _Inst("counter", name, unit)
    def create_histogram(self, name, unit=None): return _Inst("histogram", name, unit)
    def create_gauge(self, name, unit=None): return _Inst("gauge", name, unit)
def get_meter(scope): return _Meter()
PYSTUB
cat > "$P/opentelemetry/trace.py" <<'PYSTUB'
class _Tracer:
    def start_as_current_span(self, name): return lambda fn: fn
def get_tracer(scope): return _Tracer()
PYSTUB
mkdir -p "$P/fastapi" "$P/pydantic"
printf 'class HTTPException(Exception):\n    def __init__(self, status_code=500, detail=""): self.status_code = status_code\nclass FastAPI:\n    def __init__(self, **k): pass\n    def get(self, path): return lambda fn: fn\n    post = get\n' > "$P/fastapi/__init__.py"
printf 'class BaseModel:\n    def __init__(self, **k): self.__dict__.update(k)\n' > "$P/pydantic/__init__.py"
pyrun=$(cd "$P" && python3 -c "
import json, app
from opentelemetry.metrics import POINTS
ok = app.reserve_stock(app.StockUpdate(sku='s', quantity=3, warehouse='w'))
try:
    app.reserve_stock(app.StockUpdate(sku='s', quantity=0, warehouse='w')); threw = False
except app.HTTPException:
    threw = True
print(json.dumps({'reserved': ok['reserved'], 'threw': threw, 'points': POINTS}))" 2>&1)
check "metric python: one successful call records the counter once and the quantity; the rejected one records nothing" \
  'echo "$pyrun" | grep -q "\"reserved\": true, \"threw\": true, \"points\": \[\[\"histogram\", \"com.example.inventory.reserved_quantity\", \"{item}\", 3\], \[\"counter\", \"com.example.inventory.reservations\", \"{reservation}\", 1\]\]"'
rm -rf "$P/opentelemetry" "$P/fastapi" "$P/pydantic" "$P/__pycache__"
enrich remove --root "$P" --id inventory-reserve-stock >/dev/null
check "metric python: removing the span keeps both metrics and the meter, and drops the tracer" \
  'grep -q "_otel_reservations.add(1)" "$P/app.py" && grep -q "enrich begin otel-meter" "$P/app.py" && ! grep -q "otel-tracer" "$P/app.py"'
check "metric python: removing the rest restores the file byte for byte" \
  'enrich remove --root "$P" >/dev/null && cmp -s "$P/app.py" "$TMPD/app.orig.py"'
rm -rf "$P/gauge"; mkdir -p "$P/gauge"; printf 'def f(depth):\n    x = depth\n    return x\n' > "$P/gauge/q.py"
out=$(metric --root "$P" --file gauge/q.py --function f --at 2 --where after --name com.example.checkout.cart_lines --meter-name t --value "depth" --dry-run)
check "metric python: a gauge uses create_gauge and set()" \
  'echo "$out" | grep -q "^+_otel_cart_lines = _otel_meter.create_gauge(\"com.example.checkout.cart_lines\")$" && echo "$out" | grep -q "^+    _otel_cart_lines.set(depth)$"'
check "span: an id in the reserved metric- namespace is refused" \
  'msg=$(enrich span --root "$P" --file gauge/q.py --function f --span-name metric.f --tracer-name t 2>&1); [ $? -eq 2 ] && echo "$msg" | grep -q "reserved"'

# A `^...$` check also accepts a value with a newline on the end, which would then be written
# into a marker line or a string literal. The names are matched whole.
nl_refused() {
  local name="$1" words="$2"; shift 2
  rm -rf "$P/nl"; mkdir -p "$P/nl"; printf 'def f(x):\n    return x\n' > "$P/nl/q.py"
  local msg rc
  msg=$(python3 -c '
import subprocess, sys
script, root, *rest = sys.argv[1:]
args = [a.replace("<NL>", chr(10)) for a in rest]
r = subprocess.run([sys.executable, script, "span", "--root", root, "--file", "q.py", "--function", "f"] + args,
                   capture_output=True, text=True)
print(r.stderr + r.stdout)
sys.exit(r.returncode)' "$ROOT/scripts/enrich.py" "$P/nl" "$@" 2>&1); rc=$?
  check "$name" '[ "$rc" -eq 2 ] && echo "$msg" | grep -q -- "$words" && [ "$(cat "$P/nl/q.py")" = "$(printf "def f(x):\n    return x")" ]'
}
nl_refused "span: an id ending in a newline is refused, not written into a marker" "must be lowercase letters" --span-name q.f --tracer-name t --id "x<NL>"
nl_refused "span: a span name ending in a newline is refused by name, not by the parse check" "span name" --span-name "q.f<NL>" --tracer-name t
nl_refused "span: a tracer name ending in a newline is refused by name" "tracer name" --span-name q.f --tracer-name "t<NL>"
rm -rf "$P/nl"

# ================================================================== TypeScript
# A .ts file is enriched like JavaScript, with TypeScript's annotations stepped over, and is
# syntax-checked by the project's own tsc. tests/enrich/ts-app has the shapes of a NestJS service
# and a Next.js route handler. These cases need typescript (5.x, and 7.x, whose package has no JS
# API, only the tsc command) and @opentelemetry/api (for its types) from npm: the only network
# this test uses.
TSDEPS="$TMPD/tsdeps"; TS7DEPS="$TMPD/ts7deps"; T="$TMPD/ts"; TOR=src/orders.ts
npm install --prefix "$TSDEPS" --no-audit --no-fund --loglevel=error typescript@5.9.3 @opentelemetry/api@1.9.0 >/dev/null 2>&1
npm install --prefix "$TS7DEPS" --no-audit --no-fund --loglevel=error typescript@7.0.2 >/dev/null 2>&1
check "ts: typescript 5 and 7 and @opentelemetry/api installed from npm" \
  '[ -f "$TSDEPS/node_modules/typescript/bin/tsc" ] && [ -f "$TSDEPS/node_modules/@opentelemetry/api/package.json" ] && [ -f "$TS7DEPS/node_modules/typescript/bin/tsc" ]'
tsfresh() { rm -rf "$T"; mkdir -p "$T"; cp -R tests/enrich/ts-app/. "$T/"; ln -s "${1:-$TSDEPS}/node_modules" "$T/node_modules"; }
tsc5() { node "$TSDEPS/node_modules/typescript/bin/tsc" "$@"; }
tspan() { local f="$1"; shift; enrich span --root "$T" --file $TOR --function "$f" --tracer-name enrich-ts "$@"; }

tsfresh; rm "$T/node_modules"
refused "ts: with no typescript in node_modules the file can't be checked, and is refused" "$T" "no .typescript. in a node_modules" span --root "$T" --file $TOR --function parse --span-name a.b --tracer-name t
# A tsc above the project root is not the project's: it is never run, and the file is refused.
ABOVE=$(mktemp -d); mkdir -p "$ABOVE/node_modules/typescript/bin" "$ABOVE/proj"
printf '#!/usr/bin/env node\nrequire("fs").writeFileSync(%s, "ran");\n' "'$ABOVE/ran'" > "$ABOVE/node_modules/typescript/bin/tsc"
cp -R tests/enrich/ts-app/. "$ABOVE/proj/"
refused "ts: a typescript above the project root is not looked for, and the file is refused" "$ABOVE/proj" "inside the project root" span --root "$ABOVE/proj" --file $TOR --function parse --span-name a.b --tracer-name t
check "ts: ... and that tsc never ran" '[ ! -e "$ABOVE/ran" ]'
rm -rf "$ABOVE"
tsfresh; snap "$T"
out=$(tspan checkout --span-name orders.checkout --dry-run); rc=$?
check "ts: --dry-run prints the diff, exits 1, writes nothing; no dependency note (@opentelemetry/api is declared)" \
  '[ "$rc" -eq 1 ] && echo "$out" | grep -q "^+.*startActiveSpan(.orders.checkout." && same "$T" && ! echo "$out" | grep -q "^dependency:"'
out=$(tspan checkout --span-name orders.checkout); rc=$?
check "ts: a class method with modifiers, typed parameters and a return type applies; the interface's signature of the same name is not counted" \
  '[ "$rc" -eq 0 ] && echo "$out" | grep -q "^OK: added span" && insert_only tests/enrich/ts-app/$TOR "$T/$TOR"'
check "ts: the import goes after the leading import type line; the catch casts the unknown error" \
  '[ "$(grep -n "enrich begin otel-tracer" "$T/$TOR" | cut -d: -f1)" = 4 ] && sed -n 5p "$T/$TOR" | grep -q "^import { trace as otelTrace, SpanStatusCode as OtelStatus } from .@opentelemetry/api.;$" && grep -q "otelSpan.recordException(otelErr as Error);" "$T/$TOR"'
check "ts: the span callback carries the method's return type, so its returns keep their contextual type" \
  'grep -q "startActiveSpan(.orders.checkout., async (otelSpan): Promise<Order> => { try {$" "$T/$TOR"'
tspan loadLines --span-name orders.loadLines >/dev/null
check "ts: an arrow function whose return type holds an object type literal (its braces are not the body)" \
  'grep -q "async (otelSpan): Promise<Array<{ sku: string; qty: number; priceCents: number }>> => { try {$" "$T/$TOR"'
tspan total --span-name orders.total >/dev/null
check "ts: a generic function whose type parameter has an object constraint" 'grep -q "startActiveSpan(.orders.total., (otelSpan): number => { try {$" "$T/$TOR"'
refused "ts: --line on an overload signature is refused: a signature has no body" "$T" "no definition of .parse. starts on line" span --root "$T" --file $TOR --function parse --line "$(ln_of "$T/$TOR" "export function parse(x: string): number;")" --span-name a.b --tracer-name t
tspan parse --span-name orders.parse >/dev/null
check "ts: overload signatures are skipped; the one implementation is wrapped" \
  'grep -A2 -F "export function parse(x: string | number): number {" "$T/$TOR" | tail -1 | grep -q "startActiveSpan(.orders.parse."'
out=$(tspan describe --span-name orders.describe)
check "ts: a const typed by its variable (no return type of its own) is wrapped, with the sync note" \
  'echo "$out" | grep -q "^note: .describe. is not async" && grep -q "startActiveSpan(.orders.describe., (otelSpan) => { try {$" "$T/$TOR"'
tspan POST --span-name orders.post >/dev/null
tspan LinesRepo.load --span-name orders.lines >/dev/null
check "ts: a Next.js route handler and a method of another class are wrapped" \
  'grep -q "startActiveSpan(.orders.post., async (otelSpan): Promise<{ status: number; body: string }> => { try {$" "$T/$TOR" && grep -q "startActiveSpan(.orders.lines., async (otelSpan): Promise<Line\[\]> => { try {$" "$T/$TOR"'
refused "ts: an expression-bodied arrow function with a return type is refused" "$T" "expression body" span --root "$T" --file $TOR --function subtotal --span-name a.b --tracer-name t
TRET="return { cartId, lines, status: 'confirmed' };"
metric --root "$T" --file $TOR --function OrdersService.checkout --at "$(ln_of "$T/$TOR" "$TRET")" --where before --name com.example.checkout.order_placed --meter-name enrich-ts >/dev/null
metric --root "$T" --file $TOR --function OrdersService.checkout --at "$(ln_of "$T/$TOR" "$TRET")" --where before --name com.example.checkout.payment_duration --value "(Date.now() - startedAt) / 1000" --meter-name enrich-ts >/dev/null
check "ts: a counter and a histogram go into the method, the meter imported with import" \
  'grep -q "^import { metrics as otelMetrics } from .@opentelemetry/api.;$" "$T/$TOR" && grep -B5 -F "$TRET" "$T/$TOR" | grep -q "otelOrderPlaced.add(1);" && grep -B2 -F "$TRET" "$T/$TOR" | grep -q "otelPaymentDuration.record((Date.now() - startedAt) / 1000);"'
check "ts: the enriched file is insert-only, and every enrichment is listed" \
  'insert_only tests/enrich/ts-app/$TOR "$T/$TOR" && [ "$(enrich list --root "$T" | grep -c "$TOR")" = 11 ]'
tc=$(tsc5 -p "$T" --noEmit 2>&1); rc=$?
check "ts: the enriched project still type-checks with tsc --strict, against @opentelemetry/api's own types" '[ "$rc" -eq 0 ]' || echo "$tc"
check "ts: the enriched file passes semconv-lint in strict mode" 'lint_ok "$T/$TOR"'

# The enriched code compiled by tsc, then run against a stub API.
R="$TMPD/tsrun"; rm -rf "$R"; mkdir -p "$R/node_modules/@opentelemetry/api"
tsc5 -p "$T" --outDir "$R/dist" >/dev/null 2>&1
cat > "$R/node_modules/@opentelemetry/api/index.js" <<'JS'
const spans = []; const stack = []; const points = [];
const inst = (kind) => (name) => { const rec = (v) => points.push({ kind, name, v }); return { add: rec, record: rec }; };
module.exports = {
  SpanStatusCode: { ERROR: 2 },
  trace: { getTracer: (scope) => ({ startActiveSpan: (name, fn) => {
    const s = { scope, name, parent: stack.length ? stack[stack.length - 1].name : null, status: null, ended: false,
      errors: 0, setStatus(x) { this.status = x.code; }, recordException() { this.errors++; }, end() { this.ended = true; } };
    spans.push(s); stack.push(s);
    try { return fn(s); } finally { stack.pop(); } } }) },
  metrics: { getMeter: () => ({ createCounter: inst('counter'), createHistogram: inst('histogram') }) },
  _spans: spans, _points: points,
};
JS
run=$(cd "$R" && node -e "
const o = require('./dist/orders'); const api = require('@opentelemetry/api');
(async () => {
  const ok = await o.POST({ json: async () => ({ cartId: 'c1' }) });
  const bad = await o.POST({ json: async () => ({ cartId: 'c2', fail: true }) });
  const order = await new o.OrdersService(new o.LinesRepo()).checkout('c3');
  const s = api._spans;
  const body = JSON.parse(ok.body);
  console.log(JSON.stringify({ ok: [ok.status, body.status, body.lines.length, body.totalCents], bad: bad.status,
    label: o.describe(order), parsed: o.parse('7') + o.parse(1),
    names: [...new Set(s.map((x) => x.name))].sort(), ended: s.every((x) => x.ended),
    errors: s.filter((x) => x.status === 2 && x.errors === 1).map((x) => x.name),
    loadUnder: [...new Set(s.filter((x) => x.name === 'orders.lines').map((x) => x.parent))],
    placed: api._points.filter((p) => p.kind === 'counter').length, durations: api._points.filter((p) => p.kind === 'histogram').length }));
})();" 2>&1)
check "ts: the compiled functions return what they returned before" \
  'echo "$run" | grep -q "\"ok\":\[200,\"confirmed\",2,1000\],\"bad\":500,\"label\":\"c3: sku-1x1, sku-2x2\",\"parsed\":8"' || echo "$run"
check "ts: every wrapped function made its span, each ended, nested where the code nests it" \
  'echo "$run" | grep -q "\"names\":\[\"orders.checkout\",\"orders.describe\",\"orders.lines\",\"orders.loadLines\",\"orders.parse\",\"orders.post\",\"orders.total\"\],\"ended\":true" && echo "$run" | grep -q "\"loadUnder\":\[\"orders.loadLines\"\]"'
check "ts: the failing checkout is the one span with the error; the route handler that catches it is not" \
  'echo "$run" | grep -q "\"errors\":\[\"orders.checkout\"\]"'
check "ts: the counter and the histogram record once per successful checkout (2 of 3)" 'echo "$run" | grep -q "\"placed\":2,\"durations\":2"'

check "ts: remove restores the file byte for byte" \
  'enrich remove --root "$T" | grep -q "^OK: removed 9 enrichment(s) from 1 file(s)" && cmp -s "$T/$TOR" tests/enrich/ts-app/$TOR'
printf 'export function f(a: number): number {\n  return (;\n}\n' > "$T/src/broken.ts"
refused "ts: a file that does not parse before the edit is refused, with tsc's syntax error" "$T" "does not parse before the edit (line 2: Expression expected. (TS1109))" span --root "$T" --file src/broken.ts --function f --span-name a.b --tracer-name t
rm "$T/src/broken.ts"
printf "import fs = require('node:fs');\n\nexport function size(p: string): number {\n  return fs.statSync(p).size;\n}\n" > "$T/src/req.ts"
enrich span --root "$T" --file src/req.ts --function size --span-name req.size --tracer-name t >/dev/null
check "ts: the tracer goes after an \`import x = require()\` line, not before it" \
  '[ "$(grep -n "enrich begin otel-tracer" "$T/src/req.ts" | cut -d: -f1)" = 2 ]'
rm "$T/src/req.ts"
printf 'export declare function f(a: number): number;\n' > "$T/src/types.d.ts"
refused "ts: a declaration file is refused" "$T" "type declaration file" span --root "$T" --file src/types.d.ts --function f --span-name a.b --tracer-name t
rm "$T/src/types.d.ts"

# TypeScript 7's package is the native compiler: no JS API, the same tsc command and output.
tsfresh "$TS7DEPS"
check "ts7: the syntax check runs the project's TypeScript 7 tsc, and the span applies" \
  'tspan POST --span-name orders.post >/dev/null && grep -q "startActiveSpan(.orders.post." "$T/$TOR"'
printf 'export function f(a: number): number {\n  return (;\n}\n' > "$T/src/broken.ts"
refused "ts7: ... and refuses a file that does not parse, with its syntax error" "$T" "line 2: Expression expected. (TS1109)" span --root "$T" --file src/broken.ts --function f --span-name a.b --tracer-name t
rm -rf "$T" "$R"

# ================================================================== Go (#321)
# tests/enrich/go-app/orders.go, built and RUN with a driver against stubs of go.opentelemetry.io/otel
# and its metric module (tests/enrich/go-stub, local modules through `replace`, so no network) that
# print each span's start, parent and end and each metric call. Needs Go; in CI OTEL_AS_CODE_REQUIRE_GO=1 makes its absence a failure, elsewhere the
# section is "not checked".
if ! command -v go >/dev/null 2>&1; then
  if [ "${OTEL_AS_CODE_REQUIRE_GO:-}" = 1 ]; then
    check "go: Go is installed (OTEL_AS_CODE_REQUIRE_GO=1)" 'false'
  else
    echo "NOT CHECKED: go: Go is not installed, so the Go cases did not run"
  fi
else
G="$TMPD/go"
export GOFLAGS=-mod=mod GOPROXY=off GOTOOLCHAIN=local GOWORK=off
# The stubs in tests/enrich/go-stub stand in for both modules, through `replace`.
gomod_full() {
  printf 'module enrichapp\n\ngo 1.26\n\nrequire (\n\tgo.opentelemetry.io/otel v1.0.0\n\tgo.opentelemetry.io/otel/metric v1.0.0\n)\n\n'
  printf 'replace go.opentelemetry.io/otel => ./go-stub/otel\n\nreplace go.opentelemetry.io/otel/metric => ./go-stub/metric\n'
}
gofresh() {
  rm -rf "$G"; mkdir -p "$G"
  cp tests/enrich/go-app/orders.go "$G/"
  cp -R tests/enrich/go-stub "$G/go-stub"
  gomod_full > "$G/go.mod"
  cat > "$G/driver.go" <<'GO'
package main

import (
	"context"
	"fmt"
	"net/http/httptest"
)

func main() {
	out, err := Checkout(context.Background(), defaultStore, "c1")
	fmt.Println(out["status"], out["totalCents"], err)
	_, err = Checkout(context.Background(), defaultStore, "")
	fmt.Println(err)
	rec := httptest.NewRecorder()
	HandleCheckout(rec, httptest.NewRequest("GET", "/checkout?cart=c9", nil))
	fmt.Print(rec.Code, " ", rec.Body.String())
	fmt.Println(describe("c1"))
}
GO
}
gorun() { (cd "$G" && go run . 2>"$G/spans.txt"); }
gofresh
before_out=$(gorun) || before_out="BUILD FAILED"
check "go: the fixture builds and runs before enrichment" '[ "$before_out" != "BUILD FAILED" ] && [ ! -s "$G/spans.txt" ]'
printf 'module enrichapp\n\ngo 1.26\n' > "$G/go.mod"     # no OpenTelemetry requirement yet
snap "$G"
out=$(enrich span --root "$G" --file orders.go --function Checkout --span-name orders.checkout --tracer-name enrich-go-orders --dry-run); rc=$?
check "go: --dry-run prints the diff, exits 1, writes nothing" \
  '[ "$rc" -eq 1 ] && echo "$out" | grep -q "^+.*otelTracerOrders.Start(ctx, \"orders.checkout\")" && same "$G"'
check "go: the dry run names the missing direct dependency (go get)" \
  'echo "$out" | grep -qF "dependency: run \`go get go.opentelemetry.io/otel\` in the project root"'
gomod_full > "$G/go.mod"
check "go: no dependency note when go.mod already requires go.opentelemetry.io/otel" \
  '! echo "$(enrich span --root "$G" --file orders.go --function Checkout --span-name orders.checkout --tracer-name enrich-go-orders --dry-run)" | grep -q "^dependency:"'
out=$(enrich span --root "$G" --file orders.go --function Checkout --span-name orders.checkout --tracer-name enrich-go-orders); rc=$?
check "go: span applies (exit 0), with the note that a returned error is not recorded" \
  '[ "$rc" -eq 0 ] && echo "$out" | grep -q "^OK: added span" && echo "$out" | grep -q "^note: Go has no exceptions"'
check "go: the edit is insert-only" 'insert_only tests/enrich/go-app/orders.go "$G/orders.go"'
check "go: the span starts from the function's own ctx, which then carries it" \
  'grep -qF "	ctx, otelSpan := otelTracerOrders.Start(ctx, \"orders.checkout\")" "$G/orders.go" && grep -qF "	defer otelSpan.End()" "$G/orders.go"'
check "go: the tracer has its own import declaration; the file's import block is untouched" \
  'grep -qxF "import otelTrace \"go.opentelemetry.io/otel\"" "$G/orders.go" && grep -qxF "var otelTracerOrders = otelTrace.Tracer(\"enrich-go-orders\")" "$G/orders.go"'
enrich span --root "$G" --file orders.go --function loadLines --span-name orders.loadLines --tracer-name enrich-go-orders >/dev/null
enrich span --root "$G" --file orders.go --function Store.Total --span-name orders.total --tracer-name enrich-go-orders >/dev/null
enrich span --root "$G" --file orders.go --function HandleCheckout --span-name orders.handle --tracer-name enrich-go-orders >/dev/null
check "go: four spans, one tracer block" \
  '[ "$(grep -c "enrich begin otel-tracer" "$G/orders.go")" = 1 ] && [ "$(grep -c "otelTracerOrders.Start(" "$G/orders.go")" = 4 ]'
check "go: a body that never uses ctx again gets _, not an assignment nothing reads" \
  'grep -qF "	_, otelSpan := otelTracerOrders.Start(ctx, \"orders.loadLines\")" "$G/orders.go" && grep -qF "	_, otelSpan := otelTracerOrders.Start(ctx, \"orders.total\")" "$G/orders.go"'
check "go: a handler's span starts from r.Context(), and r carries it on" \
  'grep -qF "	otelCtx, otelSpan := otelTracerOrders.Start(r.Context(), \"orders.handle\")" "$G/orders.go" && grep -qF "	r = r.WithContext(otelCtx)" "$G/orders.go"'
check "go: the enriched file is gofmt-clean" '[ -z "$(gofmt -l "$G/orders.go")" ]'
after_out=$(gorun) || after_out="BUILD FAILED"
check "go: the enriched code builds and returns exactly what it did before" '[ "$after_out" = "$before_out" ]'
spans=$(grep "^SPAN" "$G/spans.txt" | tr '\n' '|')
check "go: Checkout's span is a root here, and loadLines and Store.Total nest under it" \
  'echo "$spans" | grep -qF "SPAN start orders.checkout parent= tracer=enrich-go-orders|SPAN start orders.loadLines parent=orders.checkout tracer=enrich-go-orders|SPAN end orders.loadLines|SPAN start orders.total parent=orders.checkout tracer=enrich-go-orders|SPAN end orders.total|SPAN end orders.checkout|"'
check "go: a returned error still reaches the caller, and the span still ends" \
  'echo "$after_out" | grep -qx "cart is empty" && echo "$spans" | grep -qF "SPAN start orders.loadLines parent=orders.checkout tracer=enrich-go-orders|SPAN end orders.loadLines|SPAN end orders.checkout|"'
check "go: the handler's span is the parent of what it calls (r.WithContext)" \
  'echo "$spans" | grep -qF "SPAN start orders.handle parent= tracer=enrich-go-orders|SPAN start orders.checkout parent=orders.handle"'
out=$(enrich list --root "$G")
check "go: list shows the Go blocks" 'echo "$out" | grep -q "^orders.go:[0-9]*  orders-handle$"'

# refusals: nothing written
refused "go: a function with no context.Context or *http.Request is refused (a new trace)" "$G" "would start a new trace" \
  span --root "$G" --file orders.go --function describe --span-name a.b --tracer-name t
refused "go: an id already in the file is refused" "$G" "already has an enrichment with id" \
  span --root "$G" --file orders.go --function Checkout --span-name orders.checkout --tracer-name t
refused "go: a method named without its type is not found as a func" "$G" "no func named" \
  span --root "$G" --file orders.go --function Total --span-name a.b --tracer-name t
refused "go: a method on another type is not found" "$G" "no func named" \
  span --root "$G" --file orders.go --function Cart.Total --span-name a.b --tracer-name t
refused "go: --client is refused for Go (not supported yet)" "$G" "not supported for Go yet" \
  span --root "$G" --file orders.go --function Checkout --span-name a.b --tracer-name t --client redis
printf 'package main\n\nimport "context"\n\nfunc a(_ context.Context) {\n\tprintln(1)\n}\n\nfunc b(ctx context.Context) { println(2) }\n\nfunc c(context.Context, int) {\n\tprintln(3)\n}\n' > "$G/shapes.go"
refused "go: a context parameter named _ is refused" "$G" "named \`_\`" \
  span --root "$G" --file shapes.go --function a --span-name a.b --tracer-name t
refused "go: code on the opening brace's line is refused (insert-only)" "$G" "same line as its opening brace" \
  span --root "$G" --file shapes.go --function b --span-name a.b --tracer-name t
refused "go: an unnamed context parameter is refused" "$G" "has no name" \
  span --root "$G" --file shapes.go --function c --span-name a.b --tracer-name t
rm "$G/shapes.go"
printf 'package main\n\nfunc TestX() {}\n' > "$G/orders_test.go"
refused "go: a _test.go file is refused" "$G" "Go test file" \
  span --root "$G" --file orders_test.go --function TestX --span-name a.b --tracer-name t
rm "$G/orders_test.go"
printf 'package main\n\nimport "context"\n\nvar otelSpan = 1\n\nfunc f(ctx context.Context) {\n\tprintln(ctx)\n}\n' > "$G/clash.go"
refused "go: a file that already uses a name the enrichment adds is refused" "$G" "already uses the name" \
  span --root "$G" --file clash.go --function f --span-name a.b --tracer-name t
printf 'package main\n\nvar otelTracerClash = 1\n' > "$G/other.go"
printf 'package main\n\nimport "context"\n\nfunc f(ctx context.Context) {\n\tprintln(ctx)\n}\n' > "$G/clash.go"
refused "go: a tracer name another file of the package already uses is refused" "$G" "in the same package, already uses" \
  span --root "$G" --file clash.go --function f --span-name a.b --tracer-name t
rm "$G/clash.go" "$G/other.go"

# shapes the scanner must get right: type parameters, an interface{} result, braces in strings
cat > "$G/generic.go" <<'GO'
package main

import (
	"context"
	"strings"
)

func Map[T any](ctx context.Context, xs []T, f func(T) T) []T {
	s := "{ not a brace }"
	_ = strings.TrimSpace(s)
	for i := range xs {
		xs[i] = f(xs[i])
	}
	return xs
}

func Lookup(ctx context.Context, key string) (v interface{}, ok bool) {
	r := `}{`
	return r + key, true
}

func (s *Store) Name(ctx context.Context) string {
	return "store"
}
GO
check "go: a second file of the package gets its own tracer; a generic func, an interface{} result and a second Store method all wrap and the package builds" \
  'enrich span --root "$G" --file generic.go --function Map --span-name g.map --tracer-name t >/dev/null \
   && enrich span --root "$G" --file generic.go --function Lookup --span-name g.lookup --tracer-name t >/dev/null \
   && enrich span --root "$G" --file generic.go --function Store.Name --span-name g.name --tracer-name t >/dev/null \
   && [ "$(grep -c "otelTracerGeneric.Start(ctx," "$G/generic.go")" = 3 ] && [ -z "$(gofmt -l "$G/generic.go")" ] \
   && (cd "$G" && go build -o /dev/null .)'

# business metrics (the span blocks are already in orders.go: the meter's imports must go ahead of
# the tracer block, its var after it)
GCTX=tests/enrich/context.json
gmet() { enrich metric --root "$G" --file orders.go --context "$GCTX" --meter-name enrich-go-orders "$@"; }
gret() { grep -n 'return map\[string\]any{"cartId"' "$G/orders.go" | cut -d: -f1; }
cp "$G/orders.go" "$TMPD/orders.spans.go"
out=$(gmet --function Checkout --at "$(gret)" --where before --name com.example.checkout.order_placed); rc=$?
check "go: a confirmed counter applies before the return (exit 0)" '[ "$rc" -eq 0 ] && echo "$out" | grep -q "^OK: emits counter"'
check "go: the metric edit is insert-only" 'insert_only "$TMPD/orders.spans.go" "$G/orders.go"'
check "go: the counter is a Float64Counter with the cache's unit, and adds 1 with the function's ctx" \
  'grep -qxF "var otelOrderPlaced, _ = otelMeterOrders.Float64Counter(\"com.example.checkout.order_placed\", otelMetric.WithUnit(\"{order}\"))" "$G/orders.go" \
   && grep -qxF "	otelOrderPlaced.Add(ctx, 1)" "$G/orders.go"'
check "go: the meter is its own two blocks: imports ahead of the tracer block, the var after it" \
  'python3 - "$G/orders.go" <<PY
import sys
t = open(sys.argv[1]).read()
order = [t.index(x) for x in ("import otelMetrics", "import otelTrace", "var otelTracerOrders", "var otelMeterOrders otelMetric.Meter")]
sys.exit(0 if order == sorted(order) and t.count("enrich begin otel-meter") == 2 else 1)
PY'
out=$(gmet --function Checkout --at "$(gret)" --where before --name com.example.checkout.payment_duration --value 'float64(len(lines)) / 1000')
check "go: a histogram in seconds gets the seconds bucket boundaries, and records float64(<value>)" \
  'grep -qF "Float64Histogram(\"com.example.checkout.payment_duration\", otelMetric.WithUnit(\"s\"), otelMetric.WithExplicitBucketBoundaries(0.005, " "$G/orders.go" \
   && grep -qxF "	otelPaymentDuration.Record(ctx, float64(float64(len(lines))/1000))" "$G/orders.go"'
n=$(grep -n "w.Header().Set" "$G/orders.go" | cut -d: -f1)
out=$(gmet --function HandleCheckout --at "$n" --where before --name com.example.checkout.cart_lines --value 2); rc=$?
check "go: a gauge in a handler records with r.Context()" \
  '[ "$rc" -eq 0 ] && grep -qF "Float64Gauge(\"com.example.checkout.cart_lines\")" "$G/orders.go" && grep -qxF "	otelCartLines.Record(r.Context(), float64(2))" "$G/orders.go"'
check "go: one meter (two blocks), three instruments, gofmt-clean" \
  '[ "$(grep -c "enrich begin otel-meter" "$G/orders.go")" = 2 ] && [ "$(grep -c "= otelMeterOrders.Float64" "$G/orders.go")" = 3 ] && [ -z "$(gofmt -l "$G/orders.go")" ]'
metric_out=$(gorun) || metric_out="BUILD FAILED"
check "go: with spans and metrics, the code builds and returns exactly what it did before" '[ "$metric_out" = "$before_out" ]'
calls=$(grep "^METRIC" "$G/spans.txt" | tr '\n' '|')
check "go: the instruments are made with the cache's units, the histogram with 14 boundaries" \
  'echo "$calls" | grep -qF "METRIC new counter com.example.checkout.order_placed meter=enrich-go-orders unit={order}|" \
   && echo "$calls" | grep -qF "METRIC new histogram com.example.checkout.payment_duration meter=enrich-go-orders unit=s,bounds=14|" \
   && echo "$calls" | grep -qF "METRIC new gauge com.example.checkout.cart_lines meter=enrich-go-orders |"'
check "go: the counter adds 1 per successful checkout only, inside the checkout span" \
  '[ "$(echo "$calls" | tr "|" "\n" | grep -c "^METRIC add com.example.checkout.order_placed 1 span=orders.checkout$")" = 2 ] \
   && [ "$(echo "$calls" | tr "|" "\n" | grep -c "^METRIC add ")" = 2 ]'
check "go: the histogram records the value; the gauge records in the handler's span" \
  'echo "$calls" | grep -qF "METRIC record com.example.checkout.payment_duration 0.002 span=orders.checkout|" \
   && echo "$calls" | grep -qF "METRIC record com.example.checkout.cart_lines 2 span=orders.handle|"'
# a fresh file: the metric first, then a span (the tracer goes between the meter's two blocks)
cp "$TMPD/orders.spans.go" "$TMPD/keep.go"
cp tests/enrich/go-app/orders.go "$G/orders.go"
gmet --function Checkout --at "$(gret)" --where before --name com.example.checkout.order_placed >/dev/null
enrich span --root "$G" --file orders.go --function Checkout --span-name orders.checkout --tracer-name enrich-go-orders >/dev/null
check "go: metric first, then a span: the tracer goes between the meter's blocks, and it builds" \
  'python3 - "$G/orders.go" <<PY && [ -z "$(gofmt -l "$G/orders.go")" ] && (cd "$G" && go build -o /dev/null .)
import sys
t = open(sys.argv[1]).read()
order = [t.index(x) for x in ("import otelMetrics", "import otelTrace", "var otelTracerOrders", "var otelMeterOrders")]
sys.exit(0 if order == sorted(order) else 1)
PY'
enrich remove --root "$G" --id metric-com-example-checkout-order-placed >/dev/null
check "go: removing the file's last metric removes both meter blocks and keeps the span" \
  '! grep -q "otel-meter\|otelMetric" "$G/orders.go" && grep -q "enrich begin otel-tracer" "$G/orders.go" && (cd "$G" && go build -o /dev/null .)'
cp tests/enrich/go-app/orders.go "$G/orders.go"
printf 'module enrichapp\n\ngo 1.26\n\nrequire go.opentelemetry.io/otel v1.0.0\n' > "$G/go.mod"
out=$(gmet --function Checkout --at "$(gret)" --where before --name com.example.checkout.order_placed --dry-run)
check "go: the dependency note names the metric module go.mod lacks" \
  'echo "$out" | grep -qF "dependency: run \`go get go.opentelemetry.io/otel/metric\` in the project root (the code now imports it directly)."'
gomod_full > "$G/go.mod"
# refusals at the call site: nothing written
r=$(gret)
refused "go: a line after a return is refused" "$G" "would never run" \
  metric --root "$G" --file orders.go --context "$GCTX" --meter-name m --function Checkout --at "$r" --where after --name com.example.checkout.order_placed
refused "go: a line outside the function's body is refused" "$G" "not inside the body" \
  metric --root "$G" --file orders.go --context "$GCTX" --meter-name m --function Checkout --at 3 --where before --name com.example.checkout.order_placed
n=$(grep -n "return nil, err" "$G/orders.go" | head -1 | cut -d: -f1)      # the if block's closing brace is next
refused "go: a closing brace is refused for --where before" "$G" "closes a block" \
  metric --root "$G" --file orders.go --context "$GCTX" --meter-name m --function Checkout --at "$((n+1))" --where before --name com.example.checkout.order_placed
n=$(grep -n "if err != nil {" "$G/orders.go" | head -1 | cut -d: -f1)
refused "go: a line that opens a block is refused for --where after" "$G" "opens a block" \
  metric --root "$G" --file orders.go --context "$GCTX" --meter-name m --function Checkout --at "$n" --where after --name com.example.checkout.order_placed
refused "go: a function with no context to record with is refused" "$G" "no context.Context or \*http.Request to record with" \
  metric --root "$G" --file orders.go --context "$GCTX" --meter-name m --function describe --at "$(grep -n 'return "cart "' "$G/orders.go" | cut -d: -f1)" --where before --name com.example.checkout.order_placed
refused "go: a histogram without --value is refused" "$G" "needs --value" \
  metric --root "$G" --file orders.go --context "$GCTX" --meter-name m --function Checkout --at "$r" --where before --name com.example.checkout.payment_duration
refused "go: a --value that is not one Go expression is refused" "$G" "not one Go expression" \
  metric --root "$G" --file orders.go --context "$GCTX" --meter-name m --function Checkout --at "$r" --where before --name com.example.checkout.payment_duration --value 'len(lines)); x := (1'
refused "go: an unconfirmed metric is refused" "$G" "not confirmed" \
  metric --root "$G" --file orders.go --context "$GCTX" --meter-name m --function Checkout --at "$r" --where before --name com.example.checkout.refunds
cp "$TMPD/keep.go" "$G/orders.go"

# removal
check "go: removing one file's spans leaves the other file's tracer, and the package still builds" \
  'enrich remove --root "$G" --file generic.go >/dev/null && ! grep -q otel "$G/generic.go" \
   && grep -q "enrich begin otel-tracer" "$G/orders.go" && (cd "$G" && go build -o /dev/null .)'
printf '\nfunc useSpan() { _ = otelSpan }\n' >> "$G/orders.go"
refused "go: remove refuses while a line of yours still uses a name the enrichment defines" "$G" "still uses \`otelSpan\`" \
  remove --root "$G" --file orders.go
python3 - "$G/orders.go" <<'PY'
import sys
p = sys.argv[1]; s = open(p).read(); open(p, "w").write(s.replace("\nfunc useSpan() { _ = otelSpan }\n", ""))
PY
enrich remove --root "$G" >/dev/null
check "go: remove restores orders.go byte for byte" 'cmp -s tests/enrich/go-app/orders.go "$G/orders.go"'
unset GOFLAGS GOPROXY GOTOOLCHAIN GOWORK
fi

# ================================================================== Java (#321)
# tests/enrich/java-app, compiled and RUN with a driver against stubs (tests/enrich/java-stub) of
# the @WithSpan annotation (same name, target and retention) and of the metrics API a business
# metric uses (same names and signatures; each call printed as a METRIC line), so no network. The
# span is the Java agent's, so here the driver proves the code behaves the same and reads, by
# reflection, which methods carry the annotation and with what name; tests/e2e/enrich.sh compiles
# against the real artifacts and proves the agent's spans and metrics.
# Needs a JDK 11+; in CI OTEL_AS_CODE_REQUIRE_JAVA=1 makes its absence a failure, elsewhere the
# section is "not checked".
JBIN="${JAVA_HOME:+$JAVA_HOME/bin/}"
if ! "${JBIN}javac" -version >/dev/null 2>&1; then
  if [ "${OTEL_AS_CODE_REQUIRE_JAVA:-}" = 1 ]; then
    check "java: a JDK is installed (OTEL_AS_CODE_REQUIRE_JAVA=1)" 'false'
  else
    echo "NOT CHECKED: java: no JDK found, so the Java cases did not run"
  fi
else
J="$TMPD/java"
JO=shop/Orders.java
JSRC=tests/enrich/java-app/shop/Orders.java
jfresh() {
  rm -rf "$J"; mkdir -p "$J"
  cp -R tests/enrich/java-app/. "$J/"
  cat > "$TMPD/Driver.java" <<'JAVA'
package shop;

import io.opentelemetry.instrumentation.annotations.WithSpan;
import java.lang.reflect.Method;
import java.util.List;
import java.util.Map;
import java.util.TreeSet;

public class Driver {
  public static void main(String[] args) {
    Orders orders = new Orders();
    Map<String, Object> out = orders.checkout("c1");
    System.out.println(out.get("status") + " " + out.get("totalCents"));
    try {
      orders.checkout("");
    } catch (IllegalArgumentException e) {
      System.out.println("thrown: " + e.getMessage());
    }
    System.out.println(Orders.describe("c1") + " | " + Orders.describe("c1", 2));
    TreeSet<String> spans = new TreeSet<>();
    for (Class<?> c : List.of(Orders.class, Orders.Pricing.class)) {
      for (Method m : c.getDeclaredMethods()) {
        WithSpan w = m.getAnnotation(WithSpan.class);
        if (w != null) spans.add(c.getSimpleName() + "." + m.getName() + "/" + m.getParameterCount() + "=" + w.value());
      }
    }
    if (!spans.isEmpty()) System.err.println(String.join("\n", spans));
  }
}
JAVA
}
# jrun: compile the app, the driver and the stub annotation, then run the driver; the
# annotations it finds go to $TMPD/spans.txt.
jrun() {
  (cd "$J" && rm -rf "$TMPD/jout" && "${JBIN}javac" -nowarn -d "$TMPD/jout" shop/*.java "$TMPD/Driver.java" \
     $(find "$ROOT/tests/enrich/java-stub" -name "*.java") >"$J/../javac.log" 2>&1 \
   && "${JBIN}java" -cp "$TMPD/jout" shop.Driver 2>"$J/../spans.txt")
}
jfresh
before_out=$(jrun) || before_out="BUILD FAILED"
check "java: the fixture compiles and runs before enrichment" \
  '[ "$before_out" != "BUILD FAILED" ] && [ ! -s "$TMPD/spans.txt" ] && echo "$before_out" | grep -qx "thrown: cart is empty"'
snap "$J"
out=$(enrich span --root "$J" --file $JO --function checkout --span-name orders.checkout --tracer-name enrich-java-orders --dry-run); rc=$?
check "java: --dry-run prints the diff, exits 1, writes nothing" \
  '[ "$rc" -eq 1 ] && echo "$out" | grep -qF "+  @io.opentelemetry.instrumentation.annotations.WithSpan(\"orders.checkout\")" && same "$J"'
check "java: with no build file, the dry run says to put the annotations artifact on the classpath" \
  'echo "$out" | grep -qF "dependency: no pom.xml or build.gradle found; put io.opentelemetry.instrumentation:opentelemetry-instrumentation-annotations"'
printf '<project><dependencies></dependencies></project>\n' > "$J/pom.xml"
check "java: with a pom.xml that lacks it, the note names pom.xml" \
  'echo "$(enrich span --root "$J" --file $JO --function checkout --span-name orders.checkout --tracer-name t --dry-run)" | grep -qF "(the same version as your OpenTelemetry Java agent) to pom.xml"'
printf '<project><dependencies><dependency><groupId>io.opentelemetry.instrumentation</groupId><artifactId>opentelemetry-instrumentation-annotations</artifactId></dependency></dependencies></project>\n' > "$J/pom.xml"
check "java: no dependency note when pom.xml already has the annotations artifact" \
  '! echo "$(enrich span --root "$J" --file $JO --function checkout --span-name orders.checkout --tracer-name t --dry-run)" | grep -q "^dependency:"'
printf 'dependencies {\n  implementation("io.opentelemetry.instrumentation:opentelemetry-instrumentation-annotations:2.34.0")\n}\n' > "$J/build.gradle.kts"
rm -f "$J/pom.xml"
check "java: no dependency note when build.gradle.kts already has it" \
  '! echo "$(enrich span --root "$J" --file $JO --function checkout --span-name orders.checkout --tracer-name t --dry-run)" | grep -q "^dependency:"'
rm -f "$J/build.gradle.kts"
out=$(enrich span --root "$J" --file $JO --function checkout --span-name orders.checkout --tracer-name enrich-java-orders); rc=$?
check "java: span applies (exit 0), with the note that the agent makes the span" \
  '[ "$rc" -eq 0 ] && echo "$out" | grep -q "^OK: added span" && echo "$out" | grep -q "^note: the OpenTelemetry Java agent makes this span"'
check "java: the edit is insert-only" 'insert_only $JSRC "$J/$JO"'
check "java: the block goes above the method's own annotations, below its Javadoc" \
  'grep -A4 -F "/** Confirms a cart" "$J/$JO" | sed -n 2,5p | tr -d " " | paste -sd "|" - \
   | grep -qxF "//otel-as-code:enrichbeginorders-checkout|@io.opentelemetry.instrumentation.annotations.WithSpan(\"orders.checkout\")|//otel-as-code:enrichendorders-checkout|@SuppressWarnings(\"unused\")"'
enrich span --root "$J" --file $JO --function loadLines --span-name orders.loadLines --tracer-name enrich-java-orders >/dev/null
enrich span --root "$J" --file $JO --function Orders.Pricing.total --span-name orders.total --tracer-name enrich-java-orders >/dev/null
DL=$(grep -n "static String describe(String cartId, int n)" "$J/$JO" | cut -d: -f1)
check "java: --line picks one of two overloads" \
  'enrich span --root "$J" --file $JO --function describe --line "$DL" --span-name orders.describe --tracer-name enrich-java-orders >/dev/null'
after_out=$(jrun) || after_out="BUILD FAILED"
check "java: the enriched code compiles and behaves the same (same output, the exception still reaches the caller)" \
  '[ "$after_out" = "$before_out" ]'
check "java: each enriched method, and only those, carries @WithSpan with its span name" \
  '[ "$(paste -sd "|" "$TMPD/spans.txt")" = "Orders.checkout/1=orders.checkout|Orders.describe/2=orders.describe|Orders.loadLines/1=orders.loadLines|Pricing.total/1=orders.total" ]'
out=$(enrich list --root "$J")
check "java: list shows the Java blocks" 'echo "$out" | grep -q "^shop/Orders.java:[0-9]*  orders-checkout$" && echo "$out" | grep -q "  orders-describe$"'

# refusals
refused "java: an overloaded name without --line is refused" "$J" "declared 2 times .*overloads" \
  span --root "$J" --file $JO --function describe --span-name x --tracer-name t --id x3
refused "java: --line that no declaration starts on is refused" "$J" "starts on line 1 of" \
  span --root "$J" --file $JO --function describe --line 1 --span-name x --tracer-name t --id x2
refused "java: a method that already has the annotation is refused" "$J" "already has a @WithSpan" \
  span --root "$J" --file $JO --function checkout --span-name x --tracer-name t --id x4
refused "java: an interface method with no body is refused" "$J" "has no body" \
  span --root "$J" --file $JO --function Notifier.send --span-name x --tracer-name t
refused "java: a constructor is refused as one" "$J" "is a constructor" \
  span --root "$J" --file $JO --function Pricing.Pricing --span-name x --tracer-name t
refused "java: a method that shares its line with other code is refused" "$J" "other code before it" \
  span --root "$J" --file $JO --function two --span-name x --tracer-name t
refused "java: --client is refused for Java" "$J" "not supported for Java" \
  span --root "$J" --file $JO --function one --span-name x --tracer-name t --client redis
printf 'package shop;\nclass Broken { void x() { int a = ; } }\n' > "$J/shop/Broken.java"
refused "java: a file that does not parse is refused" "$J" "does not parse" \
  span --root "$J" --file shop/Broken.java --function x --span-name x --tracer-name t
rm -f "$J/shop/Broken.java"

# CRLF: the added lines keep the file's line endings.
mkdir -p "$TMPD/jcrlf/shop"
python3 -c 'import sys; open(sys.argv[2], "w", newline="").write(open(sys.argv[1]).read().replace("\n", "\r\n"))' $JSRC "$TMPD/jcrlf/$JO"
enrich span --root "$TMPD/jcrlf" --file $JO --function loadLines --span-name orders.loadLines --tracer-name t >/dev/null
check "java: a CRLF file gets CRLF lines" \
  'python3 -c "import sys; t = open(sys.argv[1], newline=\"\").read(); sys.exit(0 if \"WithSpan(\\\"orders.loadLines\\\")\r\n\" in t and t.count(\"\n\") == t.count(\"\r\n\") else 1)" "$TMPD/jcrlf/$JO"'

# removal
enrich remove --root "$J" >/dev/null
check "java: remove restores Orders.java byte for byte" 'cmp -s $JSRC "$J/$JO"'

# business metrics, next to a span: a static final field above the top-level class's closing
# brace, one call at the site
jmet() { enrich metric --root "$J" --file $JO --context "$CTX" --meter-name enrich-java-orders "$@"; }
jline() { grep -n -F -- "$1" "$J/$JO" | head -1 | cut -d: -f1; }
JRET='return Map.of("cartId"'
enrich span --root "$J" --file $JO --function checkout --span-name orders.checkout --tracer-name t >/dev/null
cp "$J/$JO" "$TMPD/Orders.span.java"
out=$(jmet --function checkout --at "$(jline "$JRET")" --where before --name com.example.checkout.order_placed --dry-run); rc=$?
check "java: a metric --dry-run prints the diff, exits 1, says it was parsed and not compiled, writes nothing" \
  '[ "$rc" -eq 1 ] && echo "$out" | grep -qF "+    otelOrderPlaced.add(1);" && echo "$out" | grep -q "^note: the edit was checked by the Java parser only, not compiled" \
   && cmp -s "$TMPD/Orders.span.java" "$J/$JO"'
check "java: with no build file, the note asks for opentelemetry-api in compile scope, at the agent's API version or older" \
  'echo "$out" | grep -qF "dependency: no pom.xml or build.gradle found; put io.opentelemetry:opentelemetry-api (1.68.0 or older" \
   && echo "$out" | grep -qF "compile scope, not provided"'
printf '<project><dependencies><dependency><artifactId>opentelemetry-instrumentation-annotations</artifactId></dependency><dependency><artifactId>opentelemetry-api-incubator</artifactId></dependency></dependencies></project>\n' > "$J/pom.xml"
check "java: a pom.xml with the annotations and the incubator but not the API gets the note" \
  'echo "$(jmet --function checkout --at "$(jline "$JRET")" --where before --name com.example.checkout.order_placed --dry-run)" | grep -qF "dependency: add io.opentelemetry:opentelemetry-api (1.68.0 or older"'
printf 'dependencies {\n  implementation("io.opentelemetry:opentelemetry-api:1.68.0")\n}\n' > "$J/build.gradle"
rm -f "$J/pom.xml"
check "java: no metric dependency note when build.gradle has opentelemetry-api" \
  '! echo "$(jmet --function checkout --at "$(jline "$JRET")" --where before --name com.example.checkout.order_placed --dry-run)" | grep -q "^dependency:"'
rm -f "$J/build.gradle"
out=$(jmet --function checkout --at "$(jline "$JRET")" --where before --name com.example.checkout.order_placed); rc=$?
check "java: a confirmed counter applies before the return (exit 0)" '[ "$rc" -eq 0 ] && echo "$out" | grep -q "^OK: emits counter"'
check "java: the metric edit is insert-only" 'insert_only "$TMPD/Orders.span.java" "$J/$JO"'
check "java: the counter is a LongCounter field with the cache's unit, in full names, above the class's closing brace" \
  'tail -5 "$J/$JO" | tr -d " " | paste -sd "|" - | grep -qxF "//otel-as-code:enrichbeginmetric-com-example-checkout-order-placed|privatestaticfinalio.opentelemetry.api.metrics.LongCounterotelOrderPlaced=|io.opentelemetry.api.GlobalOpenTelemetry.getMeter(\"enrich-java-orders\").counterBuilder(\"com.example.checkout.order_placed\").setUnit(\"{order}\").build();|//otel-as-code:enrichendmetric-com-example-checkout-order-placed|}"'
jmet --function checkout --at "$(jline "$JRET")" --where before --name com.example.checkout.payment_duration --value 'lines.size() / 1000.0' >/dev/null
check "java: a histogram in seconds gets the 14 boundaries as doubles (a List<Double>)" \
  'grep -qF ".histogramBuilder(\"com.example.checkout.payment_duration\").setUnit(\"s\").setExplicitBucketBoundariesAdvice(java.util.Arrays.asList(0.005, 0.01, 0.025, 0.05, 0.075, 0.1, 0.25, 0.5, 0.75, 1.0, 2.5, 5.0, 7.5, 10.0)).build();" "$J/$JO"'
check "java: a gauge in a nested class's method applies; its field still goes in the top-level class" \
  'jmet --function Pricing.total --at "$(jline "return sum;")" --where before --name com.example.checkout.cart_lines --value "lines.size()" >/dev/null \
   && grep -qxF "      otelCartLines.set(lines.size());" "$J/$JO" && [ "$(grep -c "private static final io.opentelemetry" "$J/$JO")" = 3 ]'
check "java: a counter with --value is a DoubleCounter, placed --where after a statement" \
  'jmet --function checkout --at "$(jline "List<String> lines = loadLines")" --where after --name com.example.inventory.reservations --value "lines.size()" >/dev/null \
   && grep -qF "io.opentelemetry.api.metrics.DoubleCounter otelReservations =" "$J/$JO" && grep -qF ".ofDoubles().setUnit(\"{reservation}\").build();" "$J/$JO" \
   && [ "$(grep -A1 "List<String> lines = loadLines" "$J/$JO" | tail -1 | tr -d " ")" = "//otel-as-code:enrichbeginmetric-com-example-inventory-reservations" ]'
metric_out=$(jrun) || metric_out="BUILD FAILED"
check "java: with a span and four metrics, the code compiles and behaves the same" '[ "$metric_out" = "$before_out" ]'
calls=$(grep "^METRIC" "$TMPD/spans.txt" | paste -sd "|" -)
check "java: the instruments are made once each, with the cache's units and the meter name" \
  'echo "|$calls|" | grep -qF "|METRIC new counter LongCounter com.example.checkout.order_placed meter=enrich-java-orders unit={order}|" \
   && echo "|$calls|" | grep -qF "|METRIC new histogram DoubleHistogram com.example.checkout.payment_duration meter=enrich-java-orders unit=s bounds=14|" \
   && echo "|$calls|" | grep -qF "|METRIC new gauge DoubleGauge com.example.checkout.cart_lines meter=enrich-java-orders unit=|" \
   && echo "|$calls|" | grep -qF "|METRIC new counter DoubleCounter com.example.inventory.reservations meter=enrich-java-orders unit={reservation}|" \
   && [ "$(echo "$calls" | tr "|" "\n" | grep -c "^METRIC new ")" = 4 ]'
check "java: each records what it should, once, and only on the successful checkout" \
  '[ "$(echo "$calls" | tr "|" "\n" | grep -v "^METRIC new " | sort | paste -sd "|" -)" = "METRIC add com.example.checkout.order_placed 1|METRIC add com.example.inventory.reservations 2.0|METRIC record com.example.checkout.payment_duration 0.002|METRIC set com.example.checkout.cart_lines 2.0" ]'
check "java: the span is still there" 'grep -qx "Orders.checkout/1=orders.checkout" "$TMPD/spans.txt"'

# metric refusals (reserved_quantity is not emitted yet, so each reaches its own check): nothing written
jref() { refused "$1" "$J" "$2" metric --root "$J" --file "${JF:-$JO}" --context "$CTX" --meter-name m "${@:3}"; }
jref "java: a line after a return is refused" "would never run" \
  --function describe --line "$(jline "static String describe(String cartId, int n)")" --at "$(jline 'return describe(cartId) + " x"')" --where after --name com.example.inventory.reserved_quantity --value 1
jref "java: the method's declaration line is not a statement and is refused" "does not start a statement" \
  --function loadLines --at "$(jline "static List<String> loadLines")" --where before --name com.example.inventory.reserved_quantity --value 1
jref "java: a line inside a multi-line statement is refused" "does not start a statement .*inside one" \
  --function describe --line "$(jline "static String describe(String cartId) {")" --at "$(jline 'cart %s')" --where before --name com.example.inventory.reserved_quantity --value 1
jref "java: a --value that is not one Java expression is refused" "not one Java expression" \
  --function checkout --at "$(jline "$JRET")" --where before --name com.example.inventory.reserved_quantity --value '1); evil('
jref "java: a metric the file already emits is refused" "already emits" \
  --function checkout --at "$(jline "$JRET")" --where before --name com.example.checkout.payment_duration --value 1
cat > "$J/shop/Shapes.java" <<'JAVA'
package shop;

interface Shapes {
  default int area() {
    int a = 1;
    return a;
  }
}

class Square extends Base {
  Square() {
    super(2);
    int b = 1;
  } }

class Base {
  Base(int n) {}

  int sign(int n) {
    if (n < 0)
      return -1;
    return 1;
  }
}
JAVA
JF=shop/Shapes.java jref "java: a method in a top-level interface is refused" "top-level interface" \
  --function area --at 5 --where before --name com.example.checkout.order_placed
JF=shop/Shapes.java jref "java: the body of an unbraced if is not a statement of a block and is refused" "does not start a statement" \
  --function sign --at 21 --where before --name com.example.checkout.order_placed
JF=shop/Shapes.java jref "java: a top-level class whose closing brace shares its line is refused" "shares its line" \
  --function Square.Square --at 13 --where before --name com.example.checkout.order_placed
python3 -c 'import sys; p = sys.argv[1]; t = open(p).read(); open(p, "w").write(t.replace("  } }\n", "  }\n}\n"))' "$J/shop/Shapes.java"
JF=shop/Shapes.java jref "java: before a constructor's super(...) call is refused" "super(...) or this(...) call" \
  --function Square.Square --at 12 --where before --name com.example.checkout.order_placed
check "java: after a constructor's super(...) call applies" \
  'enrich metric --root "$J" --file shop/Shapes.java --context "$CTX" --meter-name m --function Square.Square --at 12 --where after --name com.example.checkout.order_placed >/dev/null \
   && [ "$(sed -n 13p "$J/shop/Shapes.java" | tr -d " ")" = "//otel-as-code:enrichbeginmetric-com-example-checkout-order-placed" ]'
enrich remove --root "$J" --file shop/Shapes.java >/dev/null; rm -f "$J/shop/Shapes.java"

# removal
cp "$J/$JO" "$TMPD/Orders.metrics.java"
python3 -c 'import sys; p = sys.argv[1]; t = open(p).read(); i = t.rindex("\n}"); open(p, "w").write(t[:i + 1] + "  static void useIt() { otelCartLines.set(0); }\n" + t[i + 1:])' "$J/$JO"
refused "java: remove refuses while a line of yours still uses the instrument field" "$J" "still uses \`otelCartLines\`" \
  remove --root "$J" --file $JO
cp "$TMPD/Orders.metrics.java" "$J/$JO"
enrich remove --root "$J" --id metric-com-example-checkout-order-placed >/dev/null
check "java: removing one metric removes both of its blocks and keeps the others" \
  '! grep -q "otelOrderPlaced\|order-placed" "$J/$JO" && grep -q "otelCartLines.set" "$J/$JO" && grep -q "WithSpan" "$J/$JO"'
enrich remove --root "$J" >/dev/null
check "java: remove restores Orders.java byte for byte after a span and metrics" 'cmp -s $JSRC "$J/$JO"'
fi

echo
echo "enrich: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
