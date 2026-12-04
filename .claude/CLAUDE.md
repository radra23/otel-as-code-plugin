# otel-as-code — Claude Code plugin

This repo IS a Claude Code plugin (commands / skills / agents / hooks), not an app.
`.claude-plugin/plugin.json` holds ONLY metadata — components are AUTO-DISCOVERED from
conventional dirs: `commands/*.md`, `agents/*.md`, `skills/<name>/SKILL.md`, `hooks/hooks.json`.
Each command needs `description` frontmatter; each agent/skill needs `name` + `description`.
`.claude-plugin/marketplace.json` makes the repo installable as its own marketplace.
Validate structure with `claude plugin validate . --strict`.

Cross-agent instructions live in `AGENTS.md` (read by Codex et al.); the same capabilities are
bridged to Codex: skills in `.agents/skills/` (thin wrappers pointing back at `commands/`,
`skills/`, `agents/`), and the guardrails in `.codex/hooks.json` (PreToolUse/PostToolUse adapters
in `hooks/codex/` that reuse `hooks/*.sh`, translating Codex's `apply_patch` payload +
`permissionDecision` contract). GitHub Copilot CLI gets the same guardrails from the root-level
`hooks.json` (Copilot's flat format; Claude Code ignores it, Copilot reads it instead of
`hooks/hooks.json`) calling `hooks/copilot/`, which maps `create`/`edit` to Write/Edit and answers
with top-level `permissionDecision`/`additionalContext`, since Copilot ignores exit 2 and stderr
(`docs/agents/copilot-spike.md`). Keep the bridges in sync when you rename/move a command, skill,
agent, or hook — the `validate-codex-bridge` CI job checks the skill references resolve.

