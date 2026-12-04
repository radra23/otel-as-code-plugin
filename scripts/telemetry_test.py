#!/usr/bin/env python3
"""Write /otel-test's telemetry test: one file per service that sends one request through the
service and fails unless the expected spans and metrics came out.

The file is rendered from a small spec, never written freehand, so every generated test has the
same shape and every value that reaches the code is checked first.

  telemetry_test.py render --spec FILE|- [--root R] [--dry-run] [--force]
      Render the test for the spec (JSON; `-` reads stdin) into the service directory:
        nodejs  otel.test.cjs   node:test. Starts the service as production does, on a free port,
                                with OTLP pointed at a receiver inside the test.
        python  test_otel.py    unittest (pytest runs it too). Calls the ASGI or WSGI app in
                                process, with the SDK's in-memory span exporter and metric reader.
        go      otel_test.go    go test. Builds the service and starts it on a free port, with OTLP
                                pointed at an OTLP/gRPC receiver inside the test (#321).
        java    src/test/java/<main class's package>/OtelTelemetryTest.java
                                JUnit 5 (mvn test, gradle test). Starts the main class under the Java
                                agent on a free port, with the test's classpath minus the test's own
                                classes; the agent's logging-otlp exporters write OTLP JSON to a log
                                file the test reads (#321).
      Prints the diff, then writes (--dry-run: writes nothing, exits 1 if there is a diff). A file
      of that name that otel-as-code did not generate is never overwritten; one it did generate
      needs --force.

  telemetry_test.py path --spec FILE|- [--root R]
      Print where the test for the spec goes, relative to the root.

The spec:
  {"language": "nodejs" | "python" | "go" | "java",
   "serviceRoot": "api",                 directory of the service, relative to the root
   "serviceName": "checkout-api",
   "start": ["-r", "./tracing.js", "index.js"],     nodejs: the arguments node starts the service with
   "startScript": "start",                          nodejs, optional: the package.json script that IS
                                                    that command; the test then reads it on every run
   "build": ["npx", "next", "build"],               nodejs, optional: run in the service directory before every
                                                    start (set OTEL_TEST_SKIP_BUILD=1 to skip it), so the test
                                                    never runs against a stale or missing build
   "startSearch": {"dir": ".next/standalone", "file": "server.js"},
                                                    nodejs, optional: find the entry under dir by file name on
                                                    every run and start it after the `start` arguments, for build
                                                    output whose path differs per machine. Exactly one match;
                                                    `start` may then be empty; not with `startScript`
   "portEnv": "PORT",                               nodejs, go, java: the variable the service reads its port from
                                                    (required for java: SERVER_PORT for Spring Boot)
   "mainPackage": "./cmd/server",                   go, optional (default "."): the package go build makes the
                                                    service from, relative to serviceRoot
   "mainClass": "com.example.shop.Application",     java: the class with the service's main method; its source
                                                    must be under serviceRoot/src/main/java, and serviceRoot
                                                    must hold a pom.xml or build.gradle(.kts) that runs JUnit 5
   "agentJar": "opentelemetry-javaagent.jar",       java, optional (that default): the agent jar, relative to
                                                    serviceRoot; OTEL_TEST_JAVA_AGENT overrides it at run time
   "app": "main:app", "interface": "asgi" | "wsgi", python: the app object the server runs
   "bootstrap": "tracing",                          python, optional: the bootstrap's module name; the
                                                    test then fails if importing the app does not import it
   "env": {"AUTH_SECRET": "test-only-secret"},      optional: fixed values the service needs before it answers
                                                    (dummy secrets, a base URL). Names and values are plain
                                                    text in the test file: never a real secret. OTEL_* names
                                                    and the port variable are the test's own and are refused,
                                                    except OTEL_SEMCONV_STABILITY_OPT_IN: the value the
                                                    service's deployment sets, which decides the HTTP names
   "requestMetric": true,                           optional, default true: also require the request's
                                                    http.server.request.duration, in seconds, with the
                                                    answered http.response.status_code: what the generated
                                                    dashboards and alerts read. false only for a service no
                                                    generated dashboard reads; the test then says so
   "request": {"method": "POST", "path": "/checkout", "json": {...}, "expectStatus": 200},
   "serverSpan": "POST /checkout",       the request's own span, as the instrumentation names it
   "spans": ["orders.checkout"],         spans /otel-enrich added on this code path
   "metrics": ["com.myorg.checkout.order_placed"],
   "notCovered": [{"name": "...", "reason": "..."}]}    what this request cannot reach, and why

Exit 0 written (or nothing to do); 1 --dry-run found changes; 2 REFUSED, with one line saying why
and nothing written. Standard library only.
"""
import argparse
import difflib
import json
import os
import re
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
MARKER = "generated by otel-as-code"
FILE_NAMES = {"nodejs": "otel.test.cjs", "python": "test_otel.py", "go": "otel_test.go",
              "java": "OtelTelemetryTest.java"}
# The request's duration metric, under the stable HTTP name the generated dashboards and alerts
# query (request rate, error rate, latency), and the old name an instrumentation reports without
# OTEL_SEMCONV_STABILITY_OPT_IN: with the old one on the wire every span still arrives and every
# panel is empty (#192), so a test that checked only spans would pass.
REQUEST_METRIC = "http.server.request.duration"
OLD_REQUEST_METRIC = "http.server.duration"
STATUS_ATTR = "http.response.status_code"
# The one OTEL_* variable `env` may set: it is the service's own deployment setting, not the test's.
SERVICE_OTEL_ENV = ("OTEL_SEMCONV_STABILITY_OPT_IN",)
METHODS = ("GET", "POST", "PUT", "PATCH", "DELETE")
ARG_RE = re.compile(r"^[A-Za-z0-9_./@=:+-]{1,200}$")
ENV_RE = re.compile(r"^[A-Z_][A-Z0-9_]{0,63}$")
SEARCH_DIR_RE = re.compile(r"^(?!.*(^|/)\.\.(/|$))[A-Za-z0-9_.@-]+(/[A-Za-z0-9_.@-]+)*$")
SEARCH_FILE_RE = re.compile(r"^[A-Za-z0-9_.-]{1,100}$")
ENV_VALUE_RE = re.compile(r"^[\x20-\x7e]{0,200}$")
APP_RE = re.compile(r"^[A-Za-z_][A-Za-z0-9_.]{0,199}:[A-Za-z_][A-Za-z0-9_]{0,99}$")
PATH_RE = re.compile(r"^/[A-Za-z0-9_\-./~%?=&:,+@]{0,500}$")
SERVER_SPAN_RE = re.compile(r"^[A-Za-z0-9_ ./:{}<>*\[\]\-]{1,200}$")
SPAN_NAME_RE = re.compile(r"^[A-Za-z0-9_][A-Za-z0-9_.\-/ ]{0,99}$")
METRIC_NAME_RE = re.compile(r"^[A-Za-z][A-Za-z0-9_.\-/]{0,254}$")
SERVICE_NAME_RE = re.compile(r"^[A-Za-z0-9_][A-Za-z0-9_.\-/ ]{0,99}$")
# Go: the package `go build` makes the service from, relative to the test's directory (no ..).
MAIN_PACKAGE_RE = re.compile(r"^\.(/(?!\.\.?(/|$))[A-Za-z0-9_.\-]+)*$")
# Java: the service's main class, fully qualified, and the agent jar's path relative to the
# service directory (leading ../ allowed, for one jar shared by the modules of a build).
JAVA_IDENT = r"[A-Za-z_$][A-Za-z0-9_$]*"
MAIN_CLASS_RE = re.compile(rf"^{JAVA_IDENT}(\.{JAVA_IDENT}){{0,30}}$")
AGENT_JAR_RE = re.compile(r"^(\.\./){0,5}(?!\.\.?/)[A-Za-z0-9_.\-]+(/(?!\.\.?/)[A-Za-z0-9_.\-]+)*\.jar$")
# A build file with one of these runs JUnit Jupiter tests (spring-boot-starter-test brings it).
JUNIT_MARKS = ("junit-jupiter", "spring-boot-starter-test")


class Refused(Exception):
    pass


def plugin_version():
    try:
        with open(os.path.join(HERE, "..", ".claude-plugin", "plugin.json"), encoding="utf-8") as f:
            return json.load(f)["version"]
    except (OSError, ValueError, KeyError):
        return "unknown"


def need(cond, msg):
    if not cond:
        raise Refused(msg)


def names(spec, key, pattern, what):
    value = spec.get(key, [])
    need(isinstance(value, list) and all(isinstance(v, str) for v in value), f"`{key}` must be a list of names.")
    for v in value:
        need(pattern.fullmatch(v), f"`{key}`: {v!r} is not a plain {what} name.")
    need(len(set(value)) == len(value), f"`{key}` lists a name twice.")
    return value


