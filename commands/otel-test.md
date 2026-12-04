---
description: "Generate a test that fails when a service's telemetry goes missing: it sends one request through the service and asserts the request's span, the spans /otel-enrich added and the confirmed business metrics all came out. No backend, nothing leaves the machine. For Node.js and Python services that /otel-instrument has already set up."
argument-hint: "[--service <id>] [--route \"<METHOD> <path>\"] [--dry-run] [--force]"
---

# /otel-test [--service <id>] [--route "<METHOD> <path>"] [--dry-run] [--force]

Instrumentation breaks silently. A refactor renames a handler, drops a middleware or loses the
bootstrap flag from the start command, and no test fails: the dashboards and alerts just go quiet.
This command writes one test into the service that fails instead, and names what is missing.

The test sends **one real request** through the service and asserts four things came out:
- the request's own span (the server span auto-instrumentation makes),
- the request's duration metric, `http.server.request.duration` in seconds with the
  `http.response.status_code` the request answered: the series the generated dashboards and alerts
  read (request rate, error rate, latency). An instrumentation that reports the old HTTP names
  (`http.server.duration`) sends every span and leaves every panel empty (#192), so the spans alone
  do not prove the dashboards have data,
- every span `/otel-enrich` added on that code path, inside the request's trace,
- every confirmed business metric `/otel-enrich --business` emits on that path.

It needs no backend and sends nothing off the machine:
- **Node.js** (`otel.test.cjs`, `node:test`, no new dependency): starts the service the way
  production does, on a free port, with the exporter pointed at a small receiver inside the test.
- **Python** (`test_otel.py`, `unittest`, which pytest also runs): calls the ASGI or WSGI app in
  the test process, with the SDK's in-memory exporter in place of the real one.
- **Go** (`otel_test.go`, `go test`, no new dependency): builds the service and starts it on a free
  port, with the exporter pointed at a small OTLP/gRPC receiver inside the test. The receiver uses
  `go.opentelemetry.io/proto/otlp` and `google.golang.org/grpc`, which the generated bootstrap's
  gRPC exporters already bring into `go.mod`. It waits for the telemetry while the service runs
  (short export intervals), so it does not depend on a flush when the service stops.
- **Java** (`src/test/java/<package>/OtelTelemetryTest.java`, JUnit 5, run by `mvn test` or
  `gradle test`, no new dependency): starts the service's main class under the OpenTelemetry Java
  agent, on a free port, with the classpath the build gave the test minus the test's own classes
  and resources. The agent's `logging-otlp` exporters write what it would export as OTLP JSON to a
  log file the test reads, so there is no receiver and no protobuf. The agent attaches only when a
  JVM starts, which is why the service runs in its own JVM and not in the test's.

The file is rendered by `scripts/telemetry_test.py` from a small spec. Never write or adjust the
test with Write/Edit: build the spec, and let the script write the file.

Other languages (.NET, Ruby, Rust, PHP) are not supported yet. Say so if asked, and do not
hand-write a test for them.

## Flags
- `--service <id>`: the service to test. Otherwise selected as `/otel-instrument` Step 2 does.
- `--route "<METHOD> <path>"`: the request to send (`"POST /checkout"`). Otherwise chosen in Step 2.
- `--dry-run`: print the test as a diff and stop. Writes nothing; exits non-zero if there is a diff.
- `--force`: regenerate a test this command wrote earlier. A file of the same name that this
  plugin did not generate is never overwritten, with or without `--force`.

## Step 1: Load context and check the baseline

Load `.claude/otel-context.json` as `/otel-instrument` Step 1 does (freshness rule from
`/otel-init` Step 1; a stale or absent cache is refreshed as a merge, never a replace), and select
the service.

- Its `language` must be `nodejs`, `python`, `go` or `java`, and its `runtime` must not be `browser`.
  Otherwise stop: "/otel-test supports Node.js, Python, Go and Java services today."
- It must already have its bootstrap (`service.existingOtel.bootstrapFiles`, else the
  `otel_bootstrap_globs` names under its `rootDir`). If not, stop and point at `/otel-instrument`:
  there is no telemetry to protect yet. For Java that is `otel-java.env`.
- **Say what this stack cannot do before asking for a route.** For a Next.js service (a `next`
  dependency in its `package.json`), tell the user, in one short message, before Step 2:
  - the test starts the service with a plain `node <entry>` command, so it needs a built entry.
    `next build` output (`.next/standalone/.../server.js`) can sit at a path that mirrors the
    checkout's absolute path, and a `next dev` script is not what production runs. Put the build
    command in the spec's `build` (`["npm", "run", "build"]`) and let `startSearch` find the entry
    by name (`{"dir": ".next/standalone", "file": "server.js"}`, with `start` left empty). Never
    write a path that holds on one machine into `start`.
  - Next.js loads its bootstrap from the `instrumentation` hook, not from a start-command flag, so
    never set `startScript` for it.
  - a route behind `middleware.ts` or an auth gate will answer a redirect or 401 to a request with no
    session. Pick a public route, or fix the values the service needs with the spec's `env` (below).
  Then continue: Step 2 still applies, and Step 4 still refuses to hand over a test that has not passed.

## Step 2: Decide what the test expects

**What exists to assert.** Run:

```
bash "${CLAUDE_PLUGIN_ROOT}/scripts/py.sh" "${CLAUDE_PLUGIN_ROOT}/scripts/enrich.py" list --root <repo root>
```

- Each id under the service's `rootDir` that is not `otel-tracer`, `otel-meter`, `metric-*` or
  `client-*` is a span `/otel-enrich` added. Its span name is in the block: read it from the file
  (`startActiveSpan('<name>'`, `start_as_current_span("<name>"`, Java's `@WithSpan("<name>")`),
  never guess it from the id.
- Each `metric-*` id is a business metric; its name is in the `create_counter(...)` /
  `createCounter(...)` line of the block (Java: `counterBuilder("<name>")`, `histogramBuilder`,
  `gaugeBuilder`).

A service with no enrichment still gets a test: it asserts the request's own span.

**What it cannot assert.** The service's own code may set up telemetry by hand (a helper that calls
`getMeter(...).createCounter(...)`, a `trace.get_tracer(...)` in a job). The test learns what to
assert only from the list above, so that telemetry could stop coming out and the test would still
pass. Run:

```
bash "${CLAUDE_PLUGIN_ROOT}/scripts/py.sh" "${CLAUDE_PLUGIN_ROOT}/scripts/enrich.py" handwritten --root <repo root> --service-root <rootDir>
```

Every line it prints goes in `notCovered`, as `<file>:<line> hand-written <meter|tracer> <name>`
with the reason "set up by hand, not by /otel-enrich, so the test does not know what it emits".
Never turn one into an expected span or metric: its name, kind and unit are not confirmed in the
cache. It is a line scan, so read each hit before listing it; one in a string or a test of the
service's own is still listed, and say so if it is clearly not the service's telemetry.

**Which request.** With `--route`, use it. Otherwise read the route handlers and pick the one
request that reaches the most of those spans and metrics. Prefer one that can run with nothing else
started: this test starts the service alone, with no database, queue or other service beside it.
If every candidate needs one, say so and ask the user which route to use and how its dependencies
are provided in their tests; do not invent a fake.

Work out, by reading the code:
- the method, the path with real values in place of parameters (`/items/1`), a JSON body the
  handler accepts, and the status it answers with;
- which spans and metrics that request reaches. One the request does not reach goes in
  `notCovered` with a short reason ("only runs on the refund path"). Never list a span as expected
  that the request cannot reach, and never drop one silently.

**The request span's name** is `<METHOD> <route template>`, written the way the framework writes
the route: `POST /checkout`, `GET /items/:id` (Express), `GET /items/{item_id}` (FastAPI),
`GET /items/<int:item_id>` (Flask), `GET /api/items/[id]` and the catch-all
`GET /api/auth/[...nextauth]` (Next.js), `GET /items/{id}` (Go's `net/http` mux pattern, under
otelhttp; a path without a pattern, such as one a router outside the standard mux handles, is the
bare method, `GET`), `GET /items/{id}` (Spring MVC's mapping, under the Java agent; a JDK
`HttpServer` context is its path, `GET /checkout`). If you are not sure, Step 4 tells you: the failure lists the spans that did
arrive.

**What the service needs before it answers.** A service that reads secrets or base URLs at start
(an auth secret, a trusted-host flag, a public URL) answers nothing without them, and a test that
leans on the developer's own shell passes on one machine and fails in CI. Put fixed, test-only
values in the spec's `env` (`{"AUTH_SECRET": "test-only-secret"}`): the Node.js, Go and Java tests give
them to the service they start, and the Python test sets them before it imports the app. They are written
into the test file in plain text, so they are dummy values and never a real secret. `OTEL_*`
variables and the port variable are the test's own and are refused. Tell the user which variables
the chosen route needed.

**The HTTP names on the wire.** One `OTEL_*` variable belongs to the service, not the test:
`OTEL_SEMCONV_STABILITY_OPT_IN`, which decides whether the HTTP instrumentation reports the stable
names the dashboards read. When the service's deployment settings set it (`/otel-instrument`
Step 8 writes `http/dup` for a fresh Python service), copy the same value into the spec's `env`, so
the test runs the service the way it is deployed. Never add it when the deployment does not set
it: the test then fails on the duration metric, and that failure is the finding (the dashboards are
empty in production too). Leave the duration metric checked (`requestMetric`, default true); turn
it off with `"requestMetric": false` only when the user says no generated dashboard or alert reads
this service, and the test then says in its header that it is not checked.