## Hooks (`hooks/*.sh`, registered in `hooks/hooks.json`)
- Registered in `hooks/hooks.json` (NOT inline in plugin.json): PreToolUse/PostToolUse matcher `Write|Edit` → write-guard / semconv-lint; SessionEnd → session-summary; each invoked as `bash "${CLAUDE_PLUGIN_ROOT}/hooks/<name>.sh"`.
- Read stdin JSON keys `tool_name` and `tool_input.file_path` (NOT `tool`/`input`). Parse with `python3`, not `jq`. The "which Python actually runs" probe lives once, in `hooks/otel-python.sh`, sourced by write-guard, semconv-lint and `scripts/py.sh`, which every command runs plugin scripts and the cache fingerprint through (never `python3` by name: on Windows it is often the Store stub, #367; the scanner gets the wrapper as `pyRunnerPath`); the protected Terraform names live in `hooks/otel-paths.sh` (`OTEL_TF_MODULE_NAMES`).
- `--force` reaches the write-guard via a path-scoped `.claude/.otel-force` sentinel (a slash-command flag can't set env for the hook process). Commands write and remove it ONLY through `scripts/otel_force.py set <paths...>` / `clear` (#255), which replaces any earlier sentinel and stamps a 10-minute expiry the matcher enforces, so a sentinel left by an aborted command stops authorising anything; `tests/hooks/force-sentinel.test.sh` fails on a hand-written sentinel snippet. Sentinel entries are matched by `hooks/otel-force-match.py`, which normalises BOTH sides (Windows drive letters/backslashes ↔ Git Bash `/c/…`, relative ↔ absolute, `.`/`..`) — never compare these paths as raw strings, a `grep -Fxq` can't match across host conventions and silently turns `--force` into a no-op. The hook reads the sentinel from BOTH `$CLAUDE_PROJECT_DIR/.claude/` and the git toplevel of the file being written, each matched against its own root: in a linked worktree `CLAUDE_PROJECT_DIR` is the main checkout while the commands write the sentinel to the worktree's own `.claude/`. A relative entry is resolved through its root-anchored form, never against the hook's working directory (that both missed a file reached through a symlinked root, macOS's `/var`, and could match a same-named file in the wrong project).
- `hooks/otel-paths.sh` is the single source of truth for which files the plugin generates (stems × extensions + fixed names); `write-guard.sh` and `session-summary.sh` both source it. Add a language or extension there, never in a per-hook list — parallel hand-kept lists are how `telemetry.ts` shipped unguarded.
- semconv-lint is advisory by default (exit 0); **strict mode** hard-blocks (exit 2) on *severe* violations only — service.*-as-span-attr + deprecated http.method/http.url/http.status_code/deployment.environment (Rules 1-4 + 4b, exact deterministic literal matches); heuristic/judgment rules (5-8) stay warn-only, including Rule 8 (a high-cardinality identifier used as a metric-instrument dimension) — CONCEPTUALLY the worst-severity finding this hook can make, per semconv-discipline's cardinality-position ranking, but its detection is a same-file window heuristic that can't bind an `.Add()`/`.Record()` call to the specific instrument a constructor created, only to "some constructor exists somewhere in this file" — a real false positive was found and fixed post-merge, so it doesn't clear the bar strict-mode blocking requires. Opt in via `OTEL_STRICT=1` (env, e.g. CI) or a `.claude/.otel-strict` sentinel (same dual pattern as `--force`). Codex PostToolUse can't deny, so its adapter reframes the block as a must-fix `additionalContext`. The hook gates on file *content* referencing an OTel API (not filename — a basename-only gate skipped application code entirely, #138), and its attribute-setter matching is language-aware across all eight supported languages, not just the JS/Java `setAttribute(` spelling.
- Tests: `bash tests/hooks/<name>.test.sh`; feed the REAL payload (`tool_name`/`tool_input`); wire every new test into the `lint-hooks` job in `.github/workflows/ci.yml`.

## Conventions
- **Subagents have no `Skill` tool** and cannot read a skill by name (skills live in the plugin cache, off the target repo, with a path the agent doesn't know). A command that dispatches a subagent MUST hand it the guidance as explicit inputs — a value (e.g. `semconvVersion`) and/or an absolute `SKILL.md` path the subagent `Read`s (`semconvGuidancePath`, `languageMaturityPath`, `terraformPatternsPath`, resolved via `${CLAUDE_PLUGIN_ROOT}`). NEVER write "read the `otel-as-code:<skill>` skill" in an agent file — it silently fails (the scanner then stamped `guidanceVersion: null`, the auditor a remembered `1.27.0`). Only the main agent running a command has `Skill`.
- `SEMCONV_VERSION` in `skills/semconv-discipline/SKILL.md` is the single source of truth; the lint hook greps it and generators stamp `<SEMCONV_VERSION>`. Don't hardcode the version elsewhere. It is the **spec** version — the SDK/semconv *packages* version independently, so never derive one from the other, and never let generated comments assert which constants a package exports (verify against the installed package or say nothing).
- `agents/repo-context-scanner.md` owns the context-JSON schema AND the cache ownership contract (scanner-owned vs user-owned fields). Commands must pass the existing cache as `priorContext` so a refresh MERGES — a bare re-scan silently destroys confirmed business attributes. Don't restate the schema in another file; point at the scanner. The one exception is each field's owner and JSON type: they live only in `scripts/context-schema.json` (#257), which the scanner `Read`s through `contextSchemaPath` (every dispatching command passes it) and `scripts/write_context.py` enforces. The scanner's contract prose keeps the reasoning and the exceptions; change a field's owner in the JSON, and `tests/context-schema.test.sh` fails if the prose still names it under the other owner. A new field gets an owner and a type there (the test fails on either missing, and on a type the scanner's Output template contradicts); `write_context.py` refuses a wrong type, and leaves a field the file does not type unchecked.
- Cache freshness is keyed to the identity-input fingerprint defined in `/otel-init` Step 1, not to `HEAD`. Other commands reference that step rather than re-deriving a rule.
- `language` ≠ `runtime`. `/otel-instrument` selects a *service* filtered by `instrumentable`, never `services[0]`; a browser SPA is `language: nodejs`, `runtime: browser`, and must be refused with a reason rather than emitted for.
- **Optional external sources: detect, enrich, degrade — never require.** An MCP server or hosted service may sharpen what this plugin does (a Terraform registry lookup verifying provider schemas in `terraform-gen`; the upstream semconv registry checking the OLD→NEW table in `drift_check.py`), but it is never a dependency. Three rules: the offline path must keep working unchanged (CI validates golden snapshots with no network and no vendor auth); an unavailable source is reported as "not checked", never as a finding — a broken checker must not read as broken guidance or wrong code; and never claim verification that did not happen, so generated output states which source it was verified against, or says it was not. Vendor MCPs are runtime/query tools against a live account; this plugin generates committed artifacts before one exists. Use them to verify and validate, never to generate — routing generation through a vendor re-introduces the lock-in that vendor-neutral OTel output exists to avoid.
- `backends.txt` (repo root) is the single source of truth for the supported vendor list; the CI `validate-terraform` loop, `tests/check-snapshots.sh`, `hooks/session-summary.sh`, and `/otel-backend` validation all read it. Don't hardcode the vendor list elsewhere (per-vendor content in `terraform-patterns.md`/`terraform-gen.md` is fine).
- Terraform golden snapshots: `tests/snapshots/<vendor>/main.tf.snap`, self-contained (inline `variable` blocks) so CI validates `main.tf` standalone. `terraform` isn't installed — download a pinned binary to validate; introspect unfamiliar providers with `terraform providers schema -json`.
- `scripts/drift_check.py` (weekly `drift-check` CI job; also `workflow_dispatch`) reports when the pinned semconv / OTel-SDK / TF-provider versions fall behind upstream — informational, never fails CI (`tests/drift-check.test.sh` keeps its pin parsers honest offline). When it flags drift: bump the pins, regenerate the affected snapshots, re-validate. Exception: a NuGet row marked **drops <tfm>** (#229) is not a bump target — that release has no asset for the golden `.csproj`'s TargetFramework (`net10.0` since #229; .NET 8/9 left support 2026-11-10), and NuGet's silent `.NETStandard` fallback compiles but exports nothing over OTLP/gRPC. The .NET pins move only together with the golden TargetFramework, re-proven by the live e2e trace-flow job (a clean `dotnet build` is not evidence; `tests/e2e/dotnet-placement.sh` fails on the SDK's "doesn't support net" warning for the same reason), and the generator prints `--version`-pinned 1.20.x lines for a `net8.0`/`net9.0` project rather than the bare form.

- `/otel-enrich` is the only command that edits code a person wrote, and `scripts/enrich.py` is the
  only thing that makes or removes those edits. Its edits are INSERT-ONLY: new lines between
  `otel-as-code: enrich begin/end <id>` markers, never a changed line, so removal deletes the blocks
  and needs no record of the original (enrichment is committed and outlives any local state file;
  `.claude/` is gitignored). Keep it that way: a shape that can't be wrapped by adding lines is
  refused, not rewritten. It writes plain OpenTelemetry API calls, no helper file, so there is no new
  generated filename for `hooks/otel-paths.sh`. Every new shape or language gets a case in
  `tests/enrich.test.sh` that RUNS the enriched code against the stub API, and a span assertion in
  `tests/e2e/enrich.sh`. `enrich.py metric` emits only a name that is a confirmed counter, histogram
  or gauge in the cache (kind and unit come from there, never from an argument), and adds no metric
  attributes. Java (#321) is the one language whose span is not API calls: one `@WithSpan` line
  (full name, no import) that the Java agent `/otel-instrument` sets up turns into the span, so
  there is no tracer block; `enrich.py` parses and finds the method with the JDK's own parser
  (`JavacTask.parse()`, run by `java` on a helper embedded in the script, no classpath), and
  `tests/enrich.test.sh` can only read the annotation back by reflection, while
  `tests/e2e/enrich.sh` runs the real agent for the spans and the exception's error status.
  A Java metric IS API calls: a `private static final` instrument field (full type names, from
  `GlobalOpenTelemetry`) above the top-level class's closing brace, and the call at a line the
  parser reports as a statement of its own in a block of the method. The agent bridges the app's
  `opentelemetry-api` only up to the version it is built on, so `JAVA_AGENT_VERSION` and
  `JAVA_API_VERSION` in `enrich.py` (what the dependency note names) move with
  `OTEL_JAVA_AGENT_VERSION`; the e2e fails when they disagree with it or the agent's POM. The
  offline test runs against a stub of the metrics API (`tests/enrich/java-stub`); only the e2e's
  `javac -Werror` against the real jar proves the stub's signatures.
  The Grafana golden's business panels are proven by running their OWN queries, read out
  of the `.snap`, against the local stack in that e2e: change a business-panel query shape in
  `terraform-patterns` and the golden together, and let that job say whether Prometheus agrees.
- `/otel-enrich --clients` keeps to one client span per call. `scripts/client-coverage.json` is the
  single source of truth for which instrumentation package covers which database or queue client,
  and `tests/client-coverage.test.sh` checks every row against the published packages (network, so
  it runs in the `enrich-clients` job): add a row only with that test passing, and never treat a
  client that is not listed as "no package exists" (it is "not checked"). A client a package covers
  is refused a hand-made span; a driver under an instrumented ORM is left alone (both measured:
  SQLAlchemy plus the sqlite3 package gives two client spans per query, and aiopg's package plus
  psycopg2's, which aiopg runs, two per query and one more per connection). Tortoise over aiosqlite plus the
  sqlite3 package measured one span per query (aiosqlite runs statements on the connection, which
  that package does not trace); sqlite3 stays layered under Tortoise anyway, the safe side. Each Python row also
  carries `instruments`, the client versions its `package.py` declares at the pinned release
  (the same test holds it to the wheel): outside them the instrumentor logs one warning and makes
  no spans (measured: SQLAlchemy 2.1.9 with the 0.66b2 package), so a requirement that allows a
  version past the upper bound is `pin`, never `enabled`, until the user caps it. `enrich.py client` is the
  one place the plugin edits its own generated bootstrap after writing it, as a marked block at the
  end of the file; `/otel-instrument` drops that block on a regeneration and says so.
  `tests/e2e/enrich-clients.sh` counts client spans on the console exporter; only Redis, Postgres (psycopg, psycopg2, asyncpg, aiopg) and MySQL (PyMySQL, mysql-connector-python, mysqlclient, which CI also builds against `libmysqlclient-dev`) need a server (CI service containers, required there by `OTEL_AS_CODE_REQUIRE_REDIS=1`, `OTEL_AS_CODE_REQUIRE_POSTGRES=1` and `OTEL_AS_CODE_REQUIRE_MYSQL=1`, "not checked" elsewhere).
- `/otel-test` writes a telemetry test into the user's service (`otel.test.cjs`, `test_otel.py`, `otel_test.go`,
  `OtelTelemetryTest.java` under `src/test/java/<main class's package>`;
  the names live in `hooks/otel-paths.sh` as `otel_test_globs`, apart from the bootstrap names so
  `/otel-instrument` never mistakes a test for a bootstrap). `scripts/telemetry_test.py` renders it
  from a spec and checks every spec value before it reaches the generated code; the command never
  writes the test by hand and never hands one over that it has not seen pass. The spec's `env` gives the service fixed test-only values (dummy secrets, a base
  URL), written in plain text into the test file; `OTEL_*` names and the port variable are refused. `build` + `startSearch` serve a Node.js service whose entry exists only after a build, at a path that differs per machine (Next.js standalone): the test runs the build before every start and finds the one entry by file name, never a path written into `start`. Both templates also require `http.server.request.duration` in seconds with a point carrying the request's status, the series the generated dashboards read, so an instrumentation on the OLD HTTP names fails the test instead of leaving panels empty; `OTEL_SEMCONV_STABILITY_OPT_IN` is the one OTEL_ name `env` accepts, and `requestMetric: false` opts out and says so in the header. The two languages
  capture differently on purpose: Python uses the SDK's in-memory exporter in process; Node.js
  starts the service as a child process and receives OTLP/JSON on loopback, because NodeSDK takes
  over the global provider (an in-memory provider registered before or after it captured nothing)
  and the SDK's test classes were renamed between releases while the wire format is stable. Go
  (#321) builds the service and starts it the same way, but the Go bootstrap exports OTLP over
  gRPC only, so the test runs an OTLP/gRPC receiver (`go.opentelemetry.io/proto/otlp` and
  `google.golang.org/grpc`, already in the service's `go.sum` through the exporters); it waits with
  short export intervals instead of relying on a flush at exit (a Go service only flushes on
  SIGTERM through the printed `ShutdownOnSignal(shutdown)` line, #414, and the test should not
  depend on the user having pasted it). Java (#321) is a JUnit 5 test the user's own `mvn test` /
  `gradle test` runs: the agent attaches only at JVM start, so it starts `mainClass` in a JVM of its
  own under `-javaagent`, with the classpath the build gave the test MINUS the test's own classes
  and resources (they would shadow the service's: a test `application.properties` moved a Spring
  route in the e2e). No receiver: `OTEL_*_EXPORTER=logging-otlp` makes the agent write OTLP JSON
  lines, and the agent's own log goes to a file of its own through its shaded slf4j-simple's
  `logFile` property (an internal of the agent, so the e2e at the pinned agent is what proves it;
  the test also reads the service's stderr). Plain Java 8 in the file (HTTP over a socket, a small
  JSON reader), since the agent supports Java 8; a missing agent jar fails the test, never skips it. A
  change to any template is proven in `tests/e2e/telemetry-test.sh`, which runs the generated
  tests on real apps and requires them to FAIL, naming the gap, when instrumentation is removed.
  FastAPI 0.142.0 and later makes its own request span whenever a provider is registered, so
  "the request's span is missing" cannot prove the bootstrap is loaded there: the Python test
  checks the import. What the test cannot assert is reported, not guessed: `enrich.py handwritten`
  (#320) lists every `getMeter`/`getTracer` (`get_meter`/`get_tracer`) call outside an enrich
  block and outside the plugin's generated files, and `/otel-test` puts each in `notCovered`;
  it never becomes an expected span or metric, since its name, kind and unit are not confirmed.
- FastAPI's own telemetry (#300): from 0.142.0 FastAPI reports request spans and
  `http.server.request.duration` under the stable names, and switches itself off when the
  instrumentation package's middleware is in its stack, so there are never two server spans. The
  package reports the OLD names unless `OTEL_SEMCONV_STABILITY_OPT_IN` is set, so the Python
  bootstrap's `instrument_fastapi()` calls it only where `fastapi.telemetry` cannot be imported
  (decided at start-up, not from the declared version range; `OTEL_AS_CODE_FASTAPI_SOURCE=package`
  forces the package). `tests/e2e/fastapi-native.sh` (no Docker) holds exactly one server span per
  request on FastAPI 0.141.1 and on the current release, and the stable names by default on the
  latter. The console span exporter prints no scope: that test tells the source by child spans.

- Runtime metrics (#277) ride the Metrics signal: Node.js and Java emit them already (bundle,
  agent), Python, Go and .NET get one block in the bootstrap, and Ruby, Rust and PHP have no
  stable source, so none is generated. The per-language table, with how settled each metric
  NAME is in the semantic conventions, lives in `skills/language-maturity` ("Runtime metrics");
  re-read the registry's `model/<area>/metrics.yaml` at the new tag whenever `SEMCONV_VERSION`
  moves. Process and runtime only: never turn on host-wide `system.*` metrics from a bootstrap.
  The trace-flow e2e asserts one runtime metric per language from the Collector's `file/metrics`
  exporter (`tests/e2e/assert-metrics.sh`); it runs in Docker, so only CI proves it.
- Go and SIGTERM (#414): a server blocks in `ListenAndServe`, and on SIGTERM Go ends the process
  without running `main`'s deferred calls, so `defer shutdown(...)` alone lost the last spans and
  metrics on every pod stop. `tracing.go`'s `ShutdownOnSignal` flushes on SIGTERM/SIGINT (5 s
  bound), then raises the same signal again so the process ends as it would have, and leaves a
  signal the process started ignoring alone; the printed wiring calls it, except for a `main.go`
  that handles signals itself (a second handler would end its graceful drain early).
  `tests/e2e/go-sigterm-flush.sh` (no Docker) requires the last request's span and duration
  metric after a SIGTERM, and that the same stop loses them without the line.
- Go pins: the golden is on OpenTelemetry Go v1.47 (Go 1.26, logs Stable, `otel.SetLoggerProvider`;
  `InitOtelLogsBeta` kept as a deprecated wrapper). v1.47 dropped Go 1.25, so a project whose
  `go.mod` declares `go 1.25` or older gets the v1.46 line by three documented substitutions
  ("Go below 1.26" in `instrumentation-gen`); `tests/snapshots/instrument/go/legacy/` holds that
  line's module files and the `go-legacy-line` CI job builds it on Go 1.25. The drift check
  compares only the current line: the legacy pins are held back on purpose, like the .NET
  `drops <tfm>` rows. Regenerate `go.mod`/`go.sum` with a real `go mod tidy` and `go build` next
  to `fixtures/go-greenfield/main.go`, never by hand.
- Go logs need two things and the bootstrap used to ship one: until 0.23.0 `InitOtelLogs` built a
  provider nothing wrote to, and the matrix called that "logs generated" because no
  test asserted a record. `tracing.go` now has `OtelSlogHandler()` (`otelslog`), and the printed
  optional wiring installs it beside the app's console handler with `slog.NewMultiHandler` (Go
  1.26; never `slog.SetDefault` from the bootstrap, never wrap `slog.Default().Handler()`, which
  deadlocks). `tests/e2e/run.sh` asserts a Go record with a trace ID
  (`assert-logs.sh --expect-trace-id`). For any language: a logs signal is proven by a record
  arriving, not by a provider compiling.
- Trace IDs in log lines (#279): the Python bootstrap's `_add_trace_ids_to_logs()` block adds
  `otelTraceID`/`otelSpanID` to every `logging` record and appends ` trace_id=... span_id=...` to
  lines the plain `logging.Formatter` renders; Node.js needs nothing generated (the bundle's pino,
  winston and bunyan instrumentations do it); Java needs nothing generated either (the agent fills
  the Logback/Log4j MDC), but a line shows the IDs only if its pattern names them, so the Java
  summary PRINTS the pattern token or Spring Boot's `logging.pattern.level` line and never edits
  the app's logging config. .NET is the same: the host already scopes every `ILogger` record with
  the request's IDs, and the summary prints one `appsettings.json` fragment that turns console
  scopes on (it must name the formatter: without `FormatterName` the console logger ignores
  `FormatterOptions`). Go has no MDC, so `tracing.go` carries `WithTraceIDs`, a `slog.Handler`
  wrapper that adds `trace_id`/`span_id` from the record's context, and the summary prints the
  line that wraps the app's own handler with it (never `slog.SetDefault` from the bootstrap).
  Ruby's bootstrap carries an `OtelAsCode` module: `add_trace_ids(logger)` wraps a stdlib
  `Logger`'s formatter (JSON lines untouched), and Rails gets a printed `config.log_tags` lambda
  calling `trace_log_tag` (nil outside a span, so no zero IDs; a lambda because
  `config/application.rb` loads before the initializer). PHP's `telemetry.php` defines
  `otel_as_code_trace_ids`, a Monolog processor that puts the IDs in a record's `extra` (printed
  by Monolog's default line format, fields under `JsonFormatter`), defined before the no-endpoint
  `return` so the printed `pushProcessor` line never calls an undefined function; Laravel's line
  goes in `AppServiceProvider::boot()` on `Log::getLogger()`. The e2e reads those printed lines out of
  `instrumentation-gen.md` (PHP in a plain script and a new Laravel app, the span started by the
  fixture because the auto packages need the PECL extension). Rust's bootstrap installs the
  stdout `fmt` layer itself, so it carries the formatter and nothing is printed:
  `.event_format(WithTraceIds)` renders the stock line (with the writer's colour setting, since
  a buffered `Writer` has none) and appends the IDs from `opentelemetry::Context::current()`,
  which the tower and actix-web layers and `tracing-opentelemetry` all set; the e2e compares
  each line with a build that drops that one line (actix-web is read from source, not run).
- PHP's bootstrap is loaded by `composer.json`'s `autoload.files` (#351), the one thing that runs
  it: PHP runs no file by name, and until 0.25.19 nothing loaded `telemetry.php`, so a PHP
  service exported nothing and said nothing. It loads once (a constant guard) and stands down
  with an `error_log` line, never `trigger_error` (that lands in the response body), when the SDK
  is not installed, because every entry point now runs it. The summary's first step is
  `composer update 'open-telemetry/*'`: with a `composer.lock`, `composer install` leaves the
  new packages out. The e2e never `require`s the bootstrap; it applies the golden
  `composer.json`'s entries, so a generator that stops adding `autoload.files` fails there.
  `OTEL_PHP_AUTOLOAD_ENABLED=true` (printed as a required host step) is what activates the
  framework packages, which register only through the SDK's autoloader. It also makes the SDK
  register providers from the environment, before ours: the bootstrap's initializer still wins
  for traces and metrics because the project's autoload files load after the packages', and the
  `putenv(... none)` loop must stay above the no-endpoint `return` or the variable turns export
  on against localhost:4318. The generated `composer.json` also allows the `tbachert/spi`
  plugin: `open-telemetry/api` registers the extension's hook manager only in its `extra.spi`,
  which only that plugin reads, and a non-interactive Composer skips a plugin it was not allowed
  without an error, leaving a no-op hook manager and no framework span (caught by the first CI
  run with the extension). The e2e runs that on Laravel with the PECL extension
  (`OTEL_AS_CODE_REQUIRE_PHP_EXTENSION=1` in CI; elsewhere a missing extension is "not
  checked"). Symfony's package differs, measured: it registers itself whenever the extension is
  loaded (no variable needed), names request spans and `http.route` after the route's NAME
  (`GET app_order_show`, not `/orders/{id}`), and requires `ext-opentelemetry`, so its summary
  installs the extension before `composer update`. The generator also adds `nyholm/psr7` and
  `symfony/http-client` (at the app's framework-bundle constraint) and names them in that step:
  otherwise `php-http/discovery` adds them mid-update and the skeleton's `bump-after-update`
  fails the step (exit 2) with everything installed. It reads `traceparent` through the global
  propagator, which the bootstrap's initializer sets (`PropagatorFactory`, honouring
  `OTEL_PROPAGATORS`): without the variable nothing else does, and until 0.25.23 every request
  started a new trace. The bootstrap registers its own logger provider whenever an endpoint is
  set (since 0.25.24; before, a printed add-on block did, and until 0.25.22 that block failed four
  ways when first run). Something else writes to it: `opentelemetry-auto-laravel`'s `LogWatcher`
  exports every Laravel log line through the global logger provider, so without the bootstrap's
  the SDK's own sent them with no `service.version` or environment. So Laravel gets no Monolog
  bridge (each line would be exported twice); any other framework with Monolog gets the printed
  `pushHandler` line, which names `Globals::loggerProvider()` (the app cannot see
  `$loggerProvider`: Composer includes `telemetry.php` inside a function). Never replace the user's logger or format: the
  upstream `set_logging_format` was measured to make the app's later `basicConfig(format=...)` a
  no-op, so it is not used. Text is never appended to a custom formatter class or to a line that
  is already JSON (it was caught breaking a structlog-style formatter in a probe). The block is
  the same text in both Python goldens and the generator (`tests/log-trace-ids.test.sh`), and
  `tests/e2e/log-trace-ids.sh` (no Docker) requires the ID in the line to EQUAL the request span's
  and each untouched case to be byte-identical. The per-language table is in
  `skills/language-maturity`; a language not run there is "not checked".
- The Grafana log panel and error-log alert (#279) query Loki through `var.loki_datasource_uid`.
  Their two LogQL queries are written once, in `terraform-patterns` ("Log panel and error-log
  alert"); `tests/log-panel.test.sh` requires both Grafana goldens to carry exactly those, and
  `tests/e2e/log-panel.sh` runs them, read out of the golden, against the local stack's Loki
  (`lgtm_check.py logs`), including that the alert query returns nothing before an error is
  logged. The same e2e follows a trace to its logs: it finds a request's trace in Tempo, builds
  the LogQL the image's own Tempo `tracesToLogsV2` link builds (read from the running Grafana by
  `tests/e2e/trace_link.py`, never copied), and requires that request's line back from Loki and
  nothing for another trace ID. Loki's label is `service_name` with the bare name (no `<namespace>/` prefix, unlike
  Prometheus's `job`), and severity is filtered by `severity_number >= 17`, never by text. The
  alert's query is proven, its rule evaluation is not. New Relic has a Logs page and the same
  alert on `severity.number` (New Relic's documented OTLP mapping); Dash0 has a `dash0.logs`
  volume panel and deliberately NO alert, because the severity values of that metric's label are
  not documented and a guessed filter would never fire while looking healthy. Datadog has a log
  stream and an error-log monitor (a `log alert` formula over two `status:` searches, because its
  OTLP mapping keeps the severity number only as a string; JUL's `SEVERE` reads as `ok` there and
  is missed). None of the three is run against data.
- Every generated alert explains itself (#288): what it means (with its threshold), likely
  causes and what to check first, from `skills/terraform-patterns/alert-text.json`, one entry
  per alert kind, in each backend's own field (Grafana rule annotations, New Relic
  `description`, Datadog `message`, Dash0 rule annotations, double-quoted because the text
  contains `: `). `tests/alert-text.test.sh` finds every alert in every golden (13 today) and
  requires its kind's text, rendered by `tests/alert_text_render.py`, byte for byte: a new alert
  arrives with its text, and `agents/terraform-gen.md`'s alert list per backend must name the
  same kinds as its golden. Links only where the backend's own resources build them: Grafana gets
  the dashboard URL and an Explore trace search on `var.tempo_datasource_uid` (its TraceQL query
  is run against the local Tempo by `tests/e2e/log-panel.sh`), New Relic the dashboard
  permalink, Datadog and Dash0 none. No backend has been seen showing the text in a
  notification.
- The dashboard's runtime row comes from `skills/terraform-patterns/runtime-panels.json`, the one
  table of runtime panels per language (metric, kind, unit, name stability, PromQL). The generator
  reads it and never writes a runtime query from memory. Add or change a panel there only: the
  trace-flow e2e forwards metrics to a `grafana/otel-lgtm` container (the `/otel-local` image,
  same pin) and runs EVERY query in the table per language (`tests/e2e/assert-runtime-panels.sh`),
  and `tests/runtime-panels.test.sh` pins the Grafana goldens to the table byte for byte
  (regenerate the block with `tests/runtime_panels_render.py`). Pick metrics that exist without
  an event having happened: `jvm.gc.duration` (a histogram, recorded only when a collection runs)
  failed the job on a run where the JVM had not collected yet and was replaced by
  `jvm.memory.used_after_last_gc`. Node.js's `v8js.gc.duration` panel is the same kind; it has been
  present on every run so far and is the first suspect if that job fails on a Node.js query.
  New Relic and Dash0 DERIVE their runtime queries from the same table by a fixed rule per
  backend (`terraform-patterns`; `tests/runtime_panels_render.py` renders all three and the
  goldens are pinned to it). Only the Grafana queries are run against data: for the other two,
  `terraform validate` proves the schema and, for Dash0 only, the live apply proves a real account
  accepts the dashboard (the job has never had Grafana or New Relic credentials: every run since
  2026-09-03 skipped them, so never write "applied to a real account" for those two without
  reading `gh run list --workflow tf-live-validate.yml` first); neither proves that a chart has
  data, and every derived panel says so. Datadog has no row (it renames runtime metrics on ingest,
  #121).

- Four guidance skills (`semconv-discipline`, `language-maturity`, `collector-topology`,
  `terraform-patterns`) are published in the Agent Skills format for `npx skills add
  radra23/otel-as-code-plugin` (#268), which scans `skills/`, `.agents/skills/` and
  `.claude/skills/`. Every other `SKILL.md` carries `metadata: internal: "true"` so the CLI hides
  it: a new Codex wrapper, command-only skill or contributor skill needs it too, and
  `tests/agent-skills.test.sh` fails without it. A published skill keeps to the spec's frontmatter
  keys (`version` lives under `metadata`), never uses `${CLAUDE_PLUGIN_ROOT}`, and ships every data
  file it names in its own folder.
- `evals/routing/` measures whether a fresh session picks this plugin (`claude plugin eval` for
  only-this-plugin, `run-headless.sh` for a full personal plugin set, one scorer `score.py` for
  both). Run it before and after any command/skill `description` change; it is billed, so it is
  `workflow_dispatch` only. Don't loosen `score.py` to pass: its rules are pinned by
  `tests/routing-eval.test.sh`.

- Anthropic's plugin directory follows the `directory` branch, a slim build of `main` that
  `.github/workflows/directory-branch.yml` publishes with `scripts/build-directory.sh`: only what
  the plugin uses at run time (commands, agents, skills, the Claude Code hooks, the scripts named
  through `${CLAUDE_PLUGIN_ROOT}`, `backends.txt`, README, LICENSE). A new file a command or hook
  reaches through `${CLAUDE_PLUGIN_ROOT}` must be added to the build script; `tests/directory-build.test.sh`
  fails if it is missing. Hooks must name every program they run (literal `python3`/`python`, paths
  from `${CLAUDE_PLUGIN_ROOT}`): the directory blocks a hook whose program is computed. It also
  blocked an inline `py -c` that normalised a path (0.11.5, "Command path can't be followed"), while
  the same logic in a file run as `py "${CLAUDE_PLUGIN_ROOT}/hooks/<file>.py" ...` passes: put new
  hook logic in a plugin file, and check a preview of the slim build in the portal before any
  resubmission. Since 0.11.8 the build does not pass that check (write-guard's no-Python branch reads
  the file name with plain shell, which the portal's static check can't follow); that was accepted
  because the directory refuses the plugin by policy anyway, and must be revisited before submitting.
  The 0.11.7 submission was then refused by policy: from a non-Verified organization the directory
  accepts no command hooks and no scripts (only Markdown, text, JSON, YAML, images), so the plugin
  is not listed there; it ships through its own marketplace (see docs/listing/plugin-directory.md).

## Shell
- GitHub Actions runs `run:` blocks as `bash -eo pipefail`; reproduce CI shell logic with that, not the local zsh (zsh doesn't word-split unquoted `$VAR` — use literal args/arrays).