def check_spec(spec):
    need(isinstance(spec, dict), "the spec must be a JSON object.")
    lang = spec.get("language")
    need(lang in FILE_NAMES, "`language` must be nodejs, python, go or java (the languages /otel-test supports).")
    for key in ("serviceRoot", "serviceName", "serverSpan"):
        need(isinstance(spec.get(key), str) and spec[key], f"`{key}` is required.")
    need(SERVICE_NAME_RE.fullmatch(spec["serviceName"]), "`serviceName` must be a plain name.")
    need(SERVER_SPAN_RE.fullmatch(spec["serverSpan"]),
         "`serverSpan` must be the request span's name, such as `POST /checkout`, `GET /items/{id}` or `GET /items/[id]`.")
    req = spec.get("request")
    need(isinstance(req, dict), "`request` is required: {method, path, expectStatus}.")
    need(req.get("method") in METHODS, f"`request.method` must be one of {', '.join(METHODS)}.")
    need(isinstance(req.get("path"), str) and PATH_RE.fullmatch(req["path"]),
         "`request.path` must be a URL path starting with / (letters, digits and URL punctuation).")
    status = req.get("expectStatus", 200)
    need(isinstance(status, int) and not isinstance(status, bool) and 100 <= status <= 599,
         "`request.expectStatus` must be an HTTP status code.")
    need("json" not in req or req["method"] != "GET", "a GET request carries no `json` body.")
    env = spec.get("env", {})
    need(isinstance(env, dict) and len(env) <= 30 and all(
        isinstance(k, str) and ENV_RE.fullmatch(k) and isinstance(v, str) and ENV_VALUE_RE.fullmatch(v)
        for k, v in env.items()),
        "`env` must map environment variable names to plain text values (printable ASCII, no newline).")
    need(not any((k.startswith("OTEL_") and k not in SERVICE_OTEL_ENV) or k == spec.get("portEnv", "PORT") for k in env),
         "`env` may not set an OTEL_* variable (other than OTEL_SEMCONV_STABILITY_OPT_IN) or the port variable: "
         "the test sets those itself.")
    need(isinstance(spec.get("requestMetric", True), bool), "`requestMetric` must be true or false.")
    spans = names(spec, "spans", SPAN_NAME_RE, "span")
    metrics = names(spec, "metrics", METRIC_NAME_RE, "metric")
    need(spec["serverSpan"] not in spans, "`spans` repeats the server span.")
    not_covered = spec.get("notCovered", [])
    need(isinstance(not_covered, list) and all(
        isinstance(n, dict) and isinstance(n.get("name"), str) and isinstance(n.get("reason"), str)
        for n in not_covered), "`notCovered` must be a list of {name, reason}.")
    if lang == "nodejs":
        search = spec.get("startSearch")
        need(search is None or (isinstance(search, dict) and set(search) == {"dir", "file"}
                                and isinstance(search["dir"], str) and SEARCH_DIR_RE.fullmatch(search["dir"])
                                and isinstance(search["file"], str) and SEARCH_FILE_RE.fullmatch(search["file"])),
             "`startSearch` must be {dir, file}: a relative directory under the service (no ..) and a file name, "
             "such as {\"dir\": \".next/standalone\", \"file\": \"server.js\"}.")
        need(search is None or "startScript" not in spec,
             "`startScript` and `startSearch` cannot be used together: a script names its own entry.")
        start = spec.get("start", [] if search else None)
        need(isinstance(start, list) and (start or search) and all(isinstance(a, str) and ARG_RE.fullmatch(a) for a in start),
             "`start` must be the list of arguments node runs the service with, e.g. [\"-r\", \"./tracing.js\", \"index.js\"].")
        build = spec.get("build")
        need(build is None or (isinstance(build, list) and 1 <= len(build) <= 20
                               and all(isinstance(a, str) and ARG_RE.fullmatch(a) for a in build)),
             "`build` must be the command that builds the service, as a list of plain arguments, e.g. [\"npm\", \"run\", \"build\"].")
        need(ENV_RE.fullmatch(spec.get("portEnv", "PORT")), "`portEnv` must be an environment variable name.")
        need("startScript" not in spec or (isinstance(spec["startScript"], str)
                                           and re.fullmatch(r"[A-Za-z0-9_:.-]{1,60}", spec["startScript"])),
             "`startScript` must be the name of a package.json script, such as start.")
    elif lang == "go":
        need(not any(k in spec for k in ("start", "startScript", "build", "startSearch", "app", "interface", "bootstrap")),
             "`start`, `startScript`, `build`, `startSearch`, `app`, `interface` and `bootstrap` are not used for Go: "
             "the test builds the package itself (`mainPackage`).")
        need(isinstance(spec.get("mainPackage", "."), str) and MAIN_PACKAGE_RE.fullmatch(spec.get("mainPackage", ".")),
             "`mainPackage` must be the package go build makes the service from, relative to `serviceRoot` "
             "(`.` or `./cmd/server`; no ..).")
        need(ENV_RE.fullmatch(spec.get("portEnv", "PORT")), "`portEnv` must be an environment variable name.")
    elif lang == "java":
        need(not any(k in spec for k in ("start", "startScript", "build", "startSearch", "app", "interface", "bootstrap",
                                         "mainPackage")),
             "`start`, `startScript`, `build`, `startSearch`, `app`, `interface`, `bootstrap` and `mainPackage` are not "
             "used for Java: the test starts `mainClass` under the agent itself.")
        need(isinstance(spec.get("mainClass"), str) and MAIN_CLASS_RE.fullmatch(spec["mainClass"]),
             "`mainClass` must be the fully qualified name of the class with the service's main method, "
             "such as com.example.shop.Application.")
        need(isinstance(spec.get("agentJar", "opentelemetry-javaagent.jar"), str)
             and AGENT_JAR_RE.fullmatch(spec.get("agentJar", "opentelemetry-javaagent.jar")),
             "`agentJar` must be the agent jar's path relative to `serviceRoot`, such as opentelemetry-javaagent.jar.")
        need(isinstance(spec.get("portEnv"), str) and ENV_RE.fullmatch(spec["portEnv"]),
             "`portEnv` is required for Java: the variable the service reads its port from "
             "(SERVER_PORT for Spring Boot).")
    else:
        need("build" not in spec and "startSearch" not in spec, "`build` and `startSearch` are for Node.js services only.")
        need("mainClass" not in spec and "agentJar" not in spec, "`mainClass` and `agentJar` are for Java services only.")
        need(isinstance(spec.get("app"), str) and APP_RE.fullmatch(spec["app"]),
             "`app` must be `module:attribute`, the app object the server runs (e.g. main:app).")
        need(spec.get("interface") in ("asgi", "wsgi"), "`interface` must be asgi or wsgi.")
        need("bootstrap" not in spec or (isinstance(spec["bootstrap"], str)
                                         and re.fullmatch(r"[A-Za-z_][A-Za-z0-9_.]{0,199}", spec["bootstrap"])),
             "`bootstrap` must be the module name of the generated bootstrap, such as tracing.")
    return lang, spans, metrics, not_covered


def comment_text(s):
    """One line of comment: no newline, no comment terminator, printable ASCII only."""
    return re.sub(r"[^\x20-\x7e]", " ", s).replace("*/", "* /").strip()[:300]


def fill(template, fills):
    """Fill every placeholder in ONE pass. Filling them one after another would search the text
    already inserted, so a request body containing `__SPANS__` would have code-shaped JSON
    substituted into the middle of its string literal."""
    return re.sub(r"__[A-Z_]+__", lambda m: fills[m.group(0)], template)


def not_covered_lines(not_covered, lead):
    if not not_covered:
        return []
    out = [f"{lead}", f"{lead} Not covered by this test (this request does not reach them):"]
    for n in not_covered:
        out.append(f"{lead}   - {comment_text(n['name'])}: {comment_text(n['reason'])}")
    return out


def env_lines(spec, lead):
    env = spec.get("env", {})
    if not env:
        return []
    return [f"{lead}", f"{lead} Fixed environment for the service (test-only values, never real secrets): "
            + ", ".join(sorted(env))]


def request_metric_lines(spec, lead):
    if spec.get("requestMetric", True):
        return [f"{lead}", f"{lead} It also checks the request's duration metric ({REQUEST_METRIC}, in seconds, with",
                f"{lead} {STATUS_ATTR}): the generated dashboards and alerts read it. A service that",
                f"{lead} reports the old HTTP names ({OLD_REQUEST_METRIC}) leaves them empty while every span arrives."]
    return [f"{lead}", f"{lead} Not checked: the request's duration metric ({REQUEST_METRIC}); the spec turned it off."]


