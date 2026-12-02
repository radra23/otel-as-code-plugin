---
description: Read-only audit of existing OTel coverage, semconv conformance, and cardinality risks
argument-hint: "[--no-cache-write]"
---

# /otel-evaluate [--no-cache-write]

Read-only audit of existing OTel coverage. Does NOT write any application files.
Produces a structured gap analysis report.

## Flags
- `--no-cache-write` — scan into memory, audit, print the report, and write nothing to disk —
  not even `.claude/otel-context.json` (#212). The report itself has always been read-only; by
  default the RUN was not, because a stale-or-absent cache still gets scanned and written in
  Step 1, and Step 5 can still write audit findings back into the cache. Use this flag when
  evaluating someone else's repo, or any repo under a policy that nothing may be committed or
  left dirty, and no cache should exist on disk afterward either. Without it, behavior is
  unchanged from before this flag existed.

## Step 1: Load context

Check `.claude/otel-context.json`. Apply the freshness rule from `/otel-init` Step 1
(identity-input fingerprint, not `HEAD`). If stale or absent, dispatch
`otel-as-code:repo-context-scanner` **passing the existing cache as `priorContext`, `scanTime`
(the output of `date -u +%Y-%m-%dT%H:%M:%SZ`), `pluginVersion` (the `version` field from
`${CLAUDE_PLUGIN_ROOT}/.claude-plugin/plugin.json`), `contextSchemaPath`
(`${CLAUDE_PLUGIN_ROOT}/scripts/context-schema.json`, the ownership list it merges by), and
`pyRunnerPath` (`${CLAUDE_PLUGIN_ROOT}/scripts/py.sh`, the Python it hashes the fingerprint with) and `outputPath` (`.claude/otel-scan.json`, the file it writes its reply to, #377)**.

**Without `--no-cache-write`:** write what the scanner returns via `scripts/write_context.py`,
exactly as `/otel-init` Step 4 does (#211) — never by transcribing the JSON into a `Write` call. A
refresh is a merge, never a replace (see the cache ownership contract in
`agents/repo-context-scanner.md`).

**With `--no-cache-write` (#212):** `Read` the scanner's `.claude/otel-scan.json` (#377), keep that
JSON in context for the rest of this run, delete the file (`rm -f .claude/otel-scan.json`), and
skip `write_context.py` entirely — `.claude/otel-context.json` is left exactly as it was
found (absent stays absent; present and stale stays stale on disk, even though this run audits
the fresh in-memory result). Every later step in this command reads from the in-memory result,
not from disk, so this does not change what gets audited or printed — only whether anything
lands on the filesystem.

If the scan or the cache has **no services**, apply `/otel-init` Step 2's "Empty scan" rule:
print its message, write nothing, exit 0. Do this before the check below: "every service reports
no OTel" is vacuously true over an empty list, and it would send the user to `/otel-instrument`,
which cannot do anything here either.

First set aside the **Collector entries** (#372): services whose `instrumentableReason` contains
"is an existing OTel Collector deployment", the text the scanner writes for one (#176). A
Collector is infrastructure that telemetry flows through, never instrumented code, so its
`existingOtel` flags are always `false` and must not count as "this repo has no OTel". The check
below runs over the other services only. When it would exit with "No existing OTel
instrumentation detected" and there is at least one Collector entry, print Step 6's Collector
acknowledgement for each Collector instead, then name any remaining application services as
having no instrumentation yet (`/otel-instrument` for those), and exit. With no other services at
all there is nothing to check on disk: go straight to that acknowledgement.

Then decide whether there is anything to audit. If every service reports
`existingOtel.hasTraces = false` AND `hasMetrics = false` AND `hasLogs = false`, **verify that
on disk before believing it.** These flags are only as fresh as the last scan, and a cache that
predates `/otel-instrument` still says `false` — so the obvious sequence (instrument, then
evaluate) otherwise exits claiming the repo has no instrumentation moments after generating it.

Verification is cheap: check for an OTel dependency in each service's manifest (including
`*.csproj`/`*.fsproj`/`Directory.Packages.props` for .NET) and glob its subtree for
`tracing.*` / `telemetry.*` / `opentelemetry.*`:

```
grep -il '@opentelemetry/\|opentelemetry-\|Include="OpenTelemetry' <manifests>
```

The grep is **case-insensitive** (`-i`) and includes the .NET spelling on purpose: the .NET
package id is `OpenTelemetry` (capitalised, no `/`, no trailing `-`), so the Node/Python
alternatives alone silently miss a fully-instrumented .NET service and the command wrongly exits
"no instrumentation". Also grep the `*.cs` sources for `AddOpenTelemetry(` / `ActivitySource` /
`new Meter(` when the manifest matches, so a .NET service is audited from disk.

- If that finds nothing either, print "No existing OTel instrumentation detected. Use
  /otel-instrument to get started." and exit.
- If it finds something the cache does not reflect, the cache is wrong, not the repo. Say so —
  "cache reported no instrumentation but `api/src/tracing.ts` exists; auditing from disk" —
  refresh `existingOtel` for that service, and continue.

Verify the other direction too (#371). For every service whose cache says it HAS OTel (any of the
three flags `true`), check that at least one of its `existingOtel.bootstrapFiles` exists on disk.
A service whose `existingOtel.setupCall` is set and whose `setupCall.calledFrom` file exists passes
this check with no bootstrap file (#370: its setup lives in a package, whose name the grep above
may not match). If none does and the manifest grep above finds no OTel dependency for that service, the cache is
wrong in the other direction: a `recorded-by-command` entry outlived its files (instrumented on a
branch that is not checked out, or the files were deleted). Say so — "cache reported
instrumentation for <service> but none of `<bootstrapFiles>` exists; treating it as
uninstrumented" — set its three flags to `false` and its `bootstrapFiles` to `[]` for the rest of
this run (and in the cache, unless `--no-cache-write`), then apply the check above with the
corrected flags. In every other case, still drop the paths that do not exist from
`bootstrapFiles` (in the cache too, unless `--no-cache-write`). When some files exist, keep only
those. When none exists but the manifest still declares an OTel dependency, keep the flags, set
`bootstrapFiles` to `[]`, and say so: "<service> declares an OTel dependency but none of
`<bootstrapFiles>` exists; auditing the manifest only". The cache never keeps a bootstrap path
that is gone, and Step 2 never reads a path this check did not find.

## Step 2: Collect existing OTel files

Build the read list in this order. **`sdkPackages` is not part of it**: it holds npm/PyPI
specifiers (`@opentelemetry/sdk-node@^0.221.0`), not paths, and there is nothing there to open.

1. `context.services[i].existingOtel.bootstrapFiles` — the files that construct or configure
   the SDK. This is the field that answers the question, and it is populated by the scanner.
   Add `existingOtel.apiCallSites`: hand-written files that use or extend OTel (API call sites,
   custom processors, the data files behind them). They are not bootstrap, but an audit that
   skips them misses real findings and miscounts who calls what.
2. `context.services[i].existingOtel.wiredInto` plus the service's `runnableEntry` — an audit
   has to see whether the bootstrap is actually reached. A helper that no file imports is
   instrumentation that never runs, and that is invisible if you only read the bootstrap.
   **`runnableEntry` is not always a repo file** — for `framework: nextjs` with no bootstrap yet,
   the scanner records the process-entry descriptor (`"next start"`, or
   `".next/standalone/server.js"` for a standalone build) instead, flagged in `derived.notes` as
   build output / not a repo file (#170). Check `derived.notes` for that flag before calling
   `Read` on it; skip the read (there is nothing to audit — no bootstrap exists) rather than
   erroring on a path that was never meant to be opened.
3. Files named in `derived.conformanceIssues[].file` — these carry an already-known problem, so
   they are the *last* place to look for new ones, not the first.

If `bootstrapFiles` is empty but Step 1 found OTel on disk, glob the service subtree yourself
rather than auditing nothing.

Read each file with the Read tool.

**Resolve `gitFileStatus` for every file in this read list (#222).** The auditor's dimension 8
(credential exposure) needs to know whether each file is git-tracked and gitignored, but the
auditor has no `Bash` tool and cannot run `git` itself — this command can, so do it here rather
than let the auditor guess or skip it:

```bash
for f in <each file in the read list>; do
  tracked=false; git ls-files --error-unmatch "$f" >/dev/null 2>&1 && tracked=true
  gitignored=false; git check-ignore -q "$f" && gitignored=true
  # record gitFileStatus[f] = {tracked, gitignored}
done
```

Build `gitFileStatus` as `{"<file>": {"tracked": bool, "gitignored": bool}}` for every file read
above; pass it to the auditor in Step 4.

## Step 3: Verify the bootstrap actually initializes

The auditor has **no `Bash` tool** (`Read`, `Grep`, `Glob` only), so it can only read whether a
bootstrap's setup call is wrapped in a `try`/`except` (or `try`/`catch`) — it cannot tell whether
that wrapper is CATCHING something. A setup function that raises and is silently swallowed
leaves every provider on the OTel API's own no-op default: the app keeps running, nothing throws,
and from source alone this reads identical to a correctly-guarded, correctly-initialized
bootstrap. Reading `try`/`except` as a clean bill of health is exactly backwards — it is a reason
to verify, not a reason to skip verifying (#194). This command has `Bash`; the auditor does not,
so this check runs here and is passed down as a fact.

Applies to **Node.js and Python** bootstraps only (the two the bug was reported against); skip
for other languages. For each service with a non-empty `existingOtel.bootstrapFiles`, or with an
`existingOtel.setupCall` (the scanner's record of a setup function the app calls, see below):

Run the smoke only if the SDK dependencies are installed: `node_modules` for Node.js; for Python,
a virtualenv in the service (`.venv`/`venv`) with its OWN interpreter (`bin/python`, or
`Scripts/python.exe` on Windows). A folder with packages but no interpreter (a `pip --target`
directory) is not one: running the system Python against it found `opentelemetry` in the global
site-packages and reported a health the service does not have (#370). If not installed, DO NOT
fail and DO NOT assume health — record `{"checked": false, "reason": "<what is missing>"}` for
that service and say verification was skipped. (Mirrors `/otel-instrument` Step 7's deferral, but the stakes differ: a
deferred check there means "unverified since generation"; here it means "unknown — do not let the
auditor imply this is healthy" #194.)

Then check that what is installed is what the lockfile says (#370: a field run found
`@opentelemetry/api` 1.9.1 in `node_modules` with 1.10.0 locked, so the check measured code the
service does not ship). From the repo root:
```
bash "${CLAUDE_PLUGIN_ROOT}/scripts/py.sh" "${CLAUDE_PLUGIN_ROOT}/scripts/deps_match.py" --root <repo root> --service-root <rootDir> --language <nodejs|python>
```
It only reads files (the lockfile, `node_modules/*/package.json`, the virtualenv's `*.dist-info`
folders) and prints one JSON object. On `"match": false`, do not run the check: record
`{"checked": false, "reason": "installed deps differ from lockfile: <package> <installed> vs
<locked>, ..."}` (`installed` `null` reads "not installed") and tell the user to reinstall. On
`true`, run it. On `null` (no lockfile or no pins to compare), run it too, and add the script's
`reason` to the result as `"lockfile": "<reason>"`, so the auditor knows the installed versions
were not compared.

The check: import the bootstrap, then ask each provider whether it is a REAL SDK-registered
provider or still the API package's own no-op/proxy default. The default placeholder for every one of
traces/metrics/logs lacks a working `shutdown` method; the real SDK-registered provider in both
languages always has one. Node.js needs two more steps, both measured on `@opentelemetry/api`
1.10.0 with `sdk-node` 0.301.2 (`tests/e2e/evaluate-health.sh` runs the snippet below on the
golden bootstrap). `trace.getTracerProvider()` always returns the API's `ProxyTracerProvider`,
with the SDK's provider as its delegate, so the check reads `getDelegate()` (#369: testing the
proxy itself reported `traces: false` for every healthy service). With nothing registered, the
delegate is the no-op provider, which has no `shutdown` either. Logs moved into
`@opentelemetry/api` itself (`api.logs`), and the current SDK no longer registers through
`@opentelemetry/api-logs`, so the check reads both and counts either one. This is more robust than checking a class name (names drift across SDK
versions — this project's own earlier attempt via `addSpanProcessor` did not survive contact with
the installed package; `shutdown` did). Re-verify against the installed version if this ever
looks wrong — do not assume it holds forever.

**Run both with a dummy endpoint**, `OTEL_EXPORTER_OTLP_ENDPOINT=http://127.0.0.1:9` (nothing
listens on port 9), as the commands below do (#370). A bootstrap that turns export off when no
endpoint is set (this plugin's own goldens do: every exporter is `none`, so no provider is
registered) otherwise reads as all-`false`, a failure by design rather than a broken setup. The
dummy endpoint also keeps a real one from your shell receiving smoke-test data. Set nothing else:
forcing `OTEL_*_EXPORTER=otlp` would switch on a signal the bootstrap keeps off on purpose (logs,
in both goldens), and its `false` is the correct answer.

- **Python** (`cd` to the service's `rootDir` first; `<venv-python>` is the virtualenv's own
  interpreter found above; adjust the import to the bootstrap's module name without `.py`). `-I`
  keeps `PYTHONPATH` and the user site-packages out, so only the virtualenv's packages count; it
  also drops the current directory from the path, which the first line puts back:
  ```
  OTEL_EXPORTER_OTLP_ENDPOINT=http://127.0.0.1:9 <venv-python> -I -c "
  import json, os, sys; sys.path.insert(0, os.getcwd())
  import <bootstrap_module>
  from opentelemetry import trace, metrics
  from opentelemetry import _logs
  report = {}
  for signal, provider in (
      ('traces', trace.get_tracer_provider()),
      ('metrics', metrics.get_meter_provider()),
      ('logs', _logs.get_logger_provider()),
  ):
      report[signal] = hasattr(provider, 'shutdown')
  print(json.dumps(report))
  "
  ```
- **Node.js** (adjust the `require` path to the bootstrap file; `@opentelemetry/api-logs` may not
  be a dependency — fall back to `{logs: null}` if the `require` throws):
  ```
  OTEL_EXPORTER_OTLP_ENDPOINT=http://127.0.0.1:9 node -e "
  (async () => {
  require('./tracing.js');
  const api = require('@opentelemetry/api');
  const real = (p) => (typeof p.getDelegate === 'function' ? p.getDelegate() : p);
  const has = (p) => typeof real(p).shutdown === 'function';
  const report = {
    traces: has(api.trace.getTracerProvider()),
    metrics: has(api.metrics.getMeterProvider()),
  };
  let logsApi = null;
  try { logsApi = require('@opentelemetry/api-logs').logs; } catch {}
  report.logs = api.logs || logsApi
    ? [api.logs, logsApi].some((l) => l && has(l.getLoggerProvider()))
    : null;
  console.log(JSON.stringify(report));
  })();
  "
  ```

**When the bootstrap only defines a setup function** (#370). A bootstrap module, or a package (an
internal OTel distro), can define `configure_telemetry()` and leave the call to the app:
`function_app.py` calls it, or every consuming app does. Importing such a module registers
nothing, so the check above reads all-`false` for a healthy service, and a package-only setup has
no `bootstrapFiles` at all, so the check never ran. The scanner records the call it found as
`existingOtel.setupCall` (`module`, `function`, `calledFrom`, `package`; see
`agents/repo-context-scanner.md`). When it is set, make the call the app makes: replace the
import line of the snippet above with the block below, `<setup_module>` and `<setup_function>`
taken from `setupCall`. A function with required parameters is not called with invented
arguments: the block prints `{"checked": false, "reason": "setup function takes required
arguments: ..."}`, which is the result to record. When `setupCall.package` is set and the package
is not installed in the virtualenv or `node_modules`, record `{"checked": false, "reason":
"setup package <package> is not installed"}` instead of running anything.

- **Python, `setupCall` set** (replaces `import <bootstrap_module>`):
  ```
  from <setup_module> import <setup_function> as setup
  import inspect
  need = [p for p in inspect.signature(setup).parameters.values() if p.default is p.empty and p.kind not in (p.VAR_POSITIONAL, p.VAR_KEYWORD)]
  if need: print(json.dumps({'checked': False, 'reason': 'setup function takes required arguments: ' + str(inspect.signature(setup))})); sys.exit(0)
  setup()
  ```
- **Node.js, `setupCall` set** (replaces `require('./tracing.js');`; `<setup_module>` is a
  relative path such as `./src/telemetry.js`, or the package name):
  ```
  const setup = require('<setup_module>').<setup_function>;
  if (setup.length > 0) { console.log(JSON.stringify({ checked: false, reason: 'setup function takes required arguments: ' + setup.length })); return; }
  await setup();
  ```

If the import itself throws (an escaping exception — the bootstrap has no fallback, or the
fallback itself is broken), that is a DIFFERENT, more severe finding the auditor's existing
checks already cover (a throw that breaks the app); record `{"checked": true, "importError":
"<message>"}` for that service and let the auditor's own dimension 6 report it.

**Except a TypeScript source Node cannot load as it stands** (#370). A `.ts`/`.mts`/`.cts`
bootstrap runs compiled in production, and `node` loading the source directly can fail where `tsc`
does not: `ERR_IMPORT_ATTRIBUTE_MISSING` for a `.json` import without `with { type: 'json' }`,
`ERR_UNKNOWN_FILE_EXTENSION`, or a `SyntaxError` on syntax Node's type stripping does not support.
That says nothing about the app. Require the compiled output instead when it exists (the
`tsconfig.json` `outDir`, e.g. `dist/tracing.js`); otherwise record `{"checked": false, "reason":
"TypeScript source not loadable by node directly: <error code>"}`, never `importError`.

Record the result per service as `bootstrapHealth[serviceId]` — `{"checked": bool, "traces":
bool|null, "metrics": bool|null, "logs": bool|null}` (or the `importError` shape above), with a
`"reason"` whenever `checked` is `false`, so the auditor can say why verification was skipped —
to pass to the auditor in Step 4.

## Step 4: Dispatch brownfield-auditor

Pass to `otel-as-code:brownfield-auditor`:
- `context`: loaded context JSON
- the list of read OTel source files, with their paths
- `scanTime`: run `date -u +%Y-%m-%dT%H:%M:%SZ` right before this dispatch and pass its output
  (#226). The auditor has no clock — without this it stamps its report's `Scanned:` line from
  memory, which reads as a plausible date but isn't the real one, exactly the #202/#177 failure
  shape this plugin avoids everywhere else a subagent needs the current time.
- `semconvVersion`: the `SEMCONV_VERSION` from the `semconv-discipline` skill (read it here — the
  auditor has no `Skill` tool, and without this it stamps a version from memory: a report that
  read `1.27.0` while the pin was `1.44.0` is exactly the failure to prevent).
- `semconvGuidancePath`: `${CLAUDE_PLUGIN_ROOT}/skills/semconv-discipline/SKILL.md` — the auditor
  `Read`s it for the OLD→NEW attribute table and the high-cardinality list.
- `languageMaturityPath`: `${CLAUDE_PLUGIN_ROOT}/skills/language-maturity/SKILL.md` — the auditor
  `Read`s it (no `Skill` tool of its own) to check each service's installed instrumentation
  packages against the per-runtime maturity matrix and flag any that are below Stable while their
  siblings are Stable (e.g. a Beta-pinned `OpenTelemetry.Instrumentation.EntityFrameworkCore`).
  Mirrors what `/otel-instrument` already passes its generator subagent.
- `cachedJudgements`: `services[i].derived` for each service — passed explicitly as **claims to
  re-verify, not findings to inherit**. Include each block's `guidanceVersion` so the auditor
  can see which predate the current `SEMCONV_VERSION`.
- `bootstrapHealth`: the per-service result from Step 3 — passed as a **fact the auditor cannot
  derive itself** (it has no `Bash` tool), the same relationship `cachedJudgements` has, just in
  the opposite direction: that one is a claim to re-verify, this one is a verification already
  done. `checked: false` means "unknown", not "healthy" — the auditor must say verification was
  skipped, never imply a clean bill of health from an absent check (#194).
- `gitFileStatus`: the map built in Step 2 — another fact the auditor cannot derive itself (no
  `Bash` tool), used by dimension 8 (credential exposure) (#222).

## Step 5: Display the report

**First, resolve the "ever-committed" fact the auditor deferred (#222).** For each `[CD-...]`
finding in the report (dimension 8, credential exposure), the auditor named a file:line but could
not run `git log --all -S'<literal>'` itself (no `Bash` tool) — and should not have echoed the
literal into its own report just to make this checkable later. Re-read that exact file:line
yourself (you already have `Read`), extract the value at that location, and run:

```bash
git log --all -S'<the literal you just read>' --oneline | head -1
```

If that prints a commit, the key has been committed at some point regardless of its current
`tracked`/`gitignored` state — upgrade that finding's severity to `CRITICAL` ("real credential
committed to history") in the printed output and show the commit as evidence. If it prints
nothing, annotate the finding as "ever-committed: no (confirmed)" rather than leaving the
auditor's "not checked" wording, since it has now been checked. Do this before printing anything
below — a reader should never see a MEDIUM credential finding that a quick history search would
have shown is actually an incident.

Print the audit report returned by the subagent verbatim, with the Step 5 annotations above
applied to any `[CD-...]` findings.

**With `--no-cache-write` (#212), stop here — do not write anything below.** The report has
already been printed from the in-memory result; writing the findings back would be the one
filesystem write this flag exists to prevent, including on a repo where `.claude/otel-context.json`
did not exist before this run.

**Without the flag: write the audit's findings back into the cache, mechanically (#373).** The
auditor ends its report with an `otel-writeback` block (see `agents/brownfield-auditor.md`, "The
write-back block"). Apply it with `scripts/apply_audit.py`; never edit the cache by reading
statuses out of the prose. That is how write-back used to work, and across 9 field audits it
dropped notes promoted to findings, splits, category moves, refuted notes, and entries outside
`CV`/`CR` (#214, #373). The rules now live in the script, keyed on each entry's `target`:
`new` adds an entry (`"source": "auditor"` on a `conformanceIssues` one), `corrected` updates the
match in place, `refuted` marks a `conformanceIssues` entry `"refuted": true` with `refutedAt` and
`reason` and never deletes it (#226: it is the record that the claim was considered; a refuted
entry is excluded from every count and shown only in the auditor's "Cached judgements re-checked"
block) and removes a refuted attribute key or note, and `replaces` removes the entries a split
or a promotion supersedes. Pipe the block, copied verbatim, to the script, then write its output
through `write_context.py` with `--edit` (the cache keeps its scan's `scannedAt` and
`pluginVersion`):

```bash
bash "${CLAUDE_PLUGIN_ROOT}/scripts/py.sh" "${CLAUDE_PLUGIN_ROOT}/scripts/apply_audit.py" \
  --cache .claude/otel-context.json --now "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
  --out .claude/otel-scan.json <<'OTEL_AS_CODE_WRITEBACK_EOF'
<the otel-writeback block's JSON array, verbatim>
OTEL_AS_CODE_WRITEBACK_EOF
```

It prints one line per entry (`APPLIED`, `SKIP`, or `WARN` for an entry whose `match` is not in
the cache, which is skipped rather than guessed at) and then `OK`. Show the `WARN` lines to the
user. When it says `nothing to write`, stop: printing the report is enough. Otherwise:

```bash
bash "${CLAUDE_PLUGIN_ROOT}/scripts/py.sh" "${CLAUDE_PLUGIN_ROOT}/scripts/write_context.py" \
  --input .claude/otel-scan.json --output .claude/otel-context.json \
  --existing .claude/otel-context.json --edit
```

If the report has no `otel-writeback` block, write nothing and say so ("the audit returned no
write-back block; the cache was not updated"), rather than deriving one from the prose. If the
script refuses the block (malformed JSON, an unknown status or target), show its one-line reason
and leave the cache as it is.

## Step 6: Offer next steps (but do NOT apply them)

This report is read-only. Print the finding IDs alongside the options, so applying a subset is
possible:

```
This report is read-only. To apply what it found:

  /otel-instrument --fix SC-2,SH-1     apply just these findings, in place
  Edit manually                        see the file:line references above

  /otel-instrument --force             ⚠ FULL regeneration of the bootstrap files.
                                       This overwrites them, discarding hand edits.
```

**If the audited service has `generatorSupported: false`** (a third-party binary/image with no
application source — see `deployment-remediation/SKILL.md`), `/otel-instrument` is not the next
step at all; it explicitly refuses this service. Point at the deployment-config equivalent
instead:

```
This report is read-only. <name> has no application source for /otel-instrument to bootstrap —
to apply what it found:

  /otel-remediate --service <id>       propose a deployment-config diff (env vars) for this
                                       service's native OTel support (v1: Keycloak only)
```

If the target isn't one `/otel-remediate` v1 supports (anything other than Keycloak today), say
so plainly rather than offering a command that will just refuse — name the findings as manual
work: "no automated remediation path yet for this target; apply the findings above by hand."

**If the service is existing Collector infrastructure** (the scanner's `instrumentableReason`
says so — see "Terraform helm_release / kubernetes_manifest" in `repo-context-scanner.md`, #176),
do NOT offer `/otel-remediate` — there is nothing to remediate on a Collector the way there is on
Keycloak; it already routes telemetry, it does not need instrumenting. Acknowledge it plainly
instead:

```
<name> is existing OTel Collector infrastructure (chart <chart>, image <image>), defined in
<file> — not a telemetry source to instrument or a /otel-remediate target. This is why it showed
up here rather than nothing: a repo whose only OTel footprint is infra like this would otherwise
report "no OTel detected" with services: [], which is wrong.

If /otel-collector would generate a new config for this repo, check this release's own `values`
first — editing it directly may be more appropriate than adding a second, disconnected config.
```

This is also the fix for the specific failure mode #176 reported: an infra-only repo (no
application source anywhere) used to come back with an empty `services` list and hit the
"Empty scan" exit in `/otel-init` Step 2 before ever reaching this command's own checks above —
the scanner creating this entry at all is what keeps that path from firing. Step 1 sends a repo
whose only OTel is a Collector straight here (#372); without that, its all-`false` flags made Step
1 exit with "No existing OTel instrumentation detected" and this message never showed.

**Say the `--force` caveat plainly; do not offer it as the default route.** By the time an audit
is worth running, the bootstrap has usually been hand-refined, and this report is often the
evidence that those refinements are *correct* — a handler wrapper for a runtime with no inbound
HTTP server, a `none` exporter path, a bounded `error.type`, a deliberately excluded liveness
probe. A literal `--force` discards all of it, and the closing recommendation of the audit would
be what caused the loss.

So when the audit confirmed local decisions as correct, name them here, e.g.:

```
  Before any --force: this audit confirmed 12 deliberate decisions in api/src/telemetry.ts
  as correct. Regeneration will not reproduce them. Back the file up, or use --fix.
```

The write-guard hook will still prevent an accidental overwrite without `--force`.

## Step 7: Offer optional live verification via a connected vendor MCP

**Enrichment only, never required.** Same rule as `/otel-backend` Step 7: an unavailable or
unconnected MCP is never a finding and never blocks anything here either. The difference from
that step is what gets offered. `/otel-backend` can only offer to confirm a Terraform resource
exists, since it never applies; this audit runs against a service that may ALREADY be exporting
telemetry right now, so the useful check is whether data is actually arriving, not whether a
dashboard was created.

**Only offer this when there is a specific vendor to name, never generically.** Determine the
vendor the same way dimension 10 and `/otel-backend`'s own output convention do: look for
`infra/observability/<vendor>/` (any vendor in `backends.txt`) anywhere in the repo. If none
exists, skip this step entirely. There is no vendor to name, and a generic "connect some MCP"
suggestion with nothing concrete behind it is exactly the noise this rule exists to avoid.

**Also require a real signal that telemetry could be flowing right now.** If every audited
service's `existingOtel.endpointConfigured` is `false` or `null`, skip this step too. The
report above already surfaces that gap as a finding, and offering to "confirm data is arriving"
for a service with nowhere to send it to would be confusing, not useful.

When both hold (a vendor directory exists AND at least one audited service has
`endpointConfigured: true`), check whether an MCP matching that vendor is connected the same way
`/otel-backend` Step 7 does (search available tools for a name containing the vendor, not a
coincidental match on an unrelated tool), then:

- **A matching MCP is connected:**
  ```
  Tip: a <Vendor> MCP is connected. Want me to check whether <service>'s telemetry is actually
  arriving at <Vendor> right now, not just configured to?
  ```
  Name the real service(s) with `endpointConfigured: true`, not a generic placeholder.
- **No matching MCP is connected:**
  ```
  Tip: connecting a <Vendor> MCP would let me confirm <service>'s telemetry is actually arriving
  at <Vendor>, not just configured to. Not required.
  ```

**Never call any MCP tool in this step.** Detection only, exactly as `/otel-backend` Step 7
requires. The offer is for a later turn the user explicitly asks for, never attempted here.