**How the service starts.**
- Node.js: `start` is the argument list node runs it with (`["-r", "./tracing.js", "index.js"]`).
  When `package.json` has a script that is exactly that command (`"start": "node -r ./tracing.js
  index.js"`), also set `startScript` to its name: the test then reads the script on every run, so
  a start command that loses its bootstrap flag fails the test. `portEnv` is the variable the
  service reads its port from (default `PORT`); if the port is hard-coded, say that the test
  cannot pick a free port and stop.
  When the entry only exists after a build, or sits at a path that differs per machine, give the
  spec `build` (the build command, as a list) and `startSearch` (`{"dir", "file"}`): the test runs
  the build before every start, finds the one file with that name under `dir` (never under
  `node_modules`), and starts it after the `start` arguments, which may then be empty. Two matches
  or none is a failure that says so. The build can be slow; `OTEL_TEST_SKIP_BUILD=1` skips it when
  the output is already fresh. Not together with `startScript`.
- Go: the test file goes in `serviceRoot`, which must be a Go package directory (its `package`
  line is read from the files there). `mainPackage` is the package `go build` makes the service
  from, relative to it (default `.`; `./cmd/server` when `main` lives there). `portEnv` as for
  Node.js; a hard-coded port means the test cannot pick a free one: say so and stop. Go's HTTP
  instrumentation reports the stable names by default, so `OTEL_SEMCONV_STABILITY_OPT_IN` is not
  needed.