def render_node(spec, spans, metrics, not_covered):
    req = spec["request"]
    start = spec.get("start", [])
    search = spec.get("startSearch")
    entry = f"{comment_text(search['file'])} found under {comment_text(search['dir'])}" if search else None
    started = " ".join(filter(None, [comment_text(" ".join(start)), entry and f"<{entry}>"]))
    build_lines = []
    if spec.get("build"):
        build_lines = ["//", f"// Build: {comment_text(' '.join(spec['build']))} runs before the service starts, so this never tests a",
                       "// stale build. It can be slow: set OTEL_TEST_SKIP_BUILD=1 when the build is already fresh."]
    header = [
        f"// Telemetry test for {comment_text(spec['serviceName'])}: {MARKER} v{plugin_version()} (/otel-test)",
        "// Re-run /otel-test --force to regenerate. /otel-uninstrument removes this file.",
        "//",
        f"// What this protects: {req['method']} {comment_text(req['path'])} must keep producing the telemetry listed in",
        "// EXPECTED below. A refactor can rename a handler, drop a middleware or lose the bootstrap flag",
        "// from the start command without breaking any other test. The dashboards and alerts then go",
        "// quiet and nothing fails. This test fails instead, and says which span or metric is missing.",
        "//",
        f"// How it works: it starts the service the way production does (node {started}) on a",
        "// free port, with the OpenTelemetry exporter pointed at a small receiver inside this test.",
        "// Nothing leaves the machine and no backend is needed.",
        "//",
        "// Run it: node --test otel.test.cjs",
    ] + request_metric_lines(spec, "//") + build_lines + env_lines(spec, "//") + not_covered_lines(not_covered, "//")
    body = r"""'use strict';
const test = require('node:test');
const assert = require('node:assert');
const http = require('node:http');
const net = require('node:net');
const fs = require('node:fs');
const path = require('node:path');
const { spawn, spawnSync } = require('node:child_process');

// The arguments node starts the service with. When START_SCRIPT names a package.json script, the
// arguments are read from it each run, so a start command that loses its bootstrap flag fails here.
const START_SCRIPT = __START_SCRIPT__;
let START = startArguments(__START__);
// A build command to run before every start, and where to find the built entry (a path that can
// differ per machine, so it is searched for rather than written down). Both are null when unused.
const BUILD = __BUILD__;
const START_SEARCH = __START_SEARCH__;
const PORT_ENV = __PORT_ENV__;
// Fixed values the service needs before it answers (dummy test-only secrets, a base URL).
const FIXED_ENV = __FIXED_ENV__;
const REQUEST = __REQUEST__;
const EXPECTED = {
  serverSpan: __SERVER_SPAN__,
  spans: __SPANS__,
  metrics: __METRICS__,
  // The request's duration metric, which the generated dashboards and alerts read (null: not checked).
  requestMetric: __REQUEST_METRIC__,
};
const OLD_REQUEST_METRIC = __OLD_REQUEST_METRIC__;
const STATUS_ATTR = __STATUS_ATTR__;
const WAIT_MS = 15000;
const TEST_TIMEOUT_MS = BUILD ? 600000 : 60000;

function startArguments(fallback) {
  if (!START_SCRIPT) return fallback;
  const script = (require('./package.json').scripts || {})[START_SCRIPT];
  assert.ok(typeof script === 'string' && /^node\s+[A-Za-z0-9_.\/@=:+\- ]+$/.test(script.trim()),
    `package.json "scripts.${START_SCRIPT}" is no longer a plain \`node ...\` command (${JSON.stringify(script)}), ` +
    'so this test cannot start the service the way production does. Re-run /otel-test --force.');
  return script.trim().split(/\s+/).slice(1);
}

// Build when the spec says so, then add the entry found by name to the start arguments.
function prepareStart(args) {
  const ranBuild = Boolean(BUILD) && !process.env.OTEL_TEST_SKIP_BUILD;
  if (ranBuild) {
    const built = spawnSync(BUILD[0], BUILD.slice(1), {
      cwd: __dirname, env: { ...process.env, ...FIXED_ENV }, encoding: 'utf8', shell: process.platform === 'win32',
    });
    assert.ok(built.status === 0,
      `the build command failed (${BUILD.join(' ')}), exit ${built.status}${built.error ? `: ${built.error.message}` : ''}.\n` +
      `${String(built.stdout || '') + String(built.stderr || '')}`.slice(-2000));
  }
  if (!START_SEARCH) return args;
  const root = path.join(__dirname, START_SEARCH.dir);
  const found = [];
  const walk = (dir) => {
    let entries = [];
    try { entries = fs.readdirSync(dir, { withFileTypes: true }); } catch (err) { return; }
    for (const entry of entries) {
      if (entry.name === 'node_modules') continue;
      const full = path.join(dir, entry.name);
      if (entry.isDirectory()) walk(full);
      else if (entry.name === START_SEARCH.file) found.push(path.relative(__dirname, full));
    }
  };
  walk(root);
  assert.ok(found.length > 0,
    `no ${START_SEARCH.file} under ${START_SEARCH.dir}, so there is nothing to start.` +
    (ranBuild ? ` The build command ran (${BUILD.join(' ')}) but did not produce it.` : ' Build the service first, or add a `build` command to the spec.'));
  assert.ok(found.length === 1,
    `more than one ${START_SEARCH.file} under ${START_SEARCH.dir}: ${found.join(', ')}. Remove the stale build output, or narrow the spec's startSearch.dir.`);
  return [...args, found[0]];
}

const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

// A minimal OTLP/HTTP receiver: it keeps the name, kind and trace of every span, the name of
// every metric the service exports, and the unit and status code of the request duration's points.
function startReceiver() {
  const seen = { spans: [], metrics: new Set(), requestPoints: [] };
  const server = http.createServer((req, res) => {
    const chunks = [];
    req.on('data', (chunk) => chunks.push(chunk));
    req.on('end', () => {
      try {
        const data = JSON.parse(Buffer.concat(chunks).toString('utf8'));
        for (const rs of data.resourceSpans || []) {
          for (const ss of rs.scopeSpans || []) {
            for (const span of ss.spans || []) seen.spans.push({ name: span.name, kind: span.kind, traceId: span.traceId });
          }
        }
        for (const rm of data.resourceMetrics || []) {
          for (const sm of rm.scopeMetrics || []) {
            for (const metric of sm.metrics || []) {
              seen.metrics.add(metric.name);
              if (metric.name !== EXPECTED.requestMetric) continue;
              for (const point of (metric.histogram || {}).dataPoints || []) {
                const status = (point.attributes || []).find((a) => a.key === STATUS_ATTR);
                seen.requestPoints.push({ unit: metric.unit, status: status ? Number(status.value.intValue) : null });
              }
            }
          }
        }
      } catch (err) {
        // Not OTLP/JSON: ignore it, the assertions below report what is missing.
      }
      res.writeHead(200, { 'content-type': 'application/json' });
      res.end('{}');
    });
  });
  return new Promise((resolve) => server.listen(0, '127.0.0.1', () => resolve({ server, seen })));
}

function freePort() {
  return new Promise((resolve) => {
    const probe = net.createServer();
    probe.listen(0, '127.0.0.1', () => {
      const { port } = probe.address();
      probe.close(() => resolve(port));
    });
  });
}

const SERVER_KIND = 2; // SPAN_KIND_SERVER in OTLP
const serverSpan = (seen) => seen.spans.find((s) => s.name === EXPECTED.serverSpan && s.kind === SERVER_KIND);
function missing(seen) {
  const out = [];
  const server = serverSpan(seen);
  if (!server) out.push(`the request's own span "${EXPECTED.serverSpan}"`);
  for (const name of EXPECTED.spans) {
    const span = seen.spans.find((s) => s.name === name && (!server || s.traceId === server.traceId));
    if (!span) out.push(`span "${name}"${seen.spans.some((s) => s.name === name) ? ' (it arrived, but outside the request\'s trace)' : ''}`);
  }
  for (const name of EXPECTED.metrics) if (!seen.metrics.has(name)) out.push(`metric "${name}"`);
  const gap = requestMetricGap(seen.requestPoints, seen.metrics.has(OLD_REQUEST_METRIC));
  if (gap) out.push(gap);
  return out;
}

// What is wrong with the request's duration metric, or null when a point in seconds carries the
// status the request answered with.
function requestMetricGap(points, oldNameSeen) {
  if (!EXPECTED.requestMetric) return null;
  const what = `metric "${EXPECTED.requestMetric}" (the request's duration, which the generated dashboards and alerts read)`;
  if (!points.length) {
    return what + (oldNameSeen
      ? `: the old HTTP name ${OLD_REQUEST_METRIC} arrived instead, so those dashboards stay empty. ` +
        "Set OTEL_SEMCONV_STABILITY_OPT_IN=http/dup where the service is deployed, and in the spec's env."
      : '');
  }
  if (!points.some((p) => p.unit === 's')) {
    return `${what}: recorded in "${points[0].unit}", not seconds, so the latency panels read the wrong series`;
  }
  if (!points.some((p) => p.unit === 's' && p.status === REQUEST.expectStatus)) {
    const had = [...new Set(points.map((p) => p.status))].join(', ');
    return `${what}: no point with ${STATUS_ATTR}=${REQUEST.expectStatus} (it had: ${had}), so the error rate cannot be counted`;
  }
  return null;
}

test(`${REQUEST.method} ${REQUEST.path} still emits its telemetry`, { timeout: TEST_TIMEOUT_MS }, async () => {
  START = prepareStart(START);
  const { server: receiver, seen } = await startReceiver();
  const port = await freePort();
  const env = {};
  for (const [key, value] of Object.entries(process.env)) {
    if (!key.startsWith('OTEL_EXPORTER_OTLP_')) env[key] = value;
  }
  Object.assign(env, FIXED_ENV, {
    [PORT_ENV]: String(port),
    OTEL_EXPORTER_OTLP_ENDPOINT: `http://127.0.0.1:${receiver.address().port}`,
    OTEL_EXPORTER_OTLP_PROTOCOL: 'http/json',
    OTEL_TRACES_EXPORTER: 'otlp',
    OTEL_METRICS_EXPORTER: 'otlp',
    OTEL_LOGS_EXPORTER: 'none',
    OTEL_BSP_SCHEDULE_DELAY: '200',
    OTEL_METRIC_EXPORT_INTERVAL: '500',
    OTEL_METRIC_EXPORT_TIMEOUT: '400',
  });
  let output = '';
  let exited = null;
  const child = spawn(process.execPath, START, { cwd: __dirname, env, stdio: ['ignore', 'pipe', 'pipe'] });
  child.stdout.on('data', (chunk) => { output += chunk; });
  child.stderr.on('data', (chunk) => { output += chunk; });
  child.on('exit', (code, signal) => { exited = { code, signal }; });
  const base = `http://127.0.0.1:${port}`;
  try {
    // Ready when it answers anything at all, even a 404.
    let up = false;
    for (let i = 0; i < 150 && !up && !exited; i++) {
      try { await fetch(base + '/'); up = true; } catch (err) { await sleep(100); }
    }
    assert.ok(up, `the service did not start with: node ${START.join(' ')} (${PORT_ENV}=${port}).\n${output.slice(-2000)}`);

    const init = { method: REQUEST.method };
    if (REQUEST.json !== undefined) {
      init.headers = { 'content-type': 'application/json' };
      init.body = JSON.stringify(REQUEST.json);
    }
    const res = await fetch(base + REQUEST.path, init);
    assert.strictEqual(res.status, REQUEST.expectStatus,
      `${REQUEST.method} ${REQUEST.path} answered ${res.status}, expected ${REQUEST.expectStatus}. This test needs that request to succeed before it can check the telemetry.`);
    await res.arrayBuffer();

    const deadline = Date.now() + WAIT_MS;
    while (missing(seen).length && Date.now() < deadline) await sleep(100);
    const gone = missing(seen);
    if (gone.length) {
      const nothing = seen.spans.length === 0 && seen.metrics.size === 0;
      assert.fail(
        `Missing telemetry for ${REQUEST.method} ${REQUEST.path}:\n  - ${gone.join('\n  - ')}\n` +
        (nothing
          ? `No telemetry arrived at all, so the start command probably no longer loads the OpenTelemetry bootstrap: node ${START.join(' ')}`
          : `Spans that did arrive: ${[...new Set(seen.spans.map((s) => s.name))].sort().join(', ') || '(none)'}\n` +
            `Metrics that did arrive: ${[...seen.metrics].sort().join(', ') || '(none)'}`)
      );
    }
  } finally {
    if (!exited) {
      child.kill('SIGTERM');
      await Promise.race([new Promise((resolve) => child.on('exit', resolve)), sleep(5000)]);
      if (!exited) child.kill('SIGKILL');
    }
    await new Promise((resolve) => receiver.close(resolve));
  }
});
"""
    request = {"method": req["method"], "path": req["path"], "expectStatus": req.get("expectStatus", 200)}
    if "json" in req:
        request["json"] = req["json"]
    fills = {"__START__": json.dumps(start), "__PORT_ENV__": json.dumps(spec.get("portEnv", "PORT")),
             "__BUILD__": json.dumps(spec.get("build")), "__START_SEARCH__": json.dumps(spec.get("startSearch")),
             "__FIXED_ENV__": json.dumps(spec.get("env", {})),
             "__REQUEST__": json.dumps(request), "__SERVER_SPAN__": json.dumps(spec["serverSpan"]),
             "__SPANS__": json.dumps(spans), "__METRICS__": json.dumps(metrics),
             "__START_SCRIPT__": json.dumps(spec.get("startScript")),
             "__REQUEST_METRIC__": json.dumps(REQUEST_METRIC if spec.get("requestMetric", True) else None),
             "__OLD_REQUEST_METRIC__": json.dumps(OLD_REQUEST_METRIC), "__STATUS_ATTR__": json.dumps(STATUS_ATTR)}
    return "\n".join(header) + "\n" + fill(body, fills)


def render_python(spec, spans, metrics, not_covered):
    req = spec["request"]
    module, attr = spec["app"].split(":")
    header = [
        f"# Telemetry test for {comment_text(spec['serviceName'])}: {MARKER} v{plugin_version()} (/otel-test)",
        "# Re-run /otel-test --force to regenerate. /otel-uninstrument removes this file.",
        "#",
        f"# What this protects: {req['method']} {comment_text(req['path'])} must keep producing the telemetry listed in",
        "# EXPECTED below. A refactor can rename a handler, drop a middleware or lose the line that",
        "# instruments the app without breaking any other test. The dashboards and alerts then go quiet",
        "# and nothing fails. This test fails instead, and says which span or metric is missing.",
        "#",
        f"# How it works: it imports the app the server runs ({comment_text(spec['app'])}) and calls it in this process,",
        "# with OpenTelemetry's in-memory exporter in place of the real one. No server is started,",
        "# nothing leaves the machine and no backend is needed.",
        "#",
        "# Run it: python -m unittest test_otel     (pytest runs it too: python -m pytest test_otel.py)",
        "# Run it in its own process: OpenTelemetry can be set up once per process, so a test that",
        "# imported the app earlier in the same run would leave this one with nothing to read.",
    ] + request_metric_lines(spec, "#") + env_lines(spec, "#") + not_covered_lines(not_covered, "#")
    body = r'''import importlib
import json
import os
import sys
import unittest

# The service's own bootstrap must not export anywhere during the test.
for _signal in ("TRACES", "METRICS", "LOGS"):
    os.environ[f"OTEL_{_signal}_EXPORTER"] = "none"
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

from opentelemetry import metrics, trace
from opentelemetry.sdk.metrics import MeterProvider
from opentelemetry.sdk.metrics.export import InMemoryMetricReader
from opentelemetry.sdk.trace import TracerProvider
from opentelemetry.sdk.trace.export import SimpleSpanProcessor
from opentelemetry.sdk.trace.export.in_memory_span_exporter import InMemorySpanExporter

APP = __APP__
BOOTSTRAP = __BOOTSTRAP__
INTERFACE = __INTERFACE__
# Fixed values the service needs before it answers (dummy test-only secrets, a base URL).
os.environ.update(__FIXED_ENV__)
REQUEST = json.loads(__REQUEST__)
EXPECTED = {
    "serverSpan": __SERVER_SPAN__,
    "spans": __SPANS__,
    "metrics": __METRICS__,
    # The request's duration metric, which the generated dashboards and alerts read (None: not checked).
    "requestMetric": __REQUEST_METRIC__,
}
OLD_REQUEST_METRIC = __OLD_REQUEST_METRIC__
STATUS_ATTR = __STATUS_ATTR__

_spans = InMemorySpanExporter()
_tracer_provider = TracerProvider()
_tracer_provider.add_span_processor(SimpleSpanProcessor(_spans))
trace.set_tracer_provider(_tracer_provider)
_reader = InMemoryMetricReader()
metrics.set_meter_provider(MeterProvider(metric_readers=[_reader]))

_app = getattr(importlib.import_module(APP[0]), APP[1])


def _body():
    return json.dumps(REQUEST["json"]).encode() if "json" in REQUEST else b""


def _call_asgi():
    import asyncio

    path, _, query = REQUEST["path"].partition("?")
    body = _body()
    headers = [(b"host", b"testserver")]
    if body:
        headers += [(b"content-type", b"application/json"), (b"content-length", str(len(body)).encode())]
    scope = {
        "type": "http", "asgi": {"version": "3.0"}, "http_version": "1.1", "method": REQUEST["method"],
        "scheme": "http", "path": path, "raw_path": path.encode(), "query_string": query.encode(),
        "root_path": "", "headers": headers, "client": ("127.0.0.1", 50000), "server": ("testserver", 80),
    }
    result = {}

    async def run():
        delivered = asyncio.Event()

        async def receive():
            if not delivered.is_set():
                delivered.set()
                return {"type": "http.request", "body": body, "more_body": False}
            await asyncio.sleep(3600)

        async def send(message):
            if message["type"] == "http.response.start":
                result["status"] = message["status"]

        await _app(scope, receive, send)

    asyncio.run(run())
    return result.get("status")


def _call_wsgi():
    import io
    from wsgiref.util import setup_testing_defaults

    path, _, query = REQUEST["path"].partition("?")
    body = _body()
    environ = {"REQUEST_METHOD": REQUEST["method"], "PATH_INFO": path, "QUERY_STRING": query,
               "wsgi.input": io.BytesIO(body), "CONTENT_LENGTH": str(len(body))}
    if body:
        environ["CONTENT_TYPE"] = "application/json"
    setup_testing_defaults(environ)
    result = {}

    def start_response(status, headers, exc_info=None):
        result["status"] = int(status.split()[0])

    chunks = _app(environ, start_response)
    try:
        for _ in chunks:
            pass
    finally:
        if hasattr(chunks, "close"):
            chunks.close()
    return result.get("status")


def _request_metric_gap(data, seen_metrics):
    """What is wrong with the request's duration metric, or None when a point in seconds carries
    the status the request answered with."""
    if not EXPECTED["requestMetric"]:
        return None
    points = [(m.unit, p.attributes.get(STATUS_ATTR))
              for rm in (data.resource_metrics if data else []) for sm in rm.scope_metrics
              for m in sm.metrics if m.name == EXPECTED["requestMetric"] for p in m.data.data_points]
    what = (f"metric \"{EXPECTED['requestMetric']}\" (the request's duration, which the generated "
            f"dashboards and alerts read)")
    if not points:
        if OLD_REQUEST_METRIC in seen_metrics:
            what += (f": the old HTTP name {OLD_REQUEST_METRIC} was recorded instead, so those dashboards "
                     f"stay empty. Set OTEL_SEMCONV_STABILITY_OPT_IN=http/dup where the service is deployed, "
                     f"and in the spec's env.")
        return what
    if not any(unit == "s" for unit, _ in points):
        return f"{what}: recorded in \"{points[0][0]}\", not seconds, so the latency panels read the wrong series"
    if not any(unit == "s" and status == REQUEST["expectStatus"] for unit, status in points):
        had = ", ".join(sorted({str(status) for _, status in points}))
        return (f"{what}: no point with {STATUS_ATTR}={REQUEST['expectStatus']} (it had: {had}), "
                f"so the error rate cannot be counted")
    return None


class TelemetryTest(unittest.TestCase):
    def test_request_still_emits_its_telemetry(self):
        self.assertIs(
            trace.get_tracer_provider(), _tracer_provider,
            "OpenTelemetry was already set up in this process before this test loaded, so its spans "
            "cannot be read here. Run this file in its own process: python -m unittest test_otel",
        )
        if BOOTSTRAP:
            # This test reads telemetry in memory, so it would still pass with the bootstrap gone,
            # while production exported nothing. Importing the app must import the bootstrap.
            self.assertIn(
                BOOTSTRAP, sys.modules,
                f"Importing {APP[0]} no longer imports the OpenTelemetry bootstrap ({BOOTSTRAP}), so the "
                f"running service would export no telemetry at all.",
            )
        status = (_call_asgi if INTERFACE == "asgi" else _call_wsgi)()
        what = f"{REQUEST['method']} {REQUEST['path']}"
        self.assertEqual(
            status, REQUEST["expectStatus"],
            f"{what} answered {status}, expected {REQUEST['expectStatus']}. This test needs that request "
            f"to succeed before it can check the telemetry.",
        )
        finished = _spans.get_finished_spans()
        server = next((s for s in finished
                       if s.name == EXPECTED["serverSpan"] and s.kind == trace.SpanKind.SERVER), None)
        missing = []
        if server is None:
            missing.append(f"the request's own span \"{EXPECTED['serverSpan']}\"")
        for name in EXPECTED["spans"]:
            named = [s for s in finished if s.name == name]
            if not any(server is None or s.context.trace_id == server.context.trace_id for s in named):
                missing.append(f"span \"{name}\"" + (" (it was made, but outside the request's trace)" if named else ""))
        data = _reader.get_metrics_data()
        seen_metrics = sorted({m.name for rm in (data.resource_metrics if data else [])
                               for sm in rm.scope_metrics for m in sm.metrics})
        missing += [f"metric \"{name}\"" for name in EXPECTED["metrics"] if name not in seen_metrics]
        gap = _request_metric_gap(data, seen_metrics)
        if gap:
            missing.append(gap)
        if missing:
            seen_spans = sorted({s.name for s in finished})
            hint = (
                "No telemetry was produced at all, so the app is probably no longer instrumented: check "
                "that the module the server runs still imports the bootstrap and instruments the app."
                if not seen_spans and not seen_metrics else
                f"Spans that were made: {', '.join(seen_spans) or '(none)'}\n"
                f"Metrics that were made: {', '.join(seen_metrics) or '(none)'}"
            )
            self.fail(f"Missing telemetry for {what}:\n  - " + "\n  - ".join(missing) + "\n" + hint)


if __name__ == "__main__":
    unittest.main()
'''
    request = {"method": req["method"], "path": req["path"], "expectStatus": req.get("expectStatus", 200)}
    if "json" in req:
        request["json"] = req["json"]
    fills = {"__APP__": json.dumps([module, attr]), "__INTERFACE__": json.dumps(spec["interface"]),
             "__BOOTSTRAP__": repr(spec.get("bootstrap")),
             "__FIXED_ENV__": repr(spec.get("env", {})),
             "__REQUEST__": repr(json.dumps(request)), "__SERVER_SPAN__": json.dumps(spec["serverSpan"]),
             "__SPANS__": json.dumps(spans), "__METRICS__": json.dumps(metrics),
             "__REQUEST_METRIC__": repr(REQUEST_METRIC if spec.get("requestMetric", True) else None),
             "__OLD_REQUEST_METRIC__": json.dumps(OLD_REQUEST_METRIC), "__STATUS_ATTR__": json.dumps(STATUS_ATTR)}
    return "\n".join(header) + "\n" + fill(body, fills)


def go_package(sdir, rel):
    """The package name the test must declare: the one the directory's Go files declare."""
    names = set()
    for f in sorted(os.listdir(sdir)):
        if f.endswith(".go") and not f.endswith("_test.go"):
            try:
                with open(os.path.join(sdir, f), encoding="utf-8") as fh:
                    m = re.search(r"(?m)^package\s+([A-Za-z_]\w*)\s*$", fh.read())
            except (OSError, UnicodeDecodeError):
                continue
            if m:
                names.add(m.group(1))
    need(names, f"{rel} has no Go source files: set `serviceRoot` to the directory of a Go package.")
    need(len(names) == 1, f"the Go files in {rel} declare more than one package ({', '.join(sorted(names))}).")
    return names.pop()


def go_str(v):
    """A Go string literal: every escape JSON writes (quote, backslash, newline, the 4-hex-digit
    unicode form) is valid Go too."""
    return json.dumps(v, ensure_ascii=True)


def go_strings(values):
    return "[]string{" + ", ".join(go_str(v) for v in values) + "}"