- Java: `serviceRoot` is the directory of the service's Maven or Gradle build (its `pom.xml` or
  `build.gradle`). The build must run JUnit 5 tests: `junit-jupiter` in the test scope, or
  `spring-boot-starter-test`, which brings it (Gradle also needs `useJUnitPlatform()`). If it does
  not, say what to add and stop; do not add it yourself. `mainClass` is the class with the
  service's `main` method (`com.example.shop.ShopApplication`); its source must be under
  `src/main/java`, and the test goes in the same package under `src/test/java`. `portEnv` is
  required: `SERVER_PORT` for Spring Boot, otherwise the variable the code reads; a hard-coded port
  means the test cannot pick a free one: say so and stop. `agentJar` is the agent jar's path
  relative to `serviceRoot` (default `opentelemetry-javaagent.jar`, where `/otel-instrument`'s
  summary downloads it). The test does not run the build: the build runs the test, after compiling
  the service. A service that only starts from a packaged or repackaged jar, or by a framework's
  own launcher (Quarkus), cannot be started this way: say so and stop. The Java agent reports the
  stable HTTP names, so `OTEL_SEMCONV_STABILITY_OPT_IN` is not needed.
- Python: `app` is the object the server runs, as `module:attribute` (`main:app`, what follows
  `uvicorn` or `gunicorn` in the start command), and `interface` is `asgi` (FastAPI, Starlette) or
  `wsgi` (Flask, Django's WSGI app). `bootstrap` is the generated bootstrap's module name
  (`tracing`): the test then fails if importing the app no longer imports it.

## Step 3: Preview, confirm, write

Write the spec to a temporary file (not into the repo) and preview:

```
bash "${CLAUDE_PLUGIN_ROOT}/scripts/py.sh" "${CLAUDE_PLUGIN_ROOT}/scripts/telemetry_test.py" render --root <repo root> --spec <spec file> --dry-run
```

The spec's fields are documented at the top of that script. Show the user, in plain words, what
the test will do before showing the file:

```
This test sends POST /checkout to <service> and fails unless these came out:
  - the request's span:  POST /checkout
  - dashboards' data:    http.server.request.duration, in seconds, with status 200
  - spans:               orders.checkout, orders.loadLines, pricing.total
  - metrics:             com.myorg.checkout.order_placed
Not covered (this request does not reach them):
  - orders.refund: only runs on the refund path
```

On `REFUSED:` nothing was written; report the reason as given. *exists and was not generated by
otel-as-code* means the user has their own file of that name: leave it, and ask them to rename it
if they want this test. *pass --force* means an earlier generated test is there: re-run with
`--force` only if the user asked for a regeneration.

If `--dry-run` was passed, stop here, with a non-zero exit when there was a diff. Otherwise run
the same command without `--dry-run` (add `--force` only when the user passed it).

## Step 4: Run it, and only hand over a test that passes

Run the test from the service's directory:

```
node --test otel.test.cjs                 # Node.js
python -m unittest test_otel              # Python, with the project's interpreter or virtualenv
go test -run TestTelemetry .              # Go
mvn test -Dtest=OtelTelemetryTest         # Java (Maven)
gradle test --tests OtelTelemetryTest     # Java (Gradle; ./gradlew when the project has the wrapper)
```

Gradle prints only "There were failing tests" on the console: read the failure's message from
`build/test-results/test/TEST-*OtelTelemetryTest.xml`. Maven prints it.

Java: the agent jar must be at `agentJar` first. If it is not, download it with the curl line from
`/otel-instrument`'s summary (ask first: it is a download into the user's project) or set
`OTEL_TEST_JAVA_AGENT` to a copy elsewhere. A missing agent fails the test, it never skips it.