def render_go(spec, spans, metrics, not_covered, package):
    req = spec["request"]
    main_pkg = spec.get("mainPackage", ".")
    header = [
        f"// Telemetry test for {comment_text(spec['serviceName'])}: {MARKER} v{plugin_version()} (/otel-test)",
        "// Re-run /otel-test --force to regenerate. /otel-uninstrument removes this file.",
        "//",
        f"// What this protects: {req['method']} {comment_text(req['path'])} must keep producing the telemetry listed in",
        "// the expected values below. A refactor can rename a handler, drop the otelhttp wrapper or lose",
        "// the InitOtel call without breaking any other test. The dashboards and alerts then go quiet",
        "// and nothing fails. This test fails instead, and says which span or metric is missing.",
        "//",
        f"// How it works: it builds the service (go build {comment_text(main_pkg)}) and starts it on a free port, the",
        "// way production runs it, with the OpenTelemetry exporter pointed at a small OTLP/gRPC receiver",
        "// inside this test. Nothing leaves the machine and no backend is needed. It waits for the",
        "// telemetry while the service runs (short export intervals), so it does not depend on a flush",
        "// when the service stops.",
        "//",
        "// Run it: go test -run TestTelemetry .",
    ] + request_metric_lines(spec, "//") + env_lines(spec, "//") + not_covered_lines(not_covered, "//")
    body = r"""
package __PACKAGE__

import (
	"bytes"
	"context"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"testing"
	"time"

	collogs "go.opentelemetry.io/proto/otlp/collector/logs/v1"
	colmetrics "go.opentelemetry.io/proto/otlp/collector/metrics/v1"
	coltrace "go.opentelemetry.io/proto/otlp/collector/trace/v1"
	tracepb "go.opentelemetry.io/proto/otlp/trace/v1"
	"google.golang.org/grpc"
)

// The package `go build` makes the service from, relative to this file's directory.
const otelTestMainPackage = __MAIN_PACKAGE__

// The variable the service reads its port from.
const otelTestPortEnv = __PORT_ENV__

// Fixed values the service needs before it answers (dummy test-only secrets, a base URL).
var otelTestFixedEnv = map[string]string{__FIXED_ENV__}

var otelTestRequest = struct {
	Method, Path, JSON string
	ExpectStatus       int
}{__REQUEST__}

var otelTestExpected = struct {
	ServerSpan string
	Spans      []string
	Metrics    []string
	// The request's duration metric, which the generated dashboards and alerts read ("": not checked).
	RequestMetric string
}{__SERVER_SPAN__, __SPANS__, __METRICS__, __REQUEST_METRIC__}

const (
	otelTestOldRequestMetric = __OLD_REQUEST_METRIC__
	otelTestStatusAttr       = __STATUS_ATTR__
	otelTestWait             = 15 * time.Second
)

type otelTestSpan struct {
	name    string
	server  bool
	traceID string
}

type otelTestPoint struct {
	unit   string
	status int64
}

// otelTestSeen is what the receiver kept: every span's name, kind and trace, every metric's name,
// and the unit and status code of the request duration's points.
type otelTestSeen struct {
	mu            sync.Mutex
	spans         []otelTestSpan
	metrics       map[string]bool
	requestPoints []otelTestPoint
}

type otelTestTraces struct {
	coltrace.UnimplementedTraceServiceServer
	seen *otelTestSeen
}

func (r *otelTestTraces) Export(_ context.Context, req *coltrace.ExportTraceServiceRequest) (*coltrace.ExportTraceServiceResponse, error) {
	r.seen.mu.Lock()
	defer r.seen.mu.Unlock()
	for _, rs := range req.GetResourceSpans() {
		for _, ss := range rs.GetScopeSpans() {
			for _, s := range ss.GetSpans() {
				r.seen.spans = append(r.seen.spans, otelTestSpan{
					name: s.GetName(), server: s.GetKind() == tracepb.Span_SPAN_KIND_SERVER,
					traceID: fmt.Sprintf("%x", s.GetTraceId()),
				})
			}
		}
	}
	return &coltrace.ExportTraceServiceResponse{}, nil
}

type otelTestMetrics struct {
	colmetrics.UnimplementedMetricsServiceServer
	seen *otelTestSeen
}

func (r *otelTestMetrics) Export(_ context.Context, req *colmetrics.ExportMetricsServiceRequest) (*colmetrics.ExportMetricsServiceResponse, error) {
	r.seen.mu.Lock()
	defer r.seen.mu.Unlock()
	for _, rm := range req.GetResourceMetrics() {
		for _, sm := range rm.GetScopeMetrics() {
			for _, m := range sm.GetMetrics() {
				r.seen.metrics[m.GetName()] = true
				if m.GetName() != otelTestExpected.RequestMetric {
					continue
				}
				for _, p := range m.GetHistogram().GetDataPoints() {
					status := int64(-1)
					for _, a := range p.GetAttributes() {
						if a.GetKey() == otelTestStatusAttr {
							status = a.GetValue().GetIntValue()
						}
					}
					r.seen.requestPoints = append(r.seen.requestPoints, otelTestPoint{m.GetUnit(), status})
				}
			}
		}
	}
	return &colmetrics.ExportMetricsServiceResponse{}, nil
}

// Logs are accepted and dropped, so a service that also exports logs sees no errors.
type otelTestLogs struct {
	collogs.UnimplementedLogsServiceServer
}

func (otelTestLogs) Export(context.Context, *collogs.ExportLogsServiceRequest) (*collogs.ExportLogsServiceResponse, error) {
	return &collogs.ExportLogsServiceResponse{}, nil
}

// missing lists what has not arrived yet; empty when everything expected is there.
func (s *otelTestSeen) missing() []string {
	s.mu.Lock()
	defer s.mu.Unlock()
	var out []string
	var server *otelTestSpan
	for i := range s.spans {
		if s.spans[i].name == otelTestExpected.ServerSpan && s.spans[i].server {
			server = &s.spans[i]
			break
		}
	}
	if server == nil {
		out = append(out, fmt.Sprintf("the request's own span %q", otelTestExpected.ServerSpan))
	}
	for _, name := range otelTestExpected.Spans {
		found, elsewhere := false, false
		for _, sp := range s.spans {
			if sp.name != name {
				continue
			}
			if server == nil || sp.traceID == server.traceID {
				found = true
			} else {
				elsewhere = true
			}
		}
		if !found {
			msg := fmt.Sprintf("span %q", name)
			if elsewhere {
				msg += " (it arrived, but outside the request's trace)"
			}
			out = append(out, msg)
		}
	}
	for _, name := range otelTestExpected.Metrics {
		if !s.metrics[name] {
			out = append(out, fmt.Sprintf("metric %q", name))
		}
	}
	if gap := s.requestMetricGap(); gap != "" {
		out = append(out, gap)
	}
	return out
}

// requestMetricGap says what is wrong with the request's duration metric, or "" when a point in
// seconds carries the status the request answered with.
func (s *otelTestSeen) requestMetricGap() string {
	if otelTestExpected.RequestMetric == "" {
		return ""
	}
	what := fmt.Sprintf("metric %q (the request's duration, which the generated dashboards and alerts read)", otelTestExpected.RequestMetric)
	if len(s.requestPoints) == 0 {
		if s.metrics[otelTestOldRequestMetric] {
			return what + ": the old HTTP name " + otelTestOldRequestMetric + " arrived instead, so those dashboards stay empty"
		}
		return what
	}
	seconds, status := false, false
	var had []string
	for _, p := range s.requestPoints {
		had = append(had, fmt.Sprint(p.status))
		if p.unit == "s" {
			seconds = true
			if p.status == int64(otelTestRequest.ExpectStatus) {
				status = true
			}
		}
	}
	if !seconds {
		return fmt.Sprintf("%s: recorded in %q, not seconds, so the latency panels read the wrong series", what, s.requestPoints[0].unit)
	}
	if !status {
		return fmt.Sprintf("%s: no point with %s=%d (it had: %s), so the error rate cannot be counted",
			what, otelTestStatusAttr, otelTestRequest.ExpectStatus, strings.Join(had, ", "))
	}
	return ""
}

func (s *otelTestSeen) arrived() (spans, metrics []string) {
	s.mu.Lock()
	defer s.mu.Unlock()
	names := map[string]bool{}
	for _, sp := range s.spans {
		names[sp.name] = true
	}
	for n := range names {
		spans = append(spans, n)
	}
	for n := range s.metrics {
		metrics = append(metrics, n)
	}
	sort.Strings(spans)
	sort.Strings(metrics)
	return spans, metrics
}

func otelTestFreePort(t *testing.T) int {
	t.Helper()
	l, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("no free port: %v", err)
	}
	defer l.Close()
	return l.Addr().(*net.TCPAddr).Port
}

func TestTelemetry(t *testing.T) {
	what := otelTestRequest.Method + " " + otelTestRequest.Path

	// Build the service the way it ships.
	bin := filepath.Join(t.TempDir(), "service")
	build := exec.Command("go", "build", "-o", bin, otelTestMainPackage)
	if out, err := build.CombinedOutput(); err != nil {
		t.Fatalf("go build %s failed: %v\n%s", otelTestMainPackage, err, out)
	}

	// The receiver.
	seen := &otelTestSeen{metrics: map[string]bool{}}
	lis, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("no port for the receiver: %v", err)
	}
	srv := grpc.NewServer()
	coltrace.RegisterTraceServiceServer(srv, &otelTestTraces{seen: seen})
	colmetrics.RegisterMetricsServiceServer(srv, &otelTestMetrics{seen: seen})
	collogs.RegisterLogsServiceServer(srv, otelTestLogs{})
	go srv.Serve(lis)
	defer srv.Stop()

	// The service, with OTLP pointed at the receiver and short export intervals.
	port := otelTestFreePort(t)
	var env []string
	for _, kv := range os.Environ() {
		if !strings.HasPrefix(kv, "OTEL_") {
			env = append(env, kv)
		}
	}
	for k, v := range otelTestFixedEnv {
		env = append(env, k+"="+v)
	}
	env = append(env,
		fmt.Sprintf("%s=%d", otelTestPortEnv, port),
		"OTEL_EXPORTER_OTLP_ENDPOINT=http://"+lis.Addr().String(),
		"OTEL_EXPORTER_OTLP_PROTOCOL=grpc",
		"OTEL_BSP_SCHEDULE_DELAY=200",
		"OTEL_METRIC_EXPORT_INTERVAL=500",
		"OTEL_METRIC_EXPORT_TIMEOUT=400",
	)
	var output bytes.Buffer
	cmd := exec.Command(bin)
	cmd.Env = env
	cmd.Stdout, cmd.Stderr = &output, &output
	if err := cmd.Start(); err != nil {
		t.Fatalf("the service did not start: %v", err)
	}
	exited := make(chan struct{})
	go func() { cmd.Wait(); close(exited) }()
	defer func() {
		select {
		case <-exited:
		default:
			cmd.Process.Kill()
			<-exited
		}
	}()

	// Ready when it answers anything at all, even a 404.
	base := fmt.Sprintf("http://127.0.0.1:%d", port)
	client := &http.Client{Timeout: 5 * time.Second}
	up := false
	for i := 0; i < 150 && !up; i++ {
		select {
		case <-exited:
			t.Fatalf("the service exited before it answered (%s=%d).\n%s", otelTestPortEnv, port, output.String())
		default:
		}
		if res, err := client.Get(base + "/"); err == nil {
			res.Body.Close()
			up = true
		} else {
			time.Sleep(100 * time.Millisecond)
		}
	}
	if !up {
		t.Fatalf("the service did not answer on %s=%d.\n%s", otelTestPortEnv, port, output.String())
	}

	var body io.Reader
	if otelTestRequest.JSON != "" {
		body = strings.NewReader(otelTestRequest.JSON)
	}
	req, err := http.NewRequest(otelTestRequest.Method, base+otelTestRequest.Path, body)
	if err != nil {
		t.Fatal(err)
	}
	if body != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	res, err := client.Do(req)
	if err != nil {
		t.Fatalf("%s failed: %v", what, err)
	}
	io.Copy(io.Discard, res.Body)
	res.Body.Close()
	if res.StatusCode != otelTestRequest.ExpectStatus {
		t.Fatalf("%s answered %d, expected %d. This test needs that request to succeed before it can check the telemetry.",
			what, res.StatusCode, otelTestRequest.ExpectStatus)
	}

	deadline := time.Now().Add(otelTestWait)
	for len(seen.missing()) > 0 && time.Now().Before(deadline) {
		time.Sleep(100 * time.Millisecond)
	}
	if gone := seen.missing(); len(gone) > 0 {
		spans, metrics := seen.arrived()
		hint := "No telemetry arrived at all, so the service probably no longer calls InitOtel (or no longer wraps its handler with otelhttp)."
		if len(spans)+len(metrics) > 0 {
			hint = "Spans that did arrive: " + otelTestOrNone(spans) + "\nMetrics that did arrive: " + otelTestOrNone(metrics)
		}
		t.Fatalf("Missing telemetry for %s:\n  - %s\n%s", what, strings.Join(gone, "\n  - "), hint)
	}
}

func otelTestOrNone(names []string) string {
	if len(names) == 0 {
		return "(none)"
	}
	return strings.Join(names, ", ")
}
"""
    env = spec.get("env", {})
    fixed = ", ".join(f"{go_str(k)}: {go_str(env[k])}" for k in sorted(env))
    body_json = json.dumps(req["json"]) if "json" in req else ""
    request = f"{go_str(req['method'])}, {go_str(req['path'])}, {go_str(body_json)}, {req.get('expectStatus', 200)}"
    fills = {"__PACKAGE__": package, "__MAIN_PACKAGE__": go_str(main_pkg),
             "__PORT_ENV__": go_str(spec.get("portEnv", "PORT")), "__FIXED_ENV__": fixed,
             "__REQUEST__": request, "__SERVER_SPAN__": go_str(spec["serverSpan"]),
             "__SPANS__": go_strings(spans), "__METRICS__": go_strings(metrics),
             "__REQUEST_METRIC__": go_str(REQUEST_METRIC if spec.get("requestMetric", True) else ""),
             "__OLD_REQUEST_METRIC__": go_str(OLD_REQUEST_METRIC), "__STATUS_ATTR__": go_str(STATUS_ATTR)}
    return "\n".join(header) + "\n" + fill(body, fills)


def java_str(v):
    """A Java string literal. JSON's escapes are Java's too; ensure_ascii writes every other
    character in the 4-hex-digit form, which javac reads before it parses, so only characters that
    are safe inside a literal are written that way (json.dumps writes quote, backslash, CR and LF
    with their short escapes)."""
    return json.dumps(v, ensure_ascii=True)


def java_strings(values):
    return "Arrays.<String>asList(" + ", ".join(java_str(v) for v in values) + ")"


def render_java(spec, spans, metrics, not_covered):
    req = spec["request"]
    agent = spec.get("agentJar", "opentelemetry-javaagent.jar")
    header = [
        f"// Telemetry test for {comment_text(spec['serviceName'])}: {MARKER} v{plugin_version()} (/otel-test)",
        "// Re-run /otel-test --force to regenerate. /otel-uninstrument removes this file.",
        "//",
        f"// What this protects: {req['method']} {comment_text(req['path'])} must keep producing the telemetry listed in",
        "// the expected values below. A refactor can rename a handler, drop an @WithSpan or lose the",
        "// -javaagent flag without breaking any other test. The dashboards and alerts then go quiet",
        "// and nothing fails. This test fails instead, and says which span or metric is missing.",
        "//",
        f"// How it works: it starts the service ({comment_text(spec['mainClass'])}) under the OpenTelemetry Java agent",
        f"// ({comment_text(agent)}) on a free port, with this test's classpath minus the test classes, so",
        "// run the build's test task and it has the compiled service. The agent writes what it would",
        "// export as OTLP JSON to a log file this test reads. Nothing leaves the machine and no backend",
        "// is needed. It waits for the telemetry while the service runs (short export intervals).",
        "//",
        "// Run it: mvn test -Dtest=OtelTelemetryTest   or   gradle test --tests OtelTelemetryTest",
        "// The agent jar must be there first (the curl line in /otel-instrument's summary), or",
        "// OTEL_TEST_JAVA_AGENT must name it.",
    ] + request_metric_lines(spec, "//") + env_lines(spec, "//") + not_covered_lines(not_covered, "//")
    package = java_package(spec)
    body = (f"package {package};\n" if package else "") + r"""
import java.io.ByteArrayOutputStream;
import java.io.File;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.io.RandomAccessFile;
import java.net.InetSocketAddress;
import java.net.ServerSocket;
import java.net.Socket;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.HashMap;
import java.util.Iterator;
import java.util.List;
import java.util.Map;
import java.util.TreeSet;
import java.util.concurrent.TimeUnit;

import org.junit.jupiter.api.Assertions;
import org.junit.jupiter.api.Test;

class OtelTelemetryTest {
    // The class with the service's main method, started under the agent.
    static final String MAIN_CLASS = __MAIN_CLASS__;
    // The agent jar, relative to the service's directory (where Maven and Gradle run tests).
    static final String AGENT_JAR = __AGENT_JAR__;
    // The variable the service reads its port from.
    static final String PORT_ENV = __PORT_ENV__;
    static final String SERVICE_NAME = __SERVICE_NAME__;
    // Fixed values the service needs before it answers (dummy test-only secrets, a base URL).
    static final String[][] FIXED_ENV = {__FIXED_ENV__};

    static final String METHOD = __METHOD__;
    static final String PATH = __PATH__;
    static final String JSON_BODY = __JSON__;
    static final int EXPECT_STATUS = __EXPECT_STATUS__;

    static final String SERVER_SPAN = __SERVER_SPAN__;
    static final List<String> SPANS = __SPANS__;
    static final List<String> METRICS = __METRICS__;
    // The request's duration metric, which the generated dashboards and alerts read ("": not checked).
    static final String REQUEST_METRIC = __REQUEST_METRIC__;
    static final String OLD_REQUEST_METRIC = __OLD_REQUEST_METRIC__;
    static final String STATUS_ATTR = __STATUS_ATTR__;

    static final long START_WAIT_MS = 90000;
    static final long TELEMETRY_WAIT_MS = 15000;
    // How the agent's logging exporter marks the lines it writes.
    static final String SPAN_LINE = "OtlpJsonLoggingSpanExporter - ";
    static final String METRIC_LINE = "OtlpJsonLoggingMetricExporter - ";

    // What arrived: every span's name, whether it is a server span, and its trace; every metric's
    // name; and the unit and status code of each point of the request's duration metric.
    final List<String[]> spans = new ArrayList<String[]>();
    final TreeSet<String> metrics = new TreeSet<String>();
    final List<String[]> requestPoints = new ArrayList<String[]>();

    @Test
    void telemetry() throws Exception {
        String what = METHOD + " " + PATH;
        String override = System.getenv("OTEL_TEST_JAVA_AGENT");
        File agent = new File(override != null && !override.isEmpty() ? override : AGENT_JAR).getAbsoluteFile();
        if (!agent.isFile()) {
            Assertions.fail("The OpenTelemetry Java agent is not at " + agent + ". Download it there (the curl line in "
                + "/otel-instrument's summary) or set OTEL_TEST_JAVA_AGENT to its path. Without it the service "
                + "produces no telemetry, which is what this test checks.");
        }
        File dir = Files.createTempDirectory("otel-test").toFile();
        File agentLog = new File(dir, "agent.log");
        File out = new File(dir, "service.out");
        File err = new File(dir, "service.err");
        int port = freePort();

        String javaBin = new File(new File(System.getProperty("java.home"), "bin"),
            File.separatorChar == '\\' ? "java.exe" : "java").getPath();
        List<String> cmd = new ArrayList<String>();
        cmd.add(javaBin);
        // The agent's own log, where its logging exporter writes, goes to a file of its own.
        cmd.add("-Dio.opentelemetry.javaagent.slf4j.simpleLogger.logFile=" + agentLog.getPath());
        cmd.add("-javaagent:" + agent.getPath());
        cmd.add(MAIN_CLASS);
        ProcessBuilder pb = new ProcessBuilder(cmd).directory(new File(".").getAbsoluteFile());
        Map<String, String> env = pb.environment();
        // The developer's own OTel settings, and JVM options that could attach a second agent, stay out.
        for (Iterator<String> it = env.keySet().iterator(); it.hasNext();) {
            String k = it.next();
            if (k.startsWith("OTEL_") || k.equals("JAVA_TOOL_OPTIONS") || k.equals("JDK_JAVA_OPTIONS")
                    || k.equals("_JAVA_OPTIONS")) {
                it.remove();
            }
        }
        for (String[] kv : FIXED_ENV) {
            env.put(kv[0], kv[1]);
        }
        env.put("CLASSPATH", serviceClasspath());
        env.put(PORT_ENV, Integer.toString(port));
        env.put("OTEL_SERVICE_NAME", SERVICE_NAME);
        env.put("OTEL_TRACES_EXPORTER", "logging-otlp");
        env.put("OTEL_METRICS_EXPORTER", "logging-otlp");
        env.put("OTEL_LOGS_EXPORTER", "none");
        env.put("OTEL_JAVAAGENT_LOGGING", "simple");
        env.put("OTEL_BSP_SCHEDULE_DELAY", "200");
        env.put("OTEL_METRIC_EXPORT_INTERVAL", "500");
        pb.redirectOutput(out).redirectError(err);
        Process service = pb.start();
        try {
            // Ready when it answers anything at all, even a 404.
            long until = System.currentTimeMillis() + START_WAIT_MS;
            boolean up = false;
            while (!up && System.currentTimeMillis() < until) {
                if (!service.isAlive()) {
                    Assertions.fail("The service exited before it answered (" + PORT_ENV + "=" + port + ").\n"
                        + tail(out) + tail(err));
                }
                try {
                    send(port, "GET", "/", "");
                    up = true;
                } catch (IOException notYet) {
                    Thread.sleep(200);
                }
            }
            if (!up) {
                Assertions.fail("The service did not answer on " + PORT_ENV + "=" + port + ".\n" + tail(out) + tail(err));
            }

            int status = send(port, METHOD, PATH, JSON_BODY);
            if (status != EXPECT_STATUS) {
                Assertions.fail(what + " answered " + status + ", expected " + EXPECT_STATUS
                    + ". This test needs that request to succeed before it can check the telemetry.");
            }

            // Read what the agent exported while the service runs, until everything expected is there.
            Tail[] logs = {new Tail(agentLog), new Tail(err)};
            List<String> gone = missing();
            long deadline = System.currentTimeMillis() + TELEMETRY_WAIT_MS;
            while (!gone.isEmpty() && System.currentTimeMillis() < deadline) {
                Thread.sleep(100);
                for (Tail t : logs) {
                    for (String line : t.lines()) {
                        take(line);
                    }
                }
                gone = missing();
            }
            if (!gone.isEmpty()) {
                TreeSet<String> names = new TreeSet<String>();
                for (String[] s : spans) {
                    names.add(s[0]);
                }
                String hint = "No telemetry arrived at all, so the agent did not start or exported nothing.\n" + tail(err);
                if (!names.isEmpty() || !metrics.isEmpty()) {
                    hint = "Spans that did arrive: " + orNone(names) + "\nMetrics that did arrive: " + orNone(metrics);
                }
                Assertions.fail("Missing telemetry for " + what + ":\n  - " + String.join("\n  - ", gone) + "\n" + hint);
            }
        } finally {
            service.destroy();
            if (!service.waitFor(10, TimeUnit.SECONDS)) {
                service.destroyForcibly().waitFor();
            }
            for (File f : new File[] {agentLog, out, err, dir}) {
                f.delete();
            }
        }
    }

    // missing lists what has not arrived yet; empty when everything expected is there.
    List<String> missing() {
        List<String> out = new ArrayList<String>();
        String serverTrace = null;
        for (String[] s : spans) {
            if (s[0].equals(SERVER_SPAN) && s[1].equals("server")) {
                serverTrace = s[2];
                break;
            }
        }
        if (serverTrace == null) {
            out.add("the request's own span \"" + SERVER_SPAN + "\"");
        }
        for (String name : SPANS) {
            boolean found = false;
            boolean elsewhere = false;
            for (String[] s : spans) {
                if (!s[0].equals(name)) {
                    continue;
                }
                if (serverTrace == null || s[2].equals(serverTrace)) {
                    found = true;
                } else {
                    elsewhere = true;
                }
            }
            if (!found) {
                out.add("span \"" + name + "\"" + (elsewhere ? " (it arrived, but outside the request's trace)" : ""));
            }
        }
        for (String name : METRICS) {
            if (!metrics.contains(name)) {
                out.add("metric \"" + name + "\"");
            }
        }
        String gap = requestMetricGap();
        if (gap != null) {
            out.add(gap);
        }
        return out;
    }

    // requestMetricGap says what is wrong with the request's duration metric, or null when a point
    // in seconds carries the status the request answered with.
    String requestMetricGap() {
        if (REQUEST_METRIC.isEmpty()) {
            return null;
        }
        String what = "metric \"" + REQUEST_METRIC + "\" (the request's duration, which the generated dashboards and alerts read)";
        if (requestPoints.isEmpty()) {
            if (metrics.contains(OLD_REQUEST_METRIC)) {
                return what + ": the old HTTP name " + OLD_REQUEST_METRIC + " arrived instead, so those dashboards stay empty";
            }
            return what;
        }
        boolean seconds = false;
        boolean status = false;
        List<String> had = new ArrayList<String>();
        for (String[] p : requestPoints) {
            had.add(p[1]);
            if (p[0].equals("s")) {
                seconds = true;
                if (p[1].equals(Integer.toString(EXPECT_STATUS))) {
                    status = true;
                }
            }
        }
        if (!seconds) {
            return what + ": recorded in \"" + requestPoints.get(0)[0] + "\", not seconds, so the latency panels read the wrong series";
        }
        if (!status) {
            return what + ": no point with " + STATUS_ATTR + "=" + EXPECT_STATUS + " (it had: " + String.join(", ", had)
                + "), so the error rate cannot be counted";
        }
        return null;
    }

    // take reads one line the agent wrote; anything that is not an export of its logging exporter is skipped.
    void take(String line) {
        boolean isSpans = line.contains(SPAN_LINE);
        if (!isSpans && !line.contains(METRIC_LINE)) {
            return;
        }
        String mark = isSpans ? SPAN_LINE : METRIC_LINE;
        Object doc;
        try {
            doc = new Json(line.substring(line.indexOf(mark) + mark.length())).value();
        } catch (RuntimeException notJson) {
            return;
        }
        if (isSpans) {
            for (Object scope : list(doc, "scopeSpans")) {
                for (Object s : list(scope, "spans")) {
                    String kind = String.valueOf(get(s, "kind"));
                    boolean server = kind.equals("2") || kind.equals("SPAN_KIND_SERVER");
                    spans.add(new String[] {String.valueOf(get(s, "name")), server ? "server" : "",
                        String.valueOf(get(s, "traceId"))});
                }
            }
            return;
        }
        for (Object scope : list(doc, "scopeMetrics")) {
            for (Object m : list(scope, "metrics")) {
                String name = String.valueOf(get(m, "name"));
                metrics.add(name);
                if (!name.equals(REQUEST_METRIC)) {
                    continue;
                }
                for (Object p : list(get(m, "histogram"), "dataPoints")) {
                    String status = "-1";
                    for (Object a : list(p, "attributes")) {
                        if (STATUS_ATTR.equals(get(a, "key"))) {
                            status = String.valueOf(get(get(a, "value"), "intValue"));
                        }
                    }
                    Object unit = get(m, "unit");
                    requestPoints.add(new String[] {unit == null ? "" : unit.toString(), status});
                }
            }
        }
    }

    static Object get(Object map, String key) {
        return map instanceof Map ? ((Map<?, ?>) map).get(key) : null;
    }

    static List<?> list(Object map, String key) {
        Object v = get(map, key);
        return v instanceof List ? (List<?>) v : new ArrayList<Object>();
    }

    // The classpath the build gave this test, without the test's own classes and resources, so the
    // service runs its own configuration and not the test's.
    String serviceClasspath() throws Exception {
        String cp = System.getProperty("surefire.test.class.path");
        if (cp == null || cp.isEmpty()) {
            cp = System.getProperty("java.class.path");
        }
        File self = new File(OtelTelemetryTest.class.getProtectionDomain().getCodeSource().getLocation().toURI());
        List<File> skip = new ArrayList<File>();
        skip.add(self.getAbsoluteFile());
        // Gradle keeps test resources apart: build/classes/java/test and build/resources/test.
        if (self.getName().equals("test") && self.getParentFile() != null && self.getParentFile().getParentFile() != null) {
            File build = self.getParentFile().getParentFile().getParentFile();
            if (build != null) {
                skip.add(new File(new File(build, "resources"), "test").getAbsoluteFile());
            }
        }
        StringBuilder keep = new StringBuilder();
        for (String entry : cp.split(File.pathSeparator)) {
            if (entry.isEmpty() || skip.contains(new File(entry).getAbsoluteFile())) {
                continue;
            }
            keep.append(keep.length() == 0 ? "" : File.pathSeparator).append(entry);
        }
        return keep.toString();
    }

    static int freePort() throws IOException {
        ServerSocket s = new ServerSocket(0);
        try {
            return s.getLocalPort();
        } finally {
            s.close();
        }
    }

    // send makes one HTTP/1.1 request and returns the status code; any method, no client library.
    static int send(int port, String method, String path, String json) throws IOException {
        Socket s = new Socket();
        try {
            s.connect(new InetSocketAddress("127.0.0.1", port), 2000);
            s.setSoTimeout(30000);
            byte[] body = json.getBytes(StandardCharsets.UTF_8);
            StringBuilder head = new StringBuilder();
            head.append(method).append(' ').append(path).append(" HTTP/1.1\r\n")
                .append("Host: 127.0.0.1:").append(port).append("\r\n")
                .append("Accept: application/json, text/plain, text/html\r\n")
                .append("Connection: close\r\n");
            if (!json.isEmpty()) {
                head.append("Content-Type: application/json\r\n");
            }
            if (!json.isEmpty() || !method.equals("GET")) {
                head.append("Content-Length: ").append(body.length).append("\r\n");
            }
            head.append("\r\n");
            OutputStream o = s.getOutputStream();
            o.write(head.toString().getBytes(StandardCharsets.ISO_8859_1));
            o.write(body);
            o.flush();
            InputStream in = s.getInputStream();
            ByteArrayOutputStream answer = new ByteArrayOutputStream();
            byte[] buf = new byte[8192];
            for (int n; (n = in.read(buf)) != -1;) {
                answer.write(buf, 0, n);
            }
            String first = new String(answer.toByteArray(), StandardCharsets.ISO_8859_1).split("\r\n", 2)[0];
            String[] parts = first.split(" ");
            if (!first.startsWith("HTTP/") || parts.length < 2) {
                throw new IOException("not an HTTP answer: " + first);
            }
            return Integer.parseInt(parts[1]);
        } finally {
            s.close();
        }
    }

    static String tail(File f) {
        try {
            List<String> lines = Files.readAllLines(f.toPath(), StandardCharsets.UTF_8);
            return String.join("\n", lines.subList(Math.max(0, lines.size() - 40), lines.size())) + "\n";
        } catch (IOException | RuntimeException e) {
            return "";
        }
    }

    static String orNone(TreeSet<String> names) {
        return names.isEmpty() ? "(none)" : String.join(", ", names);
    }

    // Tail hands out the complete lines a file gained since the last call.
    static final class Tail {
        final File file;
        long pos;
        final ByteArrayOutputStream pending = new ByteArrayOutputStream();

        Tail(File file) {
            this.file = file;
        }

        List<String> lines() throws IOException {
            List<String> out = new ArrayList<String>();
            if (!file.isFile() || file.length() <= pos) {
                return out;
            }
            RandomAccessFile r = new RandomAccessFile(file, "r");
            try {
                byte[] b = new byte[(int) (r.length() - pos)];
                r.seek(pos);
                r.readFully(b);
                pos += b.length;
                for (byte x : b) {
                    if (x == '\n') {
                        out.add(new String(pending.toByteArray(), StandardCharsets.UTF_8));
                        pending.reset();
                    } else {
                        pending.write(x);
                    }
                }
            } finally {
                r.close();
            }
            return out;
        }
    }

    // Json reads one JSON value: objects as maps, arrays as lists, numbers as their text.
    static final class Json {
        final String s;
        int i;

        Json(String s) {
            this.s = s;
        }

        Object value() {
            space();
            char c = s.charAt(i);
            if (c == '{') {
                i++;
                Map<String, Object> m = new HashMap<String, Object>();
                space();
                if (s.charAt(i) == '}') {
                    i++;
                    return m;
                }
                while (true) {
                    space();
                    String k = string();
                    space();
                    expect(':');
                    m.put(k, value());
                    space();
                    if (s.charAt(i) == ',') {
                        i++;
                        continue;
                    }
                    expect('}');
                    return m;
                }
            }
            if (c == '[') {
                i++;
                List<Object> l = new ArrayList<Object>();
                space();
                if (s.charAt(i) == ']') {
                    i++;
                    return l;
                }
                while (true) {
                    l.add(value());
                    space();
                    if (s.charAt(i) == ',') {
                        i++;
                        continue;
                    }
                    expect(']');
                    return l;
                }
            }
            if (c == '"') {
                return string();
            }
            for (String word : new String[] {"true", "false", "null"}) {
                if (s.startsWith(word, i)) {
                    i += word.length();
                    return word.equals("null") ? null : Boolean.valueOf(word);
                }
            }
            int start = i;
            while (i < s.length() && "+-0123456789.eE".indexOf(s.charAt(i)) >= 0) {
                i++;
            }
            if (i == start) {
                throw new IllegalArgumentException("not JSON at " + i);
            }
            return s.substring(start, i);
        }

        String string() {
            expect('"');
            StringBuilder b = new StringBuilder();
            while (true) {
                char c = s.charAt(i++);
                if (c == '"') {
                    return b.toString();
                }
                if (c != '\\') {
                    b.append(c);
                    continue;
                }
                char e = s.charAt(i++);
                switch (e) {
                    case 'n': b.append('\n'); break;
                    case 't': b.append('\t'); break;
                    case 'r': b.append('\r'); break;
                    case 'b': b.append('\b'); break;
                    case 'f': b.append('\f'); break;
                    case 'u': b.append((char) Integer.parseInt(s.substring(i, i + 4), 16)); i += 4; break;
                    default: b.append(e);
                }
            }
        }

        void space() {
            while (i < s.length() && Character.isWhitespace(s.charAt(i))) {
                i++;
            }
        }

        void expect(char c) {
            if (i >= s.length() || s.charAt(i) != c) {
                throw new IllegalArgumentException("expected " + c + " at " + i);
            }
            i++;
        }
    }
}
"""
    env = spec.get("env", {})
    fixed = ", ".join(f"{{{java_str(k)}, {java_str(env[k])}}}" for k in sorted(env))
    fills = {"__MAIN_CLASS__": java_str(spec["mainClass"]), "__AGENT_JAR__": java_str(agent),
             "__PORT_ENV__": java_str(spec["portEnv"]), "__SERVICE_NAME__": java_str(spec["serviceName"]),
             "__FIXED_ENV__": fixed, "__METHOD__": java_str(req["method"]), "__PATH__": java_str(req["path"]),
             "__JSON__": java_str(json.dumps(req["json"]) if "json" in req else ""),
             "__EXPECT_STATUS__": str(req.get("expectStatus", 200)),
             "__SERVER_SPAN__": java_str(spec["serverSpan"]),
             "__SPANS__": java_strings(spans), "__METRICS__": java_strings(metrics),
             "__REQUEST_METRIC__": java_str(REQUEST_METRIC if spec.get("requestMetric", True) else ""),
             "__OLD_REQUEST_METRIC__": java_str(OLD_REQUEST_METRIC), "__STATUS_ATTR__": java_str(STATUS_ATTR)}
    return "\n".join(header) + "\n" + fill(body, fills)