- **It passes:** go to Step 5.
- **It fails on the request's span name**, and the spans that arrived include the right one under
  a different spelling: fix `serverSpan` in the spec and render again with `--force`.
- **It fails because a span or metric you expected is missing:** read the code path again. If the
  request does not reach it, move it to `notCovered` with the reason. If it should reach it and
  does not, that is a real finding: the telemetry is already broken. Report it and stop; do not
  delete the expectation to get a green test.
- **It fails on `http.server.request.duration`** (the old name arrived instead, or the unit or the
  status code is wrong): if the deployment sets `OTEL_SEMCONV_STABILITY_OPT_IN` and the spec's `env`
  does not, copy it in and render again with `--force`. Otherwise it is a real finding: the
  generated dashboards and alerts have no data for this service. Report it with the setting the
  failure names, and stop; do not turn `requestMetric` off to get a green test.
- **The service does not start, or the request does not answer as expected:** the request needs
  something this test does not provide. Tell the user what, and ask how to proceed.

Never hand over a test that you have not seen pass, and never say it passes unless this run
exited 0.

## Step 5: Say what it protects and how to run it

```
✓ Wrote <path>. It passes.

It sends <METHOD> <path> through <service> and fails if any of these stops coming out:
  <the request's span, the request's duration metric, the spans, the metrics>
Not covered: <notCovered, including each hand-written meter or tracer from Step 2, or
             "nothing: every enriched span and business metric is asserted, and no
             hand-written meter or tracer was found">

Run it:    <the command from Step 4>
In CI:     add that command to the job that runs your tests.
Remove it: /otel-uninstrument removes it with the bootstrap.
```

Say these when they apply:
- Node.js, a project that runs its tests with Jest or Vitest: `otel.test.cjs` uses Node's built-in
  runner, so run it with `node --test` beside the project's own runner. Jest's default pattern does
  not pick up `.cjs`; a Vitest project should exclude the file.
- Python: the test must run in its own process (`python -m unittest test_otel`), because
  OpenTelemetry can be set up only once per process. In a pytest run where another test imported
  the app first, it fails with a message that says so.
- Go: `go test ./...` runs it with the project's other tests; it builds the service, so a run
  takes about as long as a build. The test imports `go.opentelemetry.io/proto/otlp` and
  `google.golang.org/grpc` itself, so the next `go mod tidy` moves those two from the `// indirect`
  block to the direct one; nothing else in `go.mod` changes.
- Java: the test runs with the build's other tests and starts the service in a JVM of its own, so a
  run takes about as long as the service's start-up under the agent. In CI, download the agent
  before the test step (the same curl line), or set `OTEL_TEST_JAVA_AGENT`. If the project keeps
  the agent jar out of git, the test still names where it is expected. JUnit's own classes and the
  other test-scope libraries are on the service's classpath during the test; the test's own
  classes and resources are not.
- After `/otel-enrich` adds or removes telemetry, re-run `/otel-test --force` so the test follows.