def load_spec(arg):
    try:
        text = sys.stdin.read() if arg == "-" else open(arg, encoding="utf-8").read()
        return json.loads(text)
    except OSError as e:
        raise Refused(f"can't read the spec: {e}")
    except ValueError as e:
        raise Refused(f"the spec is not valid JSON ({e}).")


def target(root, spec, lang):
    base = os.path.realpath(root)
    sdir = os.path.realpath(os.path.join(base, spec["serviceRoot"]))
    need((sdir == base or sdir.startswith(base + os.sep)) and os.path.isdir(sdir),
         f"`serviceRoot` {spec['serviceRoot']!r} is not a directory under {base}.")
    full = os.path.join(sdir, FILE_NAMES[lang])
    if lang == "java":
        pkg = java_package(spec)
        full = os.path.join(sdir, "src", "test", "java", *(pkg.split(".") if pkg else []), FILE_NAMES[lang])
        for d in java_dirs(sdir, full):
            need(not os.path.islink(d), f"{os.path.relpath(d, base)} is a symbolic link; not written.")
    need(not os.path.islink(full), f"{os.path.relpath(full, base)} is a symbolic link; not written.")
    return base, sdir, full


def java_package(spec):
    return spec["mainClass"].rpartition(".")[0]


def java_dirs(sdir, full):
    """The directories between the service directory and the Java test, outermost first."""
    out, d = [], os.path.dirname(full)
    while d != sdir and d.startswith(sdir + os.sep):
        out.insert(0, d)
        d = os.path.dirname(d)
    return out


def java_build_file(sdir, rel):
    """The service's build file, and whether it runs JUnit Jupiter tests."""
    for name in ("pom.xml", "build.gradle.kts", "build.gradle"):
        path = os.path.join(sdir, name)
        if os.path.isfile(path):
            with open(path, encoding="utf-8", errors="replace") as f:
                text = f.read()
            return name, any(m in text for m in JUNIT_MARKS)
    raise Refused(f"{rel} has no pom.xml, build.gradle or build.gradle.kts: set `serviceRoot` to the directory "
                  f"of the service's Maven or Gradle build.")


def write_atomically(path, text):
    fd, tmp = tempfile.mkstemp(prefix=".otel-test.", suffix=".tmp", dir=os.path.dirname(path))
    try:
        with os.fdopen(fd, "w", encoding="utf-8", newline="") as f:
            f.write(text)
        os.chmod(tmp, 0o644)
        os.replace(tmp, path)
    except BaseException:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise


def cmd_render(args):
    spec = load_spec(args.spec)
    lang, spans, metrics, not_covered = check_spec(spec)
    base, sdir, full = target(args.root, spec, lang)
    rel = os.path.relpath(full, base)
    if lang == "nodejs":
        if spec.get("startScript"):
            try:
                with open(os.path.join(sdir, "package.json"), encoding="utf-8") as f:
                    declared = (json.load(f).get("scripts") or {}).get(spec["startScript"])
            except (OSError, ValueError):
                declared = None
            need(isinstance(declared, str) and declared.split() == ["node"] + spec["start"],
                 f"package.json \"scripts.{spec['startScript']}\" is {declared!r}, not `node {' '.join(spec['start'])}`; "
                 f"make `start` match it, or drop `startScript`.")
        if not spec.get("startSearch"):  # a searched entry is built later, so it need not exist yet
            script = next((a for a in spec["start"] if not a.startswith("-") and a.endswith((".js", ".cjs", ".mjs"))
                           and os.path.isfile(os.path.join(sdir, a))), None)
            need(script, f"none of the `start` arguments is a script that exists under {spec['serviceRoot']}.")
    elif lang == "java":
        build_file, junit = java_build_file(sdir, spec["serviceRoot"])
        need(junit, f"{spec['serviceRoot']}/{build_file} names neither junit-jupiter nor spring-boot-starter-test, so "
                    f"its build does not run JUnit 5 tests: add org.junit.jupiter:junit-jupiter in the test scope "
                    f"(testImplementation for Gradle, with useJUnitPlatform()) first.")
        main_src = os.path.join(sdir, "src", "main", "java", *spec["mainClass"].split(".")) + ".java"
        need(os.path.isfile(main_src), f"`mainClass` {spec['mainClass']} is not a class under "
                                       f"{spec['serviceRoot']}/src/main/java (expected {os.path.relpath(main_src, base)}).")
    elif lang == "go":
        package = go_package(sdir, spec["serviceRoot"])
        main_dir = os.path.join(sdir, spec.get("mainPackage", "."))
        need(os.path.isdir(main_dir) and any(f.endswith(".go") and not f.endswith("_test.go") for f in os.listdir(main_dir)),
             f"`mainPackage` {spec.get('mainPackage', '.')!r} is not a Go package under {spec['serviceRoot']}.")
    else:
        module = spec["app"].split(":")[0].replace(".", os.sep)
        need(os.path.isfile(os.path.join(sdir, module + ".py")) or os.path.isdir(os.path.join(sdir, module)),
             f"the module in `app` ({spec['app']}) is not under {spec['serviceRoot']}.")
    if lang == "go":
        new = render_go(spec, spans, metrics, not_covered, package)
    elif lang == "java":
        new = render_java(spec, spans, metrics, not_covered)
    else:
        new = (render_node if lang == "nodejs" else render_python)(spec, spans, metrics, not_covered)
    old = ""
    if os.path.exists(full):
        with open(full, encoding="utf-8", newline="") as f:
            old = f.read()
        need(MARKER in old, f"{rel} exists and was not generated by otel-as-code; it is never overwritten. "
                            f"Move or rename it first.")
        if old == new:
            print(f"OK: {rel} is already up to date")
            return 0
        need(args.force or args.dry_run, f"{rel} exists (generated earlier); pass --force to regenerate it.")
    sys.stdout.writelines(difflib.unified_diff(old.splitlines(keepends=True), new.splitlines(keepends=True),
                                               f"a/{rel}" if old else "/dev/null", f"b/{rel}"))
    if args.dry_run:
        print(f"dry run: would write {rel}")
        return 1
    os.makedirs(os.path.dirname(full), exist_ok=True)
    write_atomically(full, new)
    extra = ", plus the request's duration metric" if spec.get("requestMetric", True) else ""
    print(f"OK: wrote {rel} ({1 + len(spans)} span(s), {len(metrics)} metric(s) asserted{extra})")
    return 0


def cmd_path(args):
    spec = load_spec(args.spec)
    lang = check_spec(spec)[0]
    base, _, full = target(args.root, spec, lang)
    print(os.path.relpath(full, base))
    return 0


def main(argv=None):
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = p.add_subparsers(dest="cmd", required=True)
    r = sub.add_parser("render")
    r.add_argument("--dry-run", action="store_true")
    r.add_argument("--force", action="store_true")
    w = sub.add_parser("path")
    for x in (r, w):
        x.add_argument("--spec", required=True)
        x.add_argument("--root", default=".")
    args = p.parse_args(argv)
    try:
        return {"render": cmd_render, "path": cmd_path}[args.cmd](args)
    except Refused as e:
        print(f"REFUSED: {e}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main())
