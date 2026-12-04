#!/usr/bin/env bash
# tests/hooks/dogfooding-regression.test.sh
# Locks three dogfounding fixes that live in PROMPT / GOLDEN text — not in executable code, so a
# later edit to the scanner prompt or a golden could silently delete them and no other test would
# notice. Each check ties the authored RULE to the FIXTURE / golden that exercises it (the
# freshness-contract pattern): if either half is removed or they drift apart, this fails.
#   #91 — a Blazor WASM project must classify runtime: browser (not server-side dotnet).
#   #94 — a .NET project with no host builder must be generatorSupported: false (inScope stays true).
#   #99 — generated resource identifiers must sanitize npm-scoped service names (service_slug),
#         while query filters keep the raw service.name.
#   #102/#103/#104 — three live-apply-verified Dash0 bugs: dash0_dataset must never default to
#         "production"; a folder-path annotation needs a leading '/'; the auth token needs
#         management/write scope, not ingestion-only.
#   #109 — dash0_check_rule's check_rule_yaml must be a full PrometheusRule document (one group,
#         one rule), not a flat alert body — caught by the first live tf-live-validate run.
#   #107 — /otel-collector --public wires bearertokenauth into the OTLP receiver (both grpc and
#         http), token from an env var; the default (non-public) config stays auth-free.
#   #124 — two proactive hardening checks, not a live bug: (a) the scanner's deploymentEnvConfigured
#         field must exist and instrumentation-gen/brownfield-auditor must both act on it (elevate
#         an unprovisioned DEPLOYMENT_ENV to a warning / finding, not a buried doc note); (b) a
#         pre-existing Next.js onRequestError export must be checked against frameworkVersion, since
#         the hook doesn't exist before Next.js 15.
#   #120 — /otel-instrument --fix must only mechanically rewrite a CV finding when the OLD->NEW
#         table says it's a safe key rename; a value-shape change (http.target splitting into
#         url.path + url.query; peer.service not being a rename at all) must be refused and
#         reported, never guessed.
#   #136 — the reserved-namespace collision rule must be a two-part test (reserved first segment
#         AND not itself a registered attribute), not a first-segment-only match — otherwise it
#         flags OTel's own registered attributes (user.id, session.id, error.type) as errors.
#   #132 — /otel-business-attrs Step 3 must not re-derive service.name from the manifest; the
#         scanner already resolved it under its ladder (#57) and Step 3 re-deriving it at
#         auto-write confidence silently overwrote the correct observed name.
#   #122 — four codebase shapes the prompts author rules for but no fixture exercised:
#         azure-functions (the serverless no-SERVER-span gap), an npm-workspaces monorepo mixing
#         a browser SPA with two node services, aws-lambda, and gcp-cloud-functions. Rule and
#         repro pinned together. Adding the GCP fixture found a real guidance bug: the serverless
#         section lumped all three FaaS hosts together as "no inbound HTTP server", but the Node
#         Functions Framework runs a real in-process Express server, so the prescribed
#         withServerSpan() wrapper would have emitted a SECOND SERVER span per request.
#   #122b — non-npm monorepo layouts. Member resolution existed only for npm `workspaces`;
#         pnpm (services/*), Go multi-module (go.work) and Maven multi-module (<modules>) each
#         went undetected as ONE service — the aggregator or the root — while every real service
#         was missed. Two shapes must not be conflated: several go.mod means several services,
#         but one go.mod with cmd/<name> is one service with several binaries.
#   #134/#135 — a Python CLI's instrumentation-gen contract must (a) know a standalone service can
#         be a multi-entry-point CLI tool (cliEntryPoints), not just a single process, and (b)
#         never decorate a Click Group's own callback — Click invokes the group callback and
#         returns from it BEFORE separately invoking the chosen subcommand, so a decorator there
#         produces a zero-duration span and tears down telemetry before the subcommand runs.
#   #149 — /otel-backend's confirmation prompts had no defined behavior when no one can answer
#         (CI, another agent). A caller could only hang or silently skip. --yes makes the skip
#         explicit and visible (a `↷ --yes:` line, plus a main.tf header stamp for unconfirmed
#         business attributes); without --yes, an unanswerable prompt stops instead of assuming yes.
#   #148 — /otel-backend had no metric names for workloads without an OTel SDK (Micrometer/Quarkus,
#         Keycloak, blackbox/node exporters), so dashboards guessed or shipped empty panels. The
#         skill now catalogs names verified against each exporter's source, and requires filtering
#         by the scrape job (the prometheus receiver maps job_name -> service.name -> job).
#   #147 — Grafana notification routing had no guidance. Verified: provider >= 4.6.0 has webhook
#         `headers`/`payload`; ntfy >= 2.14.0 reads Grafana's payload via ?template=grafana;
#         grafana_notification_policy overwrites the whole routing tree, so route per rule.
#   #203 — the scanner stated unverified conclusions as findings: a dotnet generatorSupported:false
#         reason asserted about an entry point it never read (csproj-only evidence can rule the
#         positive case IN but never OUT — a vertical-slice Host/Domain/Infrastructure layout can
#         put the Hosting package reference on a referenced project, not this one), and a `host`
#         inferred from a workflow FILENAME with confidence left exactly as high as if the content
#         had been read. Fix: reading the entry point is now mandatory before the negative dotnet
#         reason, and a new `hostConfidence` field is lowered (with a notes entry) whenever `host`
#         rests on a filename pattern rather than content actually read.
#   #202 — the scanner has no clock, so `scannedAt`/`observedAt`/`derivedAt` were filled in from the
#         schema's `<ISO-8601>` example literal, producing midnight every time (two same-day scans
#         indistinguishable). Fix: the dispatching command now computes `scanTime` (`date -u
#         +%Y-%m-%dT%H:%M:%SZ`) and passes it in; the scanner copies it verbatim instead of
#         inventing a time. The two direct-write sites that are NOT the scanner (otel-init.md's
#         otel-services.json, otel-instrument.md's post-write cache update) run `date` themselves,
#         since the main agent has a clock the subagent does not.
#   #213 — endpointConfigured only checked for the bare OTEL_EXPORTER_OTLP_ENDPOINT literal in the
#         deployment config files themselves, so (a) an OTLP endpoint set via the three per-signal
#         vars, or provisioned centrally through a k8s envFrom/valueFrom reference to a ConfigMap
#         or Secret defined elsewhere in the repo (Terraform's kubernetes_config_map/secret is a
#         common case), read as a false "not configured"; and (b) a service that really has no
#         endpoint anywhere surfaced no finding at all, identical to "configured somewhere unread".
#         Fix: count the per-signal vars; follow envFrom/valueFrom to the ConfigMap/Secret it names
#         (resolve if defined in-repo, else null + a notes entry — never false for an unresolved
#         reference); and add a conformanceIssues warning when a service is instrumented but
#         endpointConfigured resolves to a definite false.
#   #214/#193 — /otel-evaluate Step 4 only ever wrote a REFUTED cached judgement back to the cache;
#         a `new` finding the auditor reported (an unprefixed custom attribute the scanner's
#         naming rule can't see; a cardinality risk from a value's origin rather than its name) was
#         printed in the report and then dropped, leaving derived.conformanceIssues /
#         highCardinalityAttributes exactly as thin as before the audit ran. Fix: apply all four
#         auditor statuses (new/confirmed/refuted/corrected), scoped to CV/CR findings, deduped by
#         (file, violation) / by key; new entries carry source:"auditor" so a reader can tell them
#         apart from source:"scanner" ones; derivedAt is re-stamped with a real date -u run.
set -uo pipefail
cd "$(dirname "$0")/../.."
pass=0; fail=0
check() { if eval "$2"; then echo "PASS: $1"; pass=$((pass+1)); else echo "FAIL: $1"; fail=$((fail+1)); fi; }
source tests/hooks/lib/maturity-status.sh   # maturity_status, read by table row (#259)
source tests/hooks/lib/prose.sh             # prose / flat: phrases match across line breaks (#259)

SCANNER="agents/repo-context-scanner.md"
INIT="commands/otel-init.md"
BLAZOR="fixtures/dotnet-blazor-wasm"
TESTPROJ="fixtures/dotnet-testproject"

# --- #91: Blazor WASM → browser ------------------------------------------------------------------
# The scanner's browser rule must name the WASM SDK, AND the fixture must carry it — the pair keeps
# the rule and its repro in lockstep. If the rule is deleted, browser classification reverts to the
# subagent guessing (the bug); if the fixture loses the SDK, it stops reproducing.
check "#91 scanner browser rule names the Blazor WASM SDK" \
  'grep -q "Microsoft.NET.Sdk.BlazorWebAssembly" "$SCANNER"'
check "#91 blazor fixture carries that exact SDK (repro intact)" \
  'grep -q "Microsoft.NET.Sdk.BlazorWebAssembly" "$BLAZOR/portal-web.csproj"'
check "#91 scanner dotnet row excludes Blazor (cross-ref)" \
  'prose "$SCANNER" | grep -qiE "except.{0,80}blazor|blazor.{0,80}(browser|see that row)"'
check "#91 framework enum gained a .NET value (blazor)" \
  'grep -q "blazor" "$SCANNER"'

# --- #94: no host builder → generatorSupported:false ---------------------------------------------
# The scanner's dotnet generatorSupported gate must name host-builder evidence, AND the test
# fixture must be a hostless test project.
check "#94 gate names Microsoft.NET.Sdk.Web host evidence" \
  'grep -q "Microsoft.NET.Sdk.Web" "$SCANNER"'
check "#94 gate names a host-builder call (IHostBuilder / CreateApplicationBuilder)" \
  'grep -qE "IHostBuilder|CreateApplicationBuilder|WebApplication.CreateBuilder" "$SCANNER"'
check "#94 gate accounts for IsTestProject" \
  'grep -q "IsTestProject" "$SCANNER"'
check "#94 test fixture IS a test project" \
  'grep -q "IsTestProject" "$TESTPROJ/Fillr.WebTests.csproj"'
check "#94 test fixture has NO host builder (the disqualifying fact)" \
  '! grep -rqE "WebApplication.CreateBuilder|Host.CreateApplicationBuilder|Host.CreateDefaultBuilder|IHostBuilder" "$TESTPROJ"'

# --- #207: a user-owned scopeOverride survives re-scan; IsTestProject/tests-perf-tools is a
# suggestion to the user, never an automatic inScope:false ---
check "#207 scopeOverride is registered as a user-owned field in the cache ownership contract" \
  'grep -qF "services[].scopeOverride" "$SCANNER" && prose "$SCANNER" | grep -qF "NEVER reset to null or \`[]\`" \
   && python3 -c "import json,sys; sys.exit(0 if \"scopeOverride\" in json.load(open(\"scripts/context-schema.json\"))[\"services\"][\"user\"] else 1)"'
check "#207 scanner applies scopeOverride:out to force inScope:false regardless of detection" \
  'prose "$SCANNER" | grep -qiF "set \`inScope: false\` here regardless of the above"'
check "#207 scanner treats IsTestProject/tests-perf-tools evidence as a suggestion, never automatic" \
  'prose "$SCANNER" | grep -qF "Test/tooling evidence is a suggestion, never an automatic" \
   && prose "$SCANNER" | grep -qF "Do not set \`inScope: false\` from this evidence alone"'
check "#207 dotnet-testproject fixture (IsTestProject=true) is exactly the evidence the new suggestion rule looks for" \
  'grep -qF "IsTestProject" "$SCANNER" && grep -qF "IsTestProject" "$TESTPROJ/Fillr.WebTests.csproj"'
check "#207 otel-init Step 3 offers a persistent exclude verb, distinct from remove" \
  'prose commands/otel-init.md | grep -qF "exclude <N>" && prose commands/otel-init.md | grep -qiF "survives re-scans"'
check "#207 otel-init explains WHY hand-editing inScope directly never stuck" \
  'prose commands/otel-init.md | grep -qiF "unlike hand-editing \`inScope\` itself, which is scanner-owned"'

# Both new .NET fixtures are greenfield — no OTel *packages* (a prose mention in a comment is
# fine; what matters is no dependency), so they exercise the classifier, not coexistence.
check "new .NET fixtures declare no OTel package reference (greenfield)" \
  '! grep -rqiE "Include=\"OpenTelemetry|@opentelemetry" "$BLAZOR" "$TESTPROJ"'

# --- #99: npm-scoped service name sanitized in identifiers, raw in queries ----------------------
# Position-aware, not substring-only (a #138-critique finding: a plain grep -q for both strings
# anywhere in the file would still pass if the split were reversed — slug in the query, raw name
# in the identifier — which is exactly the bug #99 fixed). Each check below pins WHICH kind of
# line each form is allowed to appear in, not just that it appears somewhere.
for g in dash0 grafana; do
  SNAP="tests/snapshots/$g/main.tf.snap"
  check "#99 $g golden defines a service_slug local" \
    'grep -q "service_slug" "'"$SNAP"'"'
  check "#99 $g golden uses local.service_slug in an identifier position (uid/name/alert), not a query" \
    'grep -qE "(uid|name)[[:space:]]*=.*local\.service_slug|alert:.*\\\$\{local\.service_slug\}" "'"$SNAP"'"'
  check "#99 $g golden's service_slug NEVER leaks into a query/expr line (would silently break the query)" \
    '! grep -E "expr|query" "'"$SNAP"'" | grep -q "service_slug"'
  # The split is the point: identifiers slugged, but the raw var.service_name MUST survive in
  # query filters / titles (grafana filters by job=, dash0 by service_name= — both interpolate
  # the raw value). If everything were slugged, the queries would stop matching the emitted name.
  check "#99 $g golden still references the RAW var.service_name WITHIN a query/expr line (queries/titles unslugged)" \
    'grep -E "expr|query" "'"$SNAP"'" | grep -q "var.service_name"'
done

# --- #109: check_rule_yaml must be a full PrometheusRule doc, not a flat alert body -------------
DASH0_SNAP="tests/snapshots/dash0/main.tf.snap"
PATTERNS="skills/terraform-patterns/SKILL.md"

for rule in error_rate latency; do
  check "#109 dash0 golden's $rule check_rule_yaml is a PrometheusRule doc" \
    'awk "/resource \"dash0_check_rule\" \"'"$rule"'\"/,/^}/" "$DASH0_SNAP" | grep -q "kind: PrometheusRule"'
  check "#109 dash0 golden's $rule check_rule_yaml has exactly one spec.groups entry" \
    '[ "$(awk "/resource \"dash0_check_rule\" \"'"$rule"'\"/,/^}/" "$DASH0_SNAP" | grep -cE "^\s*- name: Alerting")" -eq 1 ]'
  check "#109 dash0 golden's $rule check_rule_yaml has exactly one rule in that group" \
    '[ "$(awk "/resource \"dash0_check_rule\" \"'"$rule"'\"/,/^}/" "$DASH0_SNAP" | grep -cE "^\s*- alert:")" -eq 1 ]'
done
check "#109 dash0 golden uses a hyphen-based slug for metadata.name (DNS-1123, not service_slug)" \
  'grep -q "resource_name_slug" "$DASH0_SNAP"'
check "#109 resource_name_slug is hyphen-separated, not underscore" \
  'grep -A2 "resource_name_slug = " "$DASH0_SNAP" | grep -q '"'"'"-"'"'"''
check "#109 terraform-patterns documents the PrometheusRule envelope requirement" \
  'prose "$PATTERNS" | grep -qF "check_rule_yaml\` must be a full \`PrometheusRule\` document"'

# #103 — dataset default. The golden must default to "default", never "production" (the
# shared `environment` variable's default — the confirmed root cause of the bug: pattern-matching
# dataset onto environment). The authored guidance must say so explicitly, not just happen to
# have the right value in the golden — that's what stops a future regeneration from drifting.
check "#103 dash0 golden's dash0_dataset defaults to \"default\"" \
  'grep -A3 "variable \"dash0_dataset\"" "$DASH0_SNAP" | grep -q '"'"'default     = "default"'"'"''
check "#103 dash0 golden's dash0_dataset default is NOT \"production\"" \
  '! grep -A3 "variable \"dash0_dataset\"" "$DASH0_SNAP" | grep -q '"'"'default     = "production"'"'"''
check "#103 terraform-patterns explicitly warns against defaulting dataset to production" \
  'prose "$PATTERNS" | grep -qi "never default this to \\\\\"production\\\\\""'

# #104 — folder-path leading slash. Authored as a Key gotcha (the golden's own dashboard_yaml
# does not use this annotation, so the guard lives in prose, not a golden-value check).
check "#104 terraform-patterns documents the folder-path leading-slash requirement" \
  'prose "$PATTERNS" | grep -qF "folder-path\` annotation, if you add one, MUST start with a leading \`/\`"'

# #102 — auth token scope. Golden and guidance must agree (word-for-word, since the golden's
# description is meant to BE the authoritative text, copied verbatim per terraform-gen.md).
check "#102 dash0 golden's dash0_auth_token description mentions management/write scope" \
  'grep -q "management/write API access" "$DASH0_SNAP"'
check "#102 terraform-patterns' dash0_auth_token description matches (golden not drifted)" \
  'prose "$PATTERNS" | grep -qF "management/write API access"'

# --- #107: --public wires bearertokenauth into the OTLP receiver, never by default -------------
COLLECTOR_SKILL="skills/collector-topology/SKILL.md"
COLLECTOR_CMD="commands/otel-collector.md"
PUBLIC_GOLDEN="tests/snapshots/collector/otelcol-agent-public.yaml.snap"
BASE_GOLDEN="tests/snapshots/collector/otelcol-agent.yaml.snap"

# These two replace bare keyword-presence greps (grep -q -- "--public" / grep -q "bearertokenauth")
# that survive deletion of the actual behavioral instructions — caught by a 3-judge critique
# (.claude/reviews/pr-111-critique.md) that mutation-tested the original checks and found all
# three (grpc-only wiring, deleted --public apply block, deleted TLS-required text) still passed
# 37/37. Assert the RULE, not that the topic was mentioned somewhere.
check "#107 collector-topology's own Receiver-auth shape wires BOTH receiver protocols" \
  '[ "$(grep -c "authenticator: bearertokenauth$" "$COLLECTOR_SKILL")" -eq 2 ]'
check "#107 collector-topology sources the receiver token from an env var, never a literal" \
  'prose "$COLLECTOR_SKILL" | grep -q "token: \"\${env:COLLECTOR_AUTH_TOKEN}\""'
check "#107 /otel-collector Step 4 wires --public into BOTH protocols by name" \
  'grep -q "grpc.auth.authenticator" "$COLLECTOR_CMD" && grep -q "http.auth.authenticator" "$COLLECTOR_CMD"'
check "#107 TLS-in-front is stated as REQUIRED, not a passing mention" \
  'prose "$COLLECTOR_CMD" | grep -qF "REQUIRED: terminate TLS in front of this collector"'

check "#107 --public golden wires auth into BOTH grpc and http receiver protocols" \
  '[ "$(grep -c "authenticator: bearertokenauth" "$PUBLIC_GOLDEN")" -eq 2 ]'
check "#107 --public golden sources the token from an env var, never a literal" \
  'grep -q "token: \"\${env:COLLECTOR_AUTH_TOKEN}\"" "$PUBLIC_GOLDEN"'
check "#107 --public golden declares the extension in service.extensions" \
  'grep -q "extensions: \[bearertokenauth\]" "$PUBLIC_GOLDEN"'
# The DEFAULT (non---public) golden must stay auth-free — --public must never become the
# default behavior by a later edit accidentally merging the two goldens. -f guards against the
# check passing vacuously if the file is ever renamed away (grep exits 2 on a missing file, which
# `!` would otherwise silently turn into a pass).
check "#107 the default (non-public) golden has NO auth block (opt-in stays opt-in)" \
  '[ -f "$BASE_GOLDEN" ] && ! grep -q "authenticator:" "$BASE_GOLDEN"'

# --- #107 fast-follow: regen without --public must not silently strip existing auth -------------
# All 3 judges in the critique independently flagged this as the single highest-priority gap:
# `--force` alone (no --public) on a config that already has auth used to regenerate it away —
# exactly the vulnerability #107 reported, reintroduced by a forgotten flag.
check "#107 --force is gated when the existing config already has auth" \
  'prose "$COLLECTOR_CMD" | grep -qF "was NOT passed this run"'
check "#107 --confirm-remove-auth is the only way to intentionally downgrade" \
  'grep -q -- "--confirm-remove-auth" "$COLLECTOR_CMD"'

# --- #107 fast-follow: discoverability — the default (non-public) run says auth exists ----------
check "#107 default (non-public) output points at --public (discoverability)" \
  'prose "$COLLECTOR_CMD" | grep -qF "this receiver has no auth"'
check "#107 --public documented in the README flag table" \
  'grep -qF -- "--public" README.md'

# --- #107 fast-follow: gateway senders are agent Collectors, not apps ---------------------------
# OTEL_EXPORTER_OTLP_HEADERS is an SDK/app env var; an otelcol otlp exporter does not read it.
# Gateway-mode --public output must NOT tell the user to set it there — it needs client-side
# bearertokenauth on each agent's own exporter instead.
check "#107 gateway --public output uses client-side bearertokenauth, not an app env var" \
  'grep -qF "bearertokenauth/client" "$COLLECTOR_CMD"'
check "#107 collector-topology explicitly says agent vs gateway senders differ" \
  'grep -qF "sender-side" "$COLLECTOR_SKILL"'

# --- #107 fast-follow: /otel-instrument knows to add the auth header when the collector needs it -
check "#107 /otel-instrument checks for a --public collector and adds the auth header" \
  'prose commands/otel-instrument.md | grep -qF "authenticator: bearertokenauth" \
     && grep -qF "OTEL_EXPORTER_OTLP_HEADERS" commands/otel-instrument.md'

# --- #107 Medium fast-follow: insecure:false is authored guidance, not a golden-only value ------
check "#107 collector-topology authors the insecure:false-under-public rule" \
  'prose "$COLLECTOR_SKILL" | grep -qF "Also set the exporter"'
check "#107 /otel-collector Step 4 applies the insecure:false rule" \
  'prose "$COLLECTOR_CMD" | grep -qF "exporters.otlp.tls.insecure: false"'
check "#107 --public golden actually sets insecure: false (golden matches guidance)" \
  'grep -qF "insecure: false" "$PUBLIC_GOLDEN"'

# --- #107 Medium fast-follow: the auth-wiring guard (otelcol validate doesn't catch dangling
# authenticator refs or an extension left out of service.extensions) still exists and is called --
check "#107 collector-validate.sh still defines and calls check_auth_wiring" \
  'grep -qF "check_auth_wiring() {" tests/collector-validate.sh \
     && grep -qF "check_auth_wiring \"\$PUBLIC_CONFIG\"" tests/collector-validate.sh'

# --- #107 Low fast-follow: OTEL_EXPORTER_OTLP_HEADERS must be percent-encoded (Bearer%20), not a
# literal space -- the OTel Python SDK rejects an unencoded space with UNAUTHENTICATED on every
# export (verified against the OTel spec + a documented real-world break, not asserted from memory).
# Scoped to the ENV-VAR print form specifically (OTEL_EXPORTER_OTLP_HEADERS=...) -- a line
# describing the resulting WIRE-level HTTP header ("Authorization: Bearer <token>", with a colon)
# is a different, correctly-space-separated thing and must not be flagged.
for f in "$COLLECTOR_CMD" commands/otel-instrument.md "$COLLECTOR_SKILL" "$PUBLIC_GOLDEN"; do
  check "#107 $f's OTEL_EXPORTER_OTLP_HEADERS value is percent-encoded, not a literal space" \
    '! grep -qE "OTEL_EXPORTER_OTLP_HEADERS ?= ?Authorization=Bearer[^%]" "'"$f"'"'
done

# --- #107 Low fast-follow: --dry-run + --public still prints the REQUIRED TLS advisory ----------
check "#107 --dry-run flag description addresses the --public interaction" \
  'prose "$COLLECTOR_CMD" | grep -qF "Combined with \`--public\`, still"'

# --- #124a: DEPLOYMENT_ENV provisioning is checked, not just documented -------------------------
GEN="agents/instrumentation-gen.md"
AUDITOR="agents/brownfield-auditor.md"

check "#124a scanner defines deploymentEnvConfigured (mirrors endpointConfigured)" \
  'grep -q "deploymentEnvConfigured" "$SCANNER"'
check "#124a instrumentation-gen elevates an unprovisioned DEPLOYMENT_ENV to a warning" \
  'grep -q "deploymentEnvConfigured" "$GEN" && prose "$GEN" | grep -qF "elevate it to a \`⚠\`-prefixed headline warning"'
check "#124a brownfield-auditor's telemetry-configuration dimension checks deploymentEnvConfigured" \
  'grep -q "deploymentEnvConfigured" "$AUDITOR"'

# --- #124b: a pre-existing onRequestError export is checked against the Next.js version ---------
NEXTFIX="fixtures/nextjs-onrequesterror-old"

check "#124b scanner defines frameworkVersion (so a version-gated hook can be judged)" \
  'grep -q "frameworkVersion" "$SCANNER"'
check "#124b instrumentation-gen's Next.js section names onRequestError's version gate (15)" \
  'grep -q "onRequestError" "$GEN" && prose "$GEN" | grep -qF "only exists from Next.js 15 onward"'
check "#124b brownfield-auditor's wiring dimension names the same onRequestError gate" \
  'grep -q "onRequestError" "$AUDITOR"'
check "#124b fixture pins next below 15 (repro intact)" \
  'grep -qE "\"next\": \"[\^~]?14\." "$NEXTFIX/package.json"'
check "#124b fixture's instrumentation.ts actually exports onRequestError (the disqualifying fact)" \
  'grep -q "onRequestError" "$NEXTFIX/instrumentation.ts"'

# --- #120: --fix only mechanically rewrites a CV finding when it's a safe key rename ------------
SEMCONV="skills/semconv-discipline/SKILL.md"
INSTRUMENT_CMD="commands/otel-instrument.md"

check "#120 semconv-discipline's OLD->NEW tables carry a Fix classification column" \
  '[ "$(grep -c "| Fix |" "$SEMCONV")" -ge 2 ]'
check "#120 semconv-discipline marks a same-value rename mechanical (http.method)" \
  'prose "$SEMCONV" | grep -qF "| \`http.method\`       | \`http.request.method\`     | mechanical |"'
check "#120 semconv-discipline marks the value-split case manual (http.target)" \
  'prose "$SEMCONV" | grep -qF "| \`http.target\`       | \`url.path\` + \`url.query\`  | manual"'
check "#120 semconv-discipline marks peer.service manual (not a rename at all)" \
  'grep "peer.service" "$SEMCONV" | grep -q "manual — not a rename"'
check "#120 instrumentation-gen's fixList handling only applies mechanical CV entries" \
  'prose agents/instrumentation-gen.md | grep -qF "only gets applied if it says \`mechanical\`"'
check "#120 instrumentation-gen refuses (not guesses) a manual CV entry" \
  'prose agents/instrumentation-gen.md | grep -qF "guess a value transformation"'
check "#120 instrumentation-gen treats an unclassified CV entry as manual (safe default)" \
  'prose agents/instrumentation-gen.md | grep -qF "treat it as \`manual\` — refusing is the safe default"'
check "#120 brownfield-auditor carries the Fix classification into CV findings" \
  'prose agents/brownfield-auditor.md | grep -qF "carry it into the"'
check "#120 brownfield-auditor's worked example shows a manual CV finding, not just mechanical" \
  'prose agents/brownfield-auditor.md | grep -qF "manual — value must be parsed apart, not renamed"'
check "#120 /otel-instrument --fix flag docs state the mechanical/manual distinction" \
  'prose "$INSTRUMENT_CMD" | grep -qF "reported back as skipped"'
check "#120 /otel-instrument documents --fix + --dry-run as the review-before-apply UX" \
  'grep -qF "Also" "$INSTRUMENT_CMD" && prose "$INSTRUMENT_CMD" | grep -qF "pairs with \`--fix\`"'

# --- #136: reserved-namespace collision is a two-part test, not first-segment-only -------------
check "#136 rule is stated as a two-part test (reserved segment AND not registered)" \
  'prose "$SEMCONV" | grep -qF "This is a two-part test"'
check "#136 registered examples are named CORRECT despite a reserved first segment" \
  'prose "$SEMCONV" | grep -qF "using them for their" && prose "$SEMCONV" | grep -qF "registered meaning is CORRECT, not a collision"'
check "#136 user.id, session.id (from the cardinality canonical set) are named registered" \
  'prose "$SEMCONV" | grep -qF "\`user.id\`, \`user.name\`, \`user.email\`," && prose "$SEMCONV" | grep -qF "\`session.id\`, \`error.type\`"'
check "#136 error.type is named registered (a plugin-generated attribute, not just a doc example)" \
  'prose "$SEMCONV" | grep -qF "\`session.id\`, \`error.type\`, \`code.function.name\` are registered"'
check "#136 renaming a registered attribute out of its namespace is stated as wrong, not just unneeded" \
  'prose "$SEMCONV" | grep -qF "required, not merely permitted"'
check "#136 the collision examples (deployment.name, message.notificationId) still verify BOTH conditions" \
  'prose "$SEMCONV" | grep -qF "deployment.name\` — \`deployment.\` is reserved and" \
     && prose "$SEMCONV" | grep -qF "message.notificationId\` — \`message.\` is the RPC registry"'

# --- #132: /otel-business-attrs must not re-derive service.name from the manifest ---------------
BIZATTRS_CMD="commands/otel-business-attrs.md"
BIZATTRS_SKILL="skills/business-attr-ux/SKILL.md"

check "#132 Step 3 explicitly says service.name is not re-derived here" \
  'prose "$BIZATTRS_CMD" | grep -qF "is already resolved — do not re-derive it here"'
check "#132 Step 3 points at the scanner's ladder, not a manifest, for service.name" \
  'prose "$BIZATTRS_CMD" | grep -qF "The scanner resolved it under"'
check "#132 Step 3's Tier 1 no longer lists service.name as a package.json/pyproject candidate" \
  '! grep -qE "\`service\.name\`.*from.*(package\.json|pyproject\.toml)" "$BIZATTRS_CMD"'
check "#132 Step 3's service.version manifest list covers all six languages, including a stated go gap" \
  'grep -q "dotnet.*csproj" "$BIZATTRS_CMD" && grep -q "ruby.*gemspec" "$BIZATTRS_CMD" \
     && grep -q "java.*pom.xml" "$BIZATTRS_CMD" && prose "$BIZATTRS_CMD" | grep -qF "no manifest source"'
check "#132 business-attr-ux skill matches the command (no longer offers service.name examples)" \
  'prose "$BIZATTRS_SKILL" | grep -qF "is NOT derived here at all"'
check "#132 skill's confirmation-table example shows service.name as scanner-carried, not a fresh derivation" \
  'prose "$BIZATTRS_SKILL" | grep -qF "already resolved by the scanner"'

# --- #134/#135: standalone multi-entry-point Python CLI, and Click Group vs plain command --------
check "#134/#135 scanner defines cliEntryPoints as the standalone-CLI signal" \
  'grep -qF "cliEntryPoints" "$SCANNER"'
check "#134/#135 instrumentation-gen has a dedicated CLI section keyed on cliEntryPoints" \
  'prose "$GEN" | grep -qF "Standalone multi-entry-point CLI" && prose "$GEN" | grep -qF "service.cliEntryPoints\` (from the context JSON) is non-empty"'
check "#134/#135 the contract explicitly forbids decorating a Click Group's own callback" \
  'prose "$GEN" | grep -qF "do **not** wrap the group'"'"'s own callback function"'
check "#134/#135 the reason given is Click's invoke() sequencing (zero-duration span), not just an assertion" \
  'grep -qF "MultiCommand.invoke()" "$GEN" && prose "$GEN" | grep -qF "start_time == end_time"'
check "#134/#135 subcommands are wrapped individually with a <entry> <subcommand> span name" \
  'prose "$GEN" | grep -qF "wrap **each subcommand" && prose "$GEN" | grep -qF "pii-scanner scan"'
check "#134/#135 flush is per-invocation (finally), not only atexit/SIGTERM" \
  'prose "$GEN" | grep -qF "Flush before exit, every invocation" && prose "$GEN" | grep -qF "not only on \`SIGTERM\`"'
check "#134/#135 worked example decorates the subcommand, NOT the group callback (structural check)" \
  '! grep -B1 "^def cli():" "$GEN" | grep -q "@traced_command" \
     && grep -B1 "^def scan():" "$GEN" | grep -q "@traced_command"'

# --- #133: businessAttrs needs a histogram kind, rendered as quantiles, not an average -----------
BIZ_SKILL="skills/business-attr-ux/SKILL.md"
TFGEN="agents/terraform-gen.md"
TFPATTERNS="skills/terraform-patterns/SKILL.md"

check "#133 business-attr-ux's kind enum includes histogram" \
  'grep -qF "counter|gauge|dimension|histogram" "$BIZ_SKILL"'
check "#133 business-attr-ux's histogram heuristic names the shape suffixes" \
  'grep -qF "_duration\`/\`_latency\`/\`_size\`/\`_bytes\`" "$BIZ_SKILL"'
check "#133 business-attr-ux adds a nullable unit field for axis labeling" \
  'prose "$BIZ_SKILL" | grep -qF "\`unit\` (optional, best-effort)"'
check "#133 otel-business-attrs Step 6 writes histogram + unit into businessAttrs entries" \
  'prose commands/otel-business-attrs.md | grep -qF "\`\"dimension\"\`, or" && grep -qF "\"unit\"" commands/otel-business-attrs.md'
check "#133 terraform-gen renders histogram as quantiles (p50/p95/p99), not an average — same line, not just same file" \
  'prose "$TFGEN" | grep -qE "kind: \"histogram\".*p50/p95/p99"'
check "#133 terraform-gen's kind-skip rule is kind-agnostic (future kind never falls through to a default)" \
  'prose "$TFGEN" | grep -qF "not one of the four values above" && prose "$TFGEN" | grep -qF "never falls through to a default rendering"'
check "#133 terraform-patterns defines a histogram query for all four backends" \
  '[ "$(grep -c "kind: histogram" "$TFPATTERNS")" -eq 4 ]'
# Anchor on ASCII only. The previous anchor spanned "OTLP\u2192Prometheus", and `.` matches one
# BYTE in the C locale but one CHARACTER in a UTF-8 one — so this check passed on CI runners
# (C.UTF-8) and failed on any machine with no locale set. Same class as the --force path bug:
# an environment-dependent match that silently reports the wrong thing.
check "#133 terraform-patterns' Grafana histogram query uses histogram_quantile, never avg(_sum/_count)" \
  'prose "$TFPATTERNS" | grep -qE "native Prometheus histogram.{0,200}histogram_quantile\(0\.50"'
check "#133 terraform-patterns New Relic histogram query uses NRQL multi-value percentile() in one call" \
  'prose "$TFPATTERNS" | grep -qF "percentile(\`<name>\`, 50, 95, 99)"'

# --- #144: a remediation path for generatorSupported:false, inScope:true services ---------------
DEPREM_SKILL="skills/deployment-remediation/SKILL.md"
DEPREM_AGENT="agents/deployment-remediation-gen.md"
DEPREM_CMD="commands/otel-remediate.md"
KC_FIXTURE="fixtures/keycloak-deployment/deployment.yaml"

check "#144 new skill defines the Keycloak detection signal" \
  'grep -qF "quay.io/keycloak/keycloak" "$DEPREM_SKILL"'
check "#144 fixture reproduces that exact image reference (repro intact)" \
  'grep -qF "quay.io/keycloak/keycloak" "$KC_FIXTURE"'
check "#144 fixture has metrics already enabled but tracing/logging still missing (the disqualifying gap)" \
  'grep -q "KC_METRICS_ENABLED" "$KC_FIXTURE" \
     && ! grep -qE "KC_TRACING_ENABLED|KC_LOG_CONSOLE_OUTPUT|KC_TELEMETRY_SERVICE_NAME" "$KC_FIXTURE"'
check "#144 skill prefers KC_TELEMETRY_SERVICE_NAME over the deprecated KC_TRACING_SERVICE_NAME" \
  'prose "$DEPREM_SKILL" | grep -qF "Use this, not \`KC_TRACING_SERVICE_NAME\`" \
     && prose "$DEPREM_SKILL" | grep -qF "deprecated in favor of"'
check "#144 skill explicitly refuses any target outside v1's Keycloak-only table" \
  'prose "$DEPREM_SKILL" | grep -qF "Only Keycloak is supported in v1"'
check "#144 the agent is read-only (no write-capable tools) — v1 never auto-applies" \
  'grep -qE "^tools: Read, Grep, Glob$" "$DEPREM_AGENT"'
check "#144 the agent refuses to guess an unlisted target by analogy to Keycloak" \
  'prose "$DEPREM_AGENT" | grep -qF "Do not guess at another binary"'
check "#144 the command's candidate set is the complement of /otel-instrument's (generatorSupported:false AND inScope:true)" \
  'prose "$DEPREM_CMD" | grep -qF "generatorSupported: false\`" && prose "$DEPREM_CMD" | grep -qF "AND \`inScope: true\`"'
check "#144 the command refuses a generatorSupported:true service (wrong tool for it)" \
  'prose "$DEPREM_CMD" | grep -qF "use /otel-instrument for it, not /otel-remediate"'
check "#144 /otel-evaluate points generatorSupported:false findings at /otel-remediate, not --fix" \
  'prose commands/otel-evaluate.md | grep -qF "/otel-remediate --service"'

# --- #122: fixture coverage for authored-but-unexercised codebase shapes ------------------------
# Same lockstep discipline as #91/#94 above: each check pairs the RULE in a prompt with the
# FIXTURE that reproduces it. A rule with no fixture is a claim nothing tests; a fixture with no
# rule is a directory nothing reads.
AZFN="fixtures/nodejs-azure-functions"
MONO="fixtures/nodejs-monorepo"
LAMBDA="fixtures/nodejs-aws-lambda"
IGEN="agents/instrumentation-gen.md"

# host: azure-functions — the shape behind the worst reported gap (handlers emitting nothing,
# withServerSpan generated but wired into zero files).
check "#122 scanner host rule names azure-functions evidence" \
  'grep -qE "azure-functions.*host\.json|host\.json.*@azure/functions" "$SCANNER"'
check "#122 azure-functions fixture carries that evidence (repro intact)" \
  '[ -f "$AZFN/host.json" ] && grep -q "@azure/functions" "$AZFN/package.json"'
check "#122 fixture registers HTTP handlers for the wrapper to cover" \
  '[ "$(grep -rhoE "app\.http\(" "$AZFN/src/functions/" | wc -l)" -ge 3 ]'
check "#122 fixture has a non-HTTP trigger too (timer invocations need wrapping as well)" \
  'grep -rq "app\.timer(" "$AZFN/src/functions/"'
check "#122 fixture has a route with NO outbound call (emits silence, not an orphan span)" \
  '! grep -q "undici\|fetch(" "$AZFN/src/functions/orderStatus.js"'
check "#122 fixture has a liveness probe (the deliberate exclusion that makes a count meaningful)" \
  '[ -f "$AZFN/src/functions/healthz.js" ]'
check "#122 generator still requires WIRING the wrapper, not just emitting it" \
  'prose "$IGEN" | grep -qiE "wire it|imports is instrumentation that never runs"'
# Scoped to the Serverless section. An unscoped grep passed against the Python-CLI section's
# cross-reference to this same rule — i.e. it went green while the rule it claimed to pin was
# gone. Extract the section first, then assert inside it.
azfn_section() { sed -n "/^## Serverless hosts/,/^## /p" "$IGEN"; }
check "#122 serverless section requires a wrapped-over-total COUNT" \
  'azfn_section | flat | grep -qE "Report a count in the summary|Handlers wrapped: [0-9]+/[0-9]+"'
check "#122 that count must be READ from registrations, never estimated" \
  'azfn_section | flat | grep -qiE "never by estimating|by reading the registrations"'
check "#122 a 0-of-N wrapped result must headline, not footnote" \
  'azfn_section | grep -qiE "0/N|headline"'

# aws-lambda — same class of gap, different vendor; the rule existed with nothing exercising it.
check "#122 scanner host rule names aws-lambda evidence" \
  'grep -qE "aws-lambda.*serverless\.yml|serverless\.yml.*template\.yaml" "$SCANNER"'
check "#122 lambda fixture carries serverless.yml + the aws-lambda types dep" \
  '[ -f "$LAMBDA/serverless.yml" ] && grep -q "aws-lambda" "$LAMBDA/package.json"'
check "#122 lambda fixture exports a handler (what a wrapper has to wrap)" \
  'grep -q "exports.handler" "$LAMBDA/src/charge.js"'

# monorepo — resolve members from the repo's own `workspaces` declaration, not a glob guess.
check "#122 scanner resolves monorepo members from the workspaces field" \
  'grep -q "workspaces" "$SCANNER"'
check "#122 scanner still keeps packages/* + apps/* as the fallback" \
  'grep -qE "packages/\*.*apps/\*|apps/\*.*packages/\*" "$SCANNER"'
check "#122 scanner excludes the workspace ROOT from services" \
  'prose "$SCANNER" | grep -qiE "workspace ROOT, not a service|not a service"'
check "#122 monorepo fixture declares workspaces (repro intact)" \
  'grep -q "\"workspaces\"" "$MONO/package.json"'
check "#122 monorepo fixture has 3 members" \
  '[ "$(ls -d "$MONO"/packages/*/ | wc -l)" -eq 3 ]'
# The trap: all three members are language nodejs, but one runs in a browser. This is the exact
# pair that made services[0] the wrong default.
check "#122 monorepo mixes a browser SPA with node services (language != runtime)" \
  'grep -q "vite" "$MONO/packages/portal-web/package.json" && grep -q "express" "$MONO/packages/checkout-api/package.json"'
check "#122 the SPA member carries browser evidence the scanner rule names" \
  'grep -q "react-dom" "$MONO/packages/portal-web/package.json" && [ -f "$MONO/packages/portal-web/index.html" ]'
check "#122 two node members remain, so 'which service?' is a real prompt not a rhetorical one" \
  '[ "$(grep -l "\"engines\"" "$MONO"/packages/*/package.json | wc -l)" -eq 2 ]'
check "#122 /otel-instrument still refuses to default to services[0]" \
  'prose commands/otel-instrument.md | grep -qE "services\[0\] is not a safe default|Never default to the first"'

# All three are greenfield: an OTel dep would mean the fixture tests regeneration, not detection.
for fx in "$AZFN" "$MONO" "$LAMBDA"; do
  check "#122 $(basename "$fx") stays greenfield (no OTel dep)" \
    "! grep -rq opentelemetry $fx"
done

# gcp-cloud-functions — the host that must NOT be treated like the other two.
GCPFN="fixtures/nodejs-gcp-functions"
srvless_section() { sed -n "/^## Serverless hosts/,/^## /p" "$IGEN"; }

check "#122 scanner host rule names gcp-cloud-functions evidence" \
  'grep -q "functions-framework" "$SCANNER"'
check "#122 gcp fixture carries that evidence (repro intact)" \
  'grep -q "@google-cloud/functions-framework" "$GCPFN/package.json"'
check "#122 gcp fixture invokes the framework API a wrapper would target" \
  'grep -q "functions.http(" "$GCPFN/index.js"'
check "#122 gcp fixture also has a non-HTTP (CloudEvent) trigger" \
  'grep -q "functions.cloudEvent(" "$GCPFN/index.js"'
# The correction itself. Without these, a later edit could quietly re-merge GCP into the
# no-inbound-server group and reintroduce double SERVER spans.
check "#122 serverless section distinguishes the three FaaS hosts, not one rule for all" \
  'srvless_section | flat | grep -qiE "do not behave the same|Inbound HTTP server in-process"'
check "#122 guidance explicitly forbids wrapping a GCP handler" \
  'srvless_section | flat | grep -qiE "Do not wrap a GCP|no wrapper"'
check "#122 guidance names WHY (in-process Express server)" \
  'srvless_section | flat | grep -qiE "in-process Express|depends on .?express"'
check "#122 guidance names the cost of getting it wrong (double SERVER spans)" \
  'srvless_section | flat | grep -qiE "two SERVER spans|second SERVER span"'
check "#122 the wrapper instruction is scoped to azure+lambda only" \
  'srvless_section | flat | grep -qE "For .azure-functions. and .aws-lambda. only"'
check "#122 guidance keeps the real GCP caveat (catch-all route, http.route cannot distinguish)" \
  'srvless_section | flat | grep -qiE "catch-all route|http\.route is the same"'
check "#122 version-specific claims are stamped, not asserted from memory" \
  'srvless_section | flat | grep -qiE "Verified against functions-framework|re-check if either"'
check "#122 nodejs-gcp-functions stays greenfield (no OTel dep)" \
  '! grep -rq opentelemetry "$GCPFN"'

# --- #122b: non-npm monorepo layouts -----------------------------------------------------------
GOMONO="fixtures/go-monorepo"
MVNMONO="fixtures/java-maven-multimodule"
PNPMMONO="fixtures/pnpm-monorepo"

# pnpm — members under services/*, which the packages/* and apps/* globs cannot see.
check "#122b scanner resolves pnpm members from pnpm-workspace.yaml" \
  'grep -q "pnpm-workspace.yaml" "$SCANNER"'
check "#122b pnpm fixture declares members under services/* (invisible to the globs)" \
  'grep -q "services/\*" "$PNPMMONO/pnpm-workspace.yaml" && [ ! -d "$PNPMMONO/packages" ]'
check "#122b pnpm fixture has 2 real members" \
  '[ "$(ls -d "$PNPMMONO"/services/*/ | wc -l)" -eq 2 ]'

# Go — go.work lists modules; several go.mod means several SERVICES, but cmd/* under one
# go.mod means several BINARIES of one service. Conflating them doubles the service count.
check "#122b scanner resolves Go modules from go.work" \
  'grep -q "go.work" "$SCANNER"'
check "#122b scanner distinguishes several modules from one module with several binaries" \
  'prose "$SCANNER" | grep -qiE "several MODULES|one module with several BINARIES"'
check "#122b scanner routes multi-binary modules to cliEntryPoints, not extra services" \
  'grep -q "cliEntryPoints" "$SCANNER"'
check "#122b go fixture has a go.work listing both modules (repro intact)" \
  '[ -f "$GOMONO/go.work" ] && [ "$(grep -c "./services/" "$GOMONO/go.work")" -eq 2 ]'
check "#122b go fixture has exactly 2 modules" \
  '[ "$(find "$GOMONO" -name go.mod | wc -l)" -eq 2 ]'
check "#122b go fixture has one module with TWO binaries (the conflation trap)" \
  '[ "$(ls "$GOMONO"/services/orders/cmd | wc -l)" -eq 2 ]'
check "#122b go fixture uses services/* so a cmd/* glob alone would miss it" \
  '[ -d "$GOMONO/services" ] && [ ! -d "$GOMONO/cmd" ]'

# Maven — the parent POM is an aggregator, not a service.
check "#122b scanner resolves Maven modules from the parent POM" \
  'prose "$SCANNER" | grep -qE "<modules>|parent POM"'
check "#122b scanner also handles Gradle settings include" \
  'grep -qE "settings\.gradle" "$SCANNER"'
check "#122b scanner knows packaging=pom is an aggregator, not a service" \
  'prose "$SCANNER" | grep -qiE "packaging>pom|aggregator, not a service"'
check "#122b maven fixture root is an aggregator with 2 modules (repro intact)" \
  'grep -q "<packaging>pom</packaging>" "$MVNMONO/pom.xml" && [ "$(grep -c "<module>" "$MVNMONO/pom.xml")" -eq 2 ]'
check "#122b maven child modules carry their own POMs" \
  '[ "$(find "$MVNMONO" -mindepth 2 -name pom.xml | wc -l)" -eq 2 ]'

# Freshness contract: a new member appearing must invalidate the cache, so the declaration
# files have to be identity inputs. Missing that, adding a service is silently invisible.
check "#122b go.work is an identity input (adding a module re-scans)" \
  'grep -qF "go\\.work" "$INIT"'
check "#122b pnpm-workspace.yaml is an identity input" \
  'grep -qF "pnpm-workspace\\.yaml" "$INIT"'
check "#122b settings.gradle is an identity input" \
  'grep -qF "settings\\.gradle" "$INIT"'

for fx in "$GOMONO" "$MVNMONO" "$PNPMMONO"; do
  check "#122b $(basename "$fx") stays greenfield (no OTel dep)" "! grep -rqi opentelemetry $fx"
done

# --- #149: /otel-backend confirmations when no one can answer ------------------------------------
BACKEND="commands/otel-backend.md"
TFGEN="agents/terraform-gen.md"
check "#149 /otel-backend declares --yes (argument-hint and Flags)" \
  'grep -q "\[--yes\]" "$BACKEND" && grep -q "^- \`--yes\`" "$BACKEND"'
check "#149 an unanswerable prompt stops instead of assuming yes" \
  'prose "$BACKEND" | grep -q "do NOT assume yes"'
check "#149 --yes prints what it skipped" \
  '[ "$(grep -c "↷ --yes:" "$BACKEND")" -ge 2 ]'
check "#149 --yes never implies --force" \
  'prose "$BACKEND" | grep -q "never implies"'
check "#149 command hands businessAttrsUnconfirmed to terraform-gen" \
  'grep -q "businessAttrsUnconfirmed" "$BACKEND" && grep -q "businessAttrsUnconfirmed" "$TFGEN"'
check "#149 terraform-gen stamps the unconfirmed-attributes header line" \
  'prose "$TFGEN" | grep -q "# Business attributes were NOT confirmed"'
check "#149 goldens stay unstamped (they are generated from confirmed attributes)" \
  '! grep -rq "Business attributes were NOT confirmed" tests/snapshots/'

# --- #148: scraped (non-OTel-SDK) workloads -------------------------------------------------------
PATTERNS="skills/terraform-patterns/SKILL.md"
TFGEN="agents/terraform-gen.md"
check "#148 skill has the scraped-metrics section" \
  'grep -q "^## Workloads without an OTel SDK (scraped metrics)" "$PATTERNS"'
check "#148 terraform-gen routes generatorSupported:false services to that section" \
  'prose "$TFGEN" | grep -q "Workloads without an OTel SDK (scraped metrics)"'
check "#148 filter by the scrape job, not the service name" \
  'prose "$PATTERNS" | grep -q "is the scrape job, not the service name"'
check "#148 Micrometer HTTP name (not the OTel semconv name) is catalogued" \
  'grep -q "http_server_requests_seconds_count" "$PATTERNS"'
check "#148 cert expiry is catalogued as a Unix timestamp" \
  'grep -q "probe_ssl_earliest_cert_expiry" "$PATTERNS" && prose "$PATTERNS" | grep -q "Unix timestamp"'
check "#148 Keycloak event metrics are flagged as off by default" \
  'grep -q "event-metrics-user-enabled=true" "$PATTERNS"'
check "#148 each generated query carries the verify note" \
  'prose "$PATTERNS" | grep -q "Verify against your scrape config" && prose "$TFGEN" | grep -q "Verify against your scrape config"'
check "#148 keycloak fixture still reproduces the Micrometer case" \
  'grep -q "KC_METRICS_ENABLED" fixtures/keycloak-deployment/deployment.yaml'

# --- #147: Grafana notification routing ---------------------------------------------------------
check "#147 skill has the notification-routing section" \
  'grep -q "^### Notification routing (contact points)" "$PATTERNS"'
check "#147 ntfy's built-in grafana template is the first choice" \
  'grep -q "?template=grafana" "$PATTERNS"'
check "#147 headers/payload require the ~> 4.6 pin" \
  'prose "$PATTERNS" | grep -q "Pin \`~> 4.6\` when using \`headers\` or \`payload\`" && prose "$TFGEN" | grep -q "~> 4.6"'
check "#147 notification_policy overwrite hazard is stated" \
  'prose "$PATTERNS" | grep -q "overwrites policies it didn"'
check "#147 terraform-gen never emits grafana_notification_policy" \
  'prose "$TFGEN" | grep -q "never emit" && grep -q "grafana_notification_policy" "$TFGEN"'
check "#147 ntfy priority via query parameter needs no 4.6 pin" \
  'grep -q "?template=grafana&priority=5" "$PATTERNS"'
check "#147 simplified routing flag is on by default from Grafana 11.0 (not always required)" \
  'prose "$PATTERNS" | grep -q "on by default from Grafana 11.0"'
check "#148 mean latency uses rate() of _sum and _count, not raw counters" \
  'grep -q "sum(rate(http_server_requests_seconds_sum" "$PATTERNS"'
check "#147 goldens do not use notification_policy" \
  '! grep -rq "grafana_notification_policy" tests/snapshots/'

# --- Collector component names: the deprecated-alias choice is deliberate -----------------------
TOPO="skills/collector-topology/SKILL.md"
check "collector skill records that old component names are kept on purpose" \
  'grep -q "^## Component names: keep the pre-rename spellings (deliberate)" "$TOPO"'
check "goldens use the otlp exporter alias, matching that decision" \
  'grep -q "exporters: \[otlp\]" tests/snapshots/collector/otelcol-agent.yaml.snap && ! grep -rq "otlp_grpc" tests/snapshots/collector/'

# --- #118: Rust maturity row matches upstream opentelemetry-rust 0.33 --------------------------
MATURITY="skills/language-maturity/SKILL.md"
# Since the generator shipped, Rust has its own signal table in the supported section, read by
# row with maturity_status (#259).
check "#118 Rust maturity is Traces Beta, Metrics Stable, Logs Stable" \
  '[ "$(maturity_status Rust Traces "$MATURITY")" = Beta ] && [ "$(maturity_status Rust Metrics "$MATURITY")" = Stable ] \
   && [ "$(maturity_status Rust Logs "$MATURITY")" = Stable ]'
check "#118 Rust logs are no longer gated as Development" \
  '[ "$(maturity_status Rust Logs "$MATURITY")" != Development ] && ! grep -qE "^\| Rust .*Development" "$MATURITY"'
# --- #295: the Python bootstrap flushes on SIGTERM, not only at a normal exit ------------------
# The behavior is proven on real servers by tests/e2e/python-sigterm-flush.sh. These keep the
# generator's template and both goldens saying the same thing, so the proof stays about what
# /otel-instrument actually writes.
PYGEN="agents/instrumentation-gen.md"
PYSNAP="tests/snapshots/instrument/python/tracing.py"
PYEXP="tests/snapshots/instrument/python/tracing.experimental.py"
check "#295 the generator's Python template ends with the golden's flush section, verbatim" \
  'python3 -c "
import sys
snap = open(sys.argv[1], encoding=\"utf-8\").read()
tail = snap[snap.index(\"def instrument_fastapi(app):\"):]
sys.exit(0 if tail.rstrip() in open(sys.argv[2], encoding=\"utf-8\").read() else 1)" "$PYSNAP" "$PYGEN"'
check "#295 the experimental golden differs from the default one only by the logger provider" \
  'python3 -c "
import sys
a = open(sys.argv[1], encoding=\"utf-8\").read(); b = open(sys.argv[2], encoding=\"utf-8\").read()
ta = a[a.index(\"def instrument_fastapi(app):\"):]; tb = b[b.index(\"def instrument_fastapi(app):\"):]
sys.exit(0 if ta.replace(\"(_tracer_provider, _meter_provider)\", \"(_tracer_provider, _meter_provider, _logger_provider)\") == tb else 1)" "$PYSNAP" "$PYEXP"'
for f in "$PYSNAP" "$PYEXP"; do
  check "#295 $(basename "$f") registers atexit, a SIGTERM handler and the app shutdown flush" \
    'grep -q "^    atexit.register(shutdown)$" "$f" && grep -q "signal.signal(signal.SIGTERM, _on_sigterm)" "$f" && grep -q "^    _flush_on_app_shutdown(app)$" "$f"'
  check "#295 $(basename "$f") gives every provider shutdown_on_exit=False (one owner for the exit flush)" \
    '[ "$(grep -c "Provider(" "$f")" = "$(grep -c "shutdown_on_exit=False" "$f")" ]'
done
check "#295 the entry-file wiring no longer tells the user to register atexit themselves" \
  '! grep -q "^atexit.register(shutdown)$" "$PYGEN" && prose "$PYGEN" | grep -q "Do not add .atexit.register(shutdown). to the entry file"'
check "#295 the generator explains why all three flush paths stay" \
  'grep -q "^### Why three flush paths (#295)" "$PYGEN"'
# --- #122c: Nuxt -------------------------------------------------------------------------------
# nuxt sits in the same "do not collapse to other" rule as nextjs and rails, both of which had a
# fixture; nuxt had none, so nothing exercised its guidance. Building a real Nitro app showed the
# guidance's CONCLUSION was right (emit the generic bootstrap + caveat) but its stated REASON was
# wrong: it blamed a missing Nitro server plugin. The actual gap is ESM loader registration, and a
# server plugin would not patch one extra module. These checks pin the fixture AND the correction,
# so a later edit cannot restore the wrong reason or drop the half that does work.
NUXTFIX="fixtures/nuxt-app"
nuxt_note() { sed -n "/^\*\*Nuxt\*\* is detected/,/^## Python Bootstrap/p" "$IGEN"; }

check "#122c scanner detects nuxt explicitly, never collapsed to other" \
  'grep -q "nuxt" "$SCANNER" && prose "$SCANNER" | grep -qiE "collapse any of these [a-z]+ to"'
check "#122c nuxt fixture carries the dependency signal (repro intact)" \
  'grep -q "\"nuxt\"" "$NUXTFIX/package.json"'
check "#122c nuxt fixture carries the config-file signal" \
  'test -f "$NUXTFIX/nuxt.config.ts"'
check "#122c nuxt fixture has a server route importing a third-party client (the unpatched case)" \
  'grep -rq "from .undici." "$NUXTFIX/server"'
check "#122c nuxt fixture starts from the ESM build output (the load-bearing fact)" \
  'grep -q "\.output/server/index\.mjs" "$NUXTFIX/package.json"'
check "#122c nuxt fixture stays greenfield (no OTel dep)" \
  '! grep -rqi opentelemetry "$NUXTFIX"'

# The correction itself.
check "#122c nuxt is NOT excluded from the generic bootstrap the way nextjs is" \
  'prose "$IGEN" | grep -qiE "If it is .nuxt., continue here"'
check "#122c note says the result is partial, not empty (SERVER spans do work)" \
  'nuxt_note | flat | grep -qiE "partial, not empty|incoming requests are traced"'
check "#122c note names the ESM reason require-in-the-middle cannot see those imports" \
  'nuxt_note | flat | grep -qiE "require-in-the-middle never sees|type.: .module."'
check "#122c note names the actual fix (import-in-the-middle / hook.mjs loader)" \
  'nuxt_note | grep -qiE "import-in-the-middle|hook\.mjs"'
check "#122c note explicitly rejects a server plugin as the gap" \
  'nuxt_note | flat | grep -qiE "not a missing Nitro server plugin|wrong layer"'
check "#122c note stamps the versions it was checked against, with a re-check instruction" \
  'nuxt_note | flat | grep -qiE "nitropack 2\.13\.4" && nuxt_note | flat | grep -qiE "Re-check on a bump"'

# --- PHP / Swift maturity rows match upstream ---------------------------------------------------
# PHP shipped a real generator (#117) and moved out of the v1-additions stub table into its own
# "### PHP" section (Signal/Maturity/Package columns, like Go/Ruby/Rust) — Traces/Metrics/Logs
# are all Stable there. Swift is still a v1-additions stub (no generator), so it keeps the old
# Language/Traces/Metrics/Logs table shape.
check "PHP maturity row (real section) is Stable on Traces, Metrics, and Logs" \
  '[ "$(maturity_status PHP Traces "$MATURITY")" = Stable ] && [ "$(maturity_status PHP Metrics "$MATURITY")" = Stable ] \
   && [ "$(maturity_status PHP Logs "$MATURITY")" = Stable ]'
check "Swift maturity row is Traces Stable, Metrics and Logs Development" \
  'grep -qE "^\| Swift +\| Stable +\| Development +\| Development +\|" "$MATURITY"'

# --- #122d: Django and Flask fixtures, and where their instrumentors may be called ---------------
# The guidance said Django needs DjangoInstrumentor().instrument() "at module load time". Running
# a real project through each position (Django 5.2.17, instrumentation 0.66b0) showed that call
# has exactly one valid spot: after DJANGO_SETTINGS_MODULE is set, before get_wsgi_application().
# Before it, the instrumentor calls settings.configure() with empty settings and every request
# fails; after it, requests succeed with no spans. Flask's instrument_app() was right, but the
# guidance said nothing about application factories, the shape with no module-level app.
DJFIX="fixtures/python-django-app"
FLFIX="fixtures/python-flask-app"
py_fw() { sed -n "/^#### Flask: instrument the app object/,/^For FastAPI and Flask, add to the service entry file/p" "$IGEN"; }
check "#122d django fixture: production entry is shop/wsgi.py via gunicorn (repro intact)" \
  'grep -q "shop.wsgi:application" "$DJFIX/Dockerfile" && test -f "$DJFIX/manage.py"'
check "#122d django fixture: wsgi.py sets the settings module before building the app" \
  'awk "/DJANGO_SETTINGS_MODULE/{s=NR} /= get_wsgi_application/{a=NR} END{exit !(s && a && s<a)}" "$DJFIX/shop/wsgi.py"'
check "#122d flask fixture: application factory with no module-level app (repro intact)" \
  'grep -q "def create_app" "$FLFIX/orders/__init__.py" && ! grep -rqE "^app = Flask" "$FLFIX"'
check "#122d both fixtures stay greenfield (no OTel)" \
  '! grep -rqi opentelemetry "$DJFIX" "$FLFIX"'
check "#122d the vague 'at module load time' Django instruction is gone" \
  '! prose "$IGEN" | grep -q "DjangoInstrumentor().instrument()\` at module load time"'
check "#122d Django placement: after DJANGO_SETTINGS_MODULE, before get_wsgi_application" \
  'py_fw | flat | grep -q "after\*\* \`os.environ.setdefault(\"DJANGO_SETTINGS_MODULE\"" && py_fw | flat | grep -q "before\*\* \`get_wsgi_application()\`"'
check "#122d Django: both wrong positions and their effects are stated" \
  'py_fw | flat | grep -q "settings.configure()\` with \*\*empty\*\* settings" && py_fw | flat | grep -q "\*\*no spans\*\* are emitted"'
check "#122d Django: wsgi.py/asgi.py named as the production entry, not only manage.py" \
  'py_fw | flat | grep -q "Wire \`wsgi.py\`/\`asgi.py\` always"'
check "#122d Django: verified versions stamped with a re-check instruction" \
  'py_fw | flat | grep -q "Django 5.2.17" && py_fw | flat | grep -q "re-check when bumping"'
check "#122d Flask: factory placement, and the global instrument() no-op, are stated" \
  'py_fw | flat | grep -q "just before \`return app\`" && py_fw | flat | grep -q "an app created before the call is"'
check "#122d tracing.py helpers defined for both frameworks" \
  'py_fw | flat | grep -q "def instrument_flask(app):" && py_fw | flat | grep -q "def instrument_django():"'

# --- #203: unverified conclusions stated as findings (dotnet host-builder reason, host confidence)
WORKERFX="fixtures/dotnet-worker"
STATICFX="fixtures/static-site-workflow"

check "#203 dotnet gate requires reading the entry point before the negative reason" \
  'prose "$SCANNER" | grep -qF "You MUST read the entry point before concluding the"'
check "#203 gate names the csproj-only check as ruling IN but never OUT" \
  'prose "$SCANNER" | grep -qF "rule the positive case IN, but never rule it"'
check "#203 gate names the vertical-slice Infrastructure trap (transitive, not this csproj)" \
  'grep -qiE "Host.*Domain.*Infrastructure" "$SCANNER"'
check "#203 dotnet-worker fixture's own csproj has NO host-builder signal (the trap)" \
  '! grep -qE "Microsoft.NET.Sdk.Web|Microsoft.AspNetCore.App|Microsoft.Extensions.Hosting" "$WORKERFX/Worker.csproj"'
check "#203 dotnet-worker fixture DOES call a Generic Host builder in Program.cs (disqualifies the false reason)" \
  'grep -q "Host.CreateDefaultBuilder" "$WORKERFX/Program.cs"'
check "#203 the Hosting package reference actually lives on the referenced Infrastructure project" \
  'grep -q "Microsoft.Extensions.Hosting" "$WORKERFX/Infrastructure/Infrastructure.csproj"'
check "#203 dotnet-worker fixture stays greenfield (no OTel dep)" \
  '! grep -rqi opentelemetry "$WORKERFX"'

check "#203 scanner defines hostConfidence (mirrors nameConfidence/runtimeConfidence)" \
  'grep -q "hostConfidence" "$SCANNER"'
check "#203 hostConfidence is tied to reading the deciding file's CONTENT, not its name" \
  'prose "$SCANNER" | grep -qF "CONTENT you actually read" && prose "$SCANNER" | grep -qF "substitute for reading it"'
check "#203 static-hosting confidence rule names the deploy-workflow case specifically" \
  'prose "$SCANNER" | grep -qiE "matters most for .static-hosting"'
check "#203 static-site-workflow fixture carries a deploy workflow whose CONTENT confirms static hosting" \
  'grep -q "deploy-pages" "$STATICFX/.github/workflows/deploy.yml"'
check "#203 static-site-workflow fixture has no server-process evidence (pure static)" \
  '[ -f "$STATICFX/index.html" ] && [ ! -f "$STATICFX/package.json" ]'

# --- #178: the CI-workflow read must check every CI format present, not just GitHub ---
GITEAFX="fixtures/nodejs-gitea-ci"

check "#178 scanner checks Gitea, Forgejo, GitLab CI and CircleCI, not just .github/workflows" \
  'grep -qF ".gitea/workflows/*.yml" "$SCANNER" \
   && grep -qF ".forgejo/workflows/*.yml" "$SCANNER" \
   && grep -qF ".gitlab-ci.yml" "$SCANNER" \
   && grep -qF ".circleci/config.yml" "$SCANNER"'
check "#178 scanner says to check ALL CI formats present, not stop at the first match" \
  'prose "$SCANNER" | grep -qF "more than one CAN be present" && prose "$SCANNER" | grep -qi "check all of them"'
check "#178 nodejs-gitea-ci fixture has a Gitea deploy workflow setting OTEL_EXPORTER_OTLP_ENDPOINT, and no .github/ dir" \
  'grep -qF "OTEL_EXPORTER_OTLP_ENDPOINT" "$GITEAFX/.gitea/workflows/deploy.yml" && [ ! -d "$GITEAFX/.github" ]'
check "#178 nodejs-gitea-ci fixture is a real Node HTTP service (identity + server evidence)" \
  'grep -q "\"name\": \"inventory-api\"" "$GITEAFX/package.json" && grep -qF "app.listen" "$GITEAFX/index.js"'

# --- #176: a Helm-installed Collector (or other deployment-only workload) defined only in
# Terraform must not be invisible to the scanner, /otel-evaluate, or /otel-collector ---
EVALCMD="commands/otel-evaluate.md"
HELMFX="fixtures/helm-collector-infra"

check "#176 scanner reads Terraform helm_release/kubernetes_manifest resources as an identity input" \
  'prose "$SCANNER" | grep -qF "Terraform \`helm_release\` / \`kubernetes_manifest\` resources"'
check "#176 scanner treats an OTel Collector chart/image as infrastructure, not a remediation target" \
  'prose "$SCANNER" | grep -qF "chart/image is an OTel Collector itself" \
   && prose "$SCANNER" | grep -qF "route it through the deployment-remediation known-targets table"'
check "#176 scanner also recognizes a KNOWN remediation target (e.g. Keycloak) sourced from a helm_release" \
  'prose "$SCANNER" | grep -qiF "matches a \`deployment-remediation\` known target instead"'
check "#176 deployment-remediation skill's Keycloak detection signal includes a Terraform helm_release source" \
  'prose skills/deployment-remediation/SKILL.md | grep -qF "a Terraform \`helm_release\`/\`kubernetes_manifest\` resource"'
check "#176 otel-evaluate acknowledges existing Collector infra instead of pointing at /otel-remediate" \
  'prose "$EVALCMD" | grep -qF "If the service is existing Collector infrastructure" \
   && prose "$EVALCMD" | grep -qF "do NOT offer \`/otel-remediate\`"'
check "#176 otel-collector warns about an already-deployed Collector before generating, without blocking" \
  'prose "$COLLECTOR_CMD" | grep -qF "Check for an already-deployed Collector before generating" \
   && prose "$COLLECTOR_CMD" | grep -qF "does NOT block generation"'
check "#176 helm-collector-infra fixture matches the issue's own repro: a helm_release for the OTel Collector chart, nothing else" \
  'grep -qF "chart      = \"opentelemetry-collector\"" "$HELMFX/infra/main.tf" \
   && grep -qF "otel/opentelemetry-collector-contrib" "$HELMFX/infra/main.tf" \
   && [ ! -f "$HELMFX/package.json" ] && [ ! -f "$HELMFX/go.mod" ]'

# --- #206: a raw Chart.yaml (not Terraform-wrapped) whose workload has no matching host project
# in this repo must not be dropped silently ---
NOHOSTFX="fixtures/helm-chart-no-host"

check "#206 scanner defines the no-matching-host-project Chart.yaml rule, distinct from the Terraform case" \
  "grep -qF 'A raw \`Chart.yaml\` (not Terraform-wrapped' \"\$SCANNER\" && grep -qF 'whose workload has no' \"\$SCANNER\""
check "#206 scanner says not to drop it silently, and to emit a deployment-only entry instead" \
  'prose "$SCANNER" | grep -qiF "do not drop it silently" \
   && prose "$SCANNER" | grep -qF "emit a deployment-only service entry instead"'
check "#206 scanner cross-references already-detected services' rootDir before treating a chart as orphaned" \
  'prose "$SCANNER" | grep -qiF "is there a detected service whose" && prose "$SCANNER" | grep -qF "is at or under the chart"'
check "#206 helm-chart-no-host fixture matches the issue's own repro: a Chart.yaml plus only orphaned class libraries, no host builder" \
  'grep -qF "name: reporting-connector" "$NOHOSTFX/charts/reporting-connector/Chart.yaml" \
   && [ -f "$NOHOSTFX/src/Reporting.Domain/Reporting.Domain.csproj" ] \
   && [ -f "$NOHOSTFX/src/Reporting.Infrastructure/Reporting.Infrastructure.csproj" ] \
   && ! grep -rqE "WebApplication.CreateBuilder|Host.CreateApplicationBuilder|Host.CreateDefaultBuilder|IHostBuilder|static.*Main\(" "$NOHOSTFX/src"'

# --- #209: service.name must not bake in the deployment environment ---
ENVFX="fixtures/nodejs-env-suffixed-name"

check "#209 semconv-discipline defines the service.name-bakes-in-environment WARNING rule" \
  'prose "$SEMCONV" | grep -qF "### \`service.name\` must not bake in the deployment environment (#209)" \
   && prose "$SEMCONV" | grep -qiF "WARNING, not a severe/strict-blocking rule"'
check "#209 semconv-discipline lists the known environment tokens and the fix (strip + deployment.environment.name)" \
  'prose "$SEMCONV" | grep -qF "pre-prod\`, \`preprod\`" \
   && prose "$SEMCONV" | grep -qiF "deployment.environment.name\` to the stripped token"'
check "#209 semconv-discipline treats a same-base-different-suffix pair across configs as the strongest signal" \
  'prose "$SEMCONV" | grep -qiF "The clearest, strongest signal" \
   && grep -qF "data-prep" "$SEMCONV"'
check "#209 scanner strips the suffix before recording name and raises a conformanceIssues warning" \
  'prose "$SCANNER" | grep -qiF "Strip a baked-in deployment-environment suffix before recording" \
   && prose "$SCANNER" | grep -qF "record the STRIPPED base as \`name\`" \
   && prose "$SCANNER" | grep -qF "add a \`derived.conformanceIssues\` entry (severity \`\"warning\"\`)"'
check "#209 brownfield-auditor surfaces the scanner-sourced finding verbatim rather than re-deriving it" \
  'prose "$AUDITOR" | grep -qiF "is a scanner-sourced finding, not" \
   && prose "$AUDITOR" | grep -qiF "do not re-run the"'
check "#209 terraform-gen refuses to filter on a suffixed service.name rather than silently generating" \
  'prose "$TFGEN" | grep -qiF "Never filter on a \`service.name\` that bakes in a deployment environment (#209)"'
check "#209 nodejs-env-suffixed-name fixture matches the issue's own repro: same base name, two configs, different env suffix" \
  'grep -qF "checkout-api-dev" "$ENVFX/k8s/deployment-dev.yaml" \
   && grep -qF "checkout-api-prod" "$ENVFX/k8s/deployment-prod.yaml" \
   && grep -qF "\"name\": \"checkout-api\"" "$ENVFX/package.json"'

# --- #202: scanner timestamps must come from a real clock, never the schema's example literal ---
CMDS_DISPATCHING_SCANNER="commands/otel-evaluate.md commands/otel-remediate.md commands/otel-collector.md
commands/otel-backend.md commands/otel-business-attrs.md commands/otel-uninstrument.md"

check "#202 scanner defines scanTime as a required input (mirrors semconvVersion)" \
  'grep -q "\`scanTime\`" "$SCANNER"'
check "#202 scanner is told to copy scanTime verbatim, never invent a time" \
  'prose "$SCANNER" | grep -qiE "never copy an|never invent one"'
check "#202 no field in the scanner schema still assigns the bare <ISO-8601> literal" \
  '! prose "$SCANNER" | grep -qE "\": \"<ISO-8601>\""'
check "#202 scannedAt/observedAt/derivedAt all point at the scanTime input in the schema" \
  '[ "$(prose "$SCANNER" | grep -oF "the scanTime input, verbatim" | wc -l | tr -d " ")" -eq 3 ]'

check "#202 otel-init.md Step 2 computes scanTime via date -u and passes it to the scanner" \
  'prose "$INIT" | grep -qF "date -u +%Y-%m-%dT%H:%M:%SZ" && grep -q "\`scanTime\`" "$INIT"'
check "#202 otel-init.md Step 4 runs date itself for generatedAt (no literal left to copy)" \
  '! prose "$INIT" | grep -qE "\"generatedAt\": \"<ISO-8601>\"" && grep -A2 "otel-services.json" "$INIT" | grep -q "date -u"'
check "#202 otel-instrument.md passes scanTime when it re-dispatches the scanner" \
  'grep -q "\`scanTime\`" commands/otel-instrument.md'
check "#202 otel-instrument.md Step 6 runs date itself for observedAt (no literal left to copy)" \
  '! prose commands/otel-instrument.md | grep -qE "\"observedAt\": \"<ISO-8601>\"" \
     && grep -B2 "\"observedAt\":" commands/otel-instrument.md | grep -q "date -u"'
for f in $CMDS_DISPATCHING_SCANNER; do
  check "#202 $f passes scanTime when it dispatches the scanner" \
    'grep -q "\`scanTime\`" "'"$f"'"'
done

# --- #213: endpointConfigured must follow envFrom/valueFrom, and flag instrumented-but-silent ---
CMFX="fixtures/k8s-configmap-otlp"

check "#213 scanner counts the three per-signal OTLP endpoint vars, not just the bare one" \
  'grep -q "OTEL_EXPORTER_OTLP_TRACES_ENDPOINT" "$SCANNER" \
     && grep -q "OTEL_EXPORTER_OTLP_METRICS_ENDPOINT" "$SCANNER" \
     && grep -q "OTEL_EXPORTER_OTLP_LOGS_ENDPOINT" "$SCANNER"'
check "#213 scanner is told to follow envFrom/valueFrom to the ConfigMap/Secret it names" \
  'prose "$SCANNER" | grep -qF "follow the reference" \
     && grep -q "configMapRef" "$SCANNER" && grep -q "secretRef" "$SCANNER" \
     && grep -q "configMapKeyRef" "$SCANNER" && grep -q "secretKeyRef" "$SCANNER"'
check "#213 scanner resolves a Terraform-defined ConfigMap/Secret too, not just k8s YAML" \
  'grep -q "kubernetes_config_map" "$SCANNER" && grep -q "kubernetes_secret" "$SCANNER"'
check "#213 an unresolved ConfigMap/Secret reference sets null with a notes entry, never false" \
  'prose "$SCANNER" | grep -qiE "never .false." && prose "$SCANNER" | grep -qF "not defined in this repo"'
check "#213 scanner adds a conformanceIssues warning for instrumented-but-unconfigured" \
  'prose "$SCANNER" | grep -qF "hasTraces || hasMetrics || hasLogs" \
     && prose "$SCANNER" | grep -qiE "no configured destination|SDK.s default"'

check "#213 fixture service-a's own deployment.yaml has NO direct OTEL_* literal (the trap)" \
  '! grep -q "OTEL_EXPORTER_OTLP" "$CMFX/service-a/k8s/deployment.yaml"'
check "#213 fixture service-a references the ConfigMap by name via envFrom.configMapRef" \
  'grep -q "configMapRef" "$CMFX/service-a/k8s/deployment.yaml" \
     && grep -A1 "configMapRef" "$CMFX/service-a/k8s/deployment.yaml" | grep -q "otel-config"'
check "#213 the Terraform ConfigMap that resolves the reference carries all three per-signal vars" \
  'grep -q "kubernetes_config_map" "$CMFX/infra/main.tf" \
     && grep -q "OTEL_EXPORTER_OTLP_TRACES_ENDPOINT" "$CMFX/infra/main.tf" \
     && grep -q "OTEL_EXPORTER_OTLP_METRICS_ENDPOINT" "$CMFX/infra/main.tf" \
     && grep -q "OTEL_EXPORTER_OTLP_LOGS_ENDPOINT" "$CMFX/infra/main.tf"'
check "#213 fixture service-b is instrumented (has an OTel dependency)" \
  'grep -q "@opentelemetry/sdk-node" "$CMFX/service-b/package.json"'
check "#213 fixture service-b has no OTLP endpoint anywhere — no env, no envFrom (the real gap)" \
  '! grep -qi "OTEL_EXPORTER_OTLP\|configMapRef\|secretRef" "$CMFX/service-b/k8s/deployment.yaml"'

# --- #214/#193: /otel-evaluate must write back new/corrected findings, not only refutations ----
EVAL_CMD="commands/otel-evaluate.md"
AUDITOR="agents/brownfield-auditor.md"

check "#214 the write-back applies all four auditor statuses (through apply_audit.py since #373)" \
  'grep -qF "scripts/apply_audit.py\"" "$EVAL_CMD" \
     && grep -qF "STATUSES = (\"new\", \"confirmed\", \"corrected\", \"refuted\")" scripts/apply_audit.py'
check "#214 a new CV finding is appended to conformanceIssues with source:auditor" \
  'prose "$EVAL_CMD" | grep -qF "\"source\": \"auditor\""'
check "#214 a new CR finding appends the bare attribute key to highCardinalityAttributes" \
  'grep -qF "highCardinalityAttributes new: add the key" scripts/apply_audit.py'
check "#214 merged findings are deduped by (file, violation) / by key" \
  'grep -qF "(deduplicated by file and" scripts/apply_audit.py'
check "#214 derivedAt is re-stamped with a real date -u run, not left stale" \
  'prose "$EVAL_CMD" | grep -qF -- "--now \"\$(date -u +%Y-%m-%dT%H:%M:%SZ)\"" && grep -qF "derived[\"derivedAt\"] = now" scripts/apply_audit.py'
check "#214 scanner's own conformanceIssues entries carry source:scanner (mirrors nameSource etc.)" \
  'prose "$SCANNER" | grep -qF "\"source\": \"scanner\""'
check "#214 scanner documents that /otel-evaluate is the one setting source:auditor" \
  'prose "$SCANNER" | grep -qF "sets \`\"source\": \"auditor\"\`"'
check "#214 auditor's own status vocabulary (what Step 4 reads) still names all four statuses" \
  'grep -q "\`new\`" "$AUDITOR" && grep -q "\`confirmed\`" "$AUDITOR" \
     && grep -q "\`refuted\`" "$AUDITOR" && grep -q "\`corrected\`" "$AUDITOR"'

# --- #190: deployment.environment missing from the semconv OLD->NEW table and the lint rule ----
check "#190 semconv-discipline's deprecation table has a deployment.environment row" \
  'grep -qF "\`deployment.environment\`" "$SEMCONV" && grep -qF "deployment.environment.name" "$SEMCONV"'
check "#190 the row is classified mechanical (same-value rename, not a value-shape change)" \
  'grep -A0 "deployment.environment\`.*deployment.environment.name" "$SEMCONV" | grep -q "mechanical"'
check "#190 semconv-lint's severe set names deployment.environment alongside the other three" \
  'grep -qF "deployment.environment" hooks/semconv-lint.sh'

# --- #187: freshness check must exclude vendored directories, not just vendored basenames -------
VENDORFX="fixtures/nodejs-vendored-deps"

check "#187 otel-init.md Step 1's pipeline excludes vendored dirs before the manifest match" \
  'grep -qF "node_modules|vendor" "$INIT" && prose "$INIT" | grep -qF "grep -vE"'
check "#187 scanner's identityInputs contract documents the identical exclusion" \
  'prose "$SCANNER" | grep -qF "exclude any of those matches that live under a vendored/dependency directory"'
check "#187 fixture has a committed node_modules dependency package.json (the trap)" \
  '[ -f "$VENDORFX/node_modules/some-dep/package.json" ]'

# Run the ACTUAL two-stage pipeline (vendored exclusion, then manifest match) against the fixture
# — not just a text pin — so a future edit that breaks the regex logic itself is caught, not only
# an edit that deletes the text.
VENDOR_EXCLUDE='(^|/)(node_modules|vendor|\.?venv|bin|obj)/'
MANIFEST_MATCH='(^|/)(package\.json|pnpm-workspace\.yaml|pyproject\.toml|requirements\.txt|setup\.py|go\.mod|go\.work|Cargo\.toml|Gemfile|composer\.json|pom\.xml|build\.gradle(\.kts)?|settings\.gradle(\.kts)?|global\.json|Directory\.Packages\.props|[^/]+\.(csproj|fsproj|sln)|Dockerfile|host\.json|serverless\.yml|CODEOWNERS)$'
PIPELINE_RESULT=$({ git ls-files -- "$VENDORFX"; git ls-files --others --exclude-standard -- "$VENDORFX"; } \
  | grep -vE "$VENDOR_EXCLUDE" | grep -E "$MANIFEST_MATCH" | sort)
check "#187 the pipeline keeps the real package.json" \
  '[ "$PIPELINE_RESULT" = "'"$VENDORFX"'/package.json" ]'
check "#187 the pipeline drops the vendored node_modules package.json (the actual bug)" \
  '! echo "$PIPELINE_RESULT" | grep -q "node_modules"'

# --- #181: suffixed/prefixed Dockerfiles must be identity inputs too ----------------------------
DOCKERFX="fixtures/suffixed-dockerfile-service"

check "#181 otel-init.md Step 1's regex accepts a suffixed/prefixed Dockerfile, not just the bare name" \
  'grep -qF "([^/]+\.)?Dockerfile(\.[^/]+)?" "$INIT"'
check "#181 scanner's read list names both the suffix and prefix forms" \
  'grep -qF "Dockerfile.<suffix>" "$SCANNER" && grep -qF "<prefix>.Dockerfile" "$SCANNER"'
check "#181 scanner's identityInputs basename list carries the same pattern tokens" \
  'prose "$SCANNER" | grep -qF "any \`Dockerfile\`/\`Dockerfile.*\`/\`*.Dockerfile\`"'
check "#181 fixture carries a suffixed Dockerfile with no other manifest under its root (repro intact)" \
  '[ -f "$DOCKERFX/platform/docker/Dockerfile.keycloak" ] \
     && [ "$(find "$DOCKERFX/platform" -type f | grep -vE "k8s/deployment.yaml|docker/Dockerfile.keycloak" | wc -l)" -eq 0 ]'

# Run the ACTUAL regex (same reasoning as #187) against the fixture: the suffixed Dockerfile must
# be the service's identity input, proving the logic, not just that the pattern text exists.
MANIFEST_MATCH='(^|/)(package\.json|pnpm-workspace\.yaml|pyproject\.toml|requirements\.txt|setup\.py|go\.mod|go\.work|Cargo\.toml|Gemfile|composer\.json|pom\.xml|build\.gradle(\.kts)?|settings\.gradle(\.kts)?|global\.json|Directory\.Packages\.props|[^/]+\.(csproj|fsproj|sln)|([^/]+\.)?Dockerfile(\.[^/]+)?|host\.json|serverless\.yml|CODEOWNERS)$'
DOCKER_MATCH=$(find "$DOCKERFX" -type f | sed 's|^\./||' | grep -E "$MANIFEST_MATCH" || true)
check "#181 the regex matches the suffixed Dockerfile as the service's identity input" \
  'echo "$DOCKER_MATCH" | grep -q "Dockerfile.keycloak"'

# --- #179: aspnetcore/minimal-api/blazor framework values had no detection rule -------------------
ASPFX="fixtures/dotnet-aspnetcore-controllers"
MINAPIFX="fixtures/dotnet-greenfield"
BLAZORFX="fixtures/dotnet-blazor-wasm"

check "#179 framework enum names all three .NET values in the Step 2 prose (not just the schema)" \
  'prose "$SCANNER" | grep -qF "\`aspnetcore\`, \`minimal-api\`, \`blazor\`"'
check "#179 aspnetcore rule keys on AddControllers/MapControllers" \
  'grep -qF "AddControllers(" "$SCANNER" && grep -qF "MapControllers(" "$SCANNER"'
check "#179 minimal-api rule keys on WebApplication.CreateBuilder + app.Map* with NO controllers" \
  'prose "$SCANNER" | grep -qF "WebApplication.CreateBuilder\` call and at" && prose "$SCANNER" | grep -qiE "NO \`AddControllers"'
check "#179 blazor framework reuses the existing runtime:browser SDK signal (one signal, two fields)" \
  'prose "$SCANNER" | grep -qF "same \`Microsoft.NET.Sdk.BlazorWebAssembly\` SDK signal"'

check "#179 new aspnetcore fixture has AddControllers/MapControllers, no inline Map(Get|Post) routes" \
  'grep -q "AddControllers()" "$ASPFX/Program.cs" && grep -q "MapControllers()" "$ASPFX/Program.cs" \
     && ! grep -qE "MapGet\(|MapPost\(" "$ASPFX/Program.cs"'
check "#179 new aspnetcore fixture routes live on an [ApiController] class" \
  'grep -q "\[ApiController\]" "$ASPFX/Controllers/OrdersController.cs"'
check "#179 new aspnetcore fixture declares no OTel package reference (greenfield)" \
  '! grep -rqiE "Include=\"OpenTelemetry|@opentelemetry" "$ASPFX"'
check "#179 existing dotnet-greenfield fixture is the minimal-api trap: inline Map* with NO controllers" \
  'grep -q "WebApplication.CreateBuilder" "$MINAPIFX/Program.cs" && grep -qE "MapGet\(" "$MINAPIFX/Program.cs" \
     && ! grep -qE "AddControllers\(|MapControllers\(" "$MINAPIFX/Program.cs"'
check "#179 existing dotnet-blazor-wasm fixture still carries the SDK signal this rule reuses" \
  'grep -q "Microsoft.NET.Sdk.BlazorWebAssembly" "$BLAZORFX/portal-web.csproj"'

# --- #180: service-name inference had no rule for .NET or deployment-only workloads -------------
PASCALFX="fixtures/dotnet-pascal-name"
DOCKERDEPLOYFX="fixtures/suffixed-dockerfile-service"

check "#180 .NET has no tier-4 manifest name (the csproj has no name field)" \
  'prose "$SCANNER" | grep -qiE "\.NET has no name field|does not apply to it"'
check "#180 .NET priority is AssemblyName, then RootNamespace, then filename" \
  'grep -qF "csproj#AssemblyName" "$SCANNER" && grep -qF "csproj#RootNamespace" "$SCANNER" \
     && grep -qF "csproj#filename" "$SCANNER"'
check "#180 the .NET-inferred name is normalised to kebab-case before being recorded" \
  'prose "$SCANNER" | grep -qiE "normalise it to kebab-case"'
check "#180 the .NET-inferred name's confidence (0.75) sits below the 0.9 auto-write threshold" \
  'prose "$SCANNER" | grep -qF "nameConfidence: 0.75" && prose "$SCANNER" | grep -qF "0.9 auto-write threshold"'
check "#180 a new tier reads the workload's own deployed name (k8s/Compose/Helm)" \
  'grep -qF "k8s-deployment-name" "$SCANNER" && grep -qF "compose-service-key" "$SCANNER" \
     && grep -qF "helm-release-name" "$SCANNER"'
check "#180 the deployed-name tier explicitly beats the directory name" \
  'prose "$SCANNER" | grep -qF "This beats the\n     directory name" || prose "$SCANNER" | grep -qF "beats the"'
check "#180 schema nameSource enum carries every new value (.NET + deployment tiers)" \
  'prose "$SCANNER" | grep -qF "k8s-deployment-name | compose-service-key | helm-release-name" \
     && prose "$SCANNER" | grep -qF "csproj#AssemblyName | csproj#RootNamespace | csproj#filename"'

check "#180 dotnet-pascal-name fixture has the PascalCase trap with no Assembly/RootNamespace override" \
  '[ -f "$PASCALFX/SomeAgent/SomeAgent.csproj" ] \
     && ! sed -n "/<PropertyGroup>/,/<\/PropertyGroup>/p" "$PASCALFX/SomeAgent/SomeAgent.csproj" | grep -qE "AssemblyName|RootNamespace"'
check "#180 dotnet-pascal-name fixture declares no OTel package reference (greenfield)" \
  '! grep -rqiE "Include=\"OpenTelemetry|@opentelemetry" "$PASCALFX"'
check "#180 suffixed-dockerfile-service's k8s Deployment name (keycloak) differs from its directory name (the beats-dir-name case)" \
  'grep -A2 "kind: Deployment" "$DOCKERDEPLOYFX/platform/k8s/deployment.yaml" | grep -q "name: keycloak" \
     && [ "$(basename "$DOCKERDEPLOYFX")" != "keycloak" ]'

# --- #170: Next.js runnableEntry must never be a React component (app/layout.tsx) ---------------
NEXTGREEN="fixtures/nextjs-greenfield"
NEXTHOOK="fixtures/nextjs-onrequesterror-old"

check "#170 scanner explicitly excludes app/layout.tsx and other app/pages components" \
  'prose "$SCANNER" | grep -qF "is NOT" && grep -qiE "app/layout\.tsx" "$SCANNER" \
     && prose "$SCANNER" | grep -qiE "never a process entry point"'
check "#170 when instrumentation.{ts,js} already exists, the scanner records ITS path" \
  'prose "$SCANNER" | grep -qiE "If an .instrumentation\.\{ts,js\}. hook already exists" \
     && prose "$SCANNER" | grep -qF "record ITS path"'
check "#170 with no bootstrap yet, the scanner records the real process entry, not a component" \
  'prose "$SCANNER" | grep -qF "next start" && grep -qF ".next/standalone/server.js" "$SCANNER"'
check "#170 the process-entry fallback is flagged as build output / not a repo file" \
  'prose "$SCANNER" | grep -qiE "is build output, not|is the CLI command, not a repo file"'
check "#170 /otel-evaluate checks derived.notes before Read-ing runnableEntry (it may not be a file)" \
  'prose commands/otel-evaluate.md | grep -qF "runnableEntry\` is not always a repo file" \
     && prose commands/otel-evaluate.md | grep -qF "Check \`derived.notes\`"'

check "#170 nextjs-greenfield fixture has layout.js but NO instrumentation hook (Branch B trap)" \
  '[ -f "$NEXTGREEN/app/layout.js" ] && [ ! -f "$NEXTGREEN/instrumentation.js" ] \
     && [ ! -f "$NEXTGREEN/instrumentation.ts" ] && [ ! -f "$NEXTGREEN/src/instrumentation.js" ]'
check "#170 nextjs-greenfield has no output:standalone, so the fallback is next start, not server.js" \
  '! grep -q "standalone" "$NEXTGREEN/next.config.js"'
check "#170 nextjs-onrequesterror-old fixture already has a root instrumentation.ts (Branch A repro)" \
  '[ -f "$NEXTHOOK/instrumentation.ts" ]'

# --- #185: /otel-backend had no service selection in a multi-service repo -----------------------
BACKEND_CMD="commands/otel-backend.md"
TFGEN="agents/terraform-gen.md"

check "#185 /otel-backend declares --service (argument-hint and Flags)" \
  'prose "$BACKEND_CMD" | grep -q "\[--service <id>|all\]" && grep -q "^- \`--service <id>\`" "$BACKEND_CMD"'
check "#185 Step 3 candidate rule: inScope + a real signal, OR generatorSupported:false" \
  'prose "$BACKEND_CMD" | grep -qF "existingOtel.hasTraces || existingOtel.hasMetrics || existingOtel.hasLogs" \
     && prose "$BACKEND_CMD" | grep -qF "generatorSupported: false\` — \`terraform-gen\`"'
check "#185 never defaults to the first service — explicit list-and-ask, mirroring /otel-instrument" \
  'prose "$BACKEND_CMD" | grep -qF "Never default to the first"'
check "#185 excluded services are named with a reason (browser out of scope / no telemetry yet)" \
  'prose "$BACKEND_CMD" | grep -qiE "runtime is browser, out of scope" \
     && prose "$BACKEND_CMD" | grep -qiE "no telemetry yet; run /otel-instrument first"'
check "#185 --service all fans out per-service output dirs so modules never collide" \
  'grep -qF "<service.id>/" "$BACKEND_CMD" && prose "$BACKEND_CMD" | grep -qF "never collide"'
check "#185 Step 5 passes the SELECTED service object to terraform-gen, not the whole context" \
  'prose "$BACKEND_CMD" | grep -qF "the SELECTED service object from Step 3"'

check "#185 terraform-gen's Input requires a single service object, not context.services" \
  'prose "$TFGEN" | grep -qF "\`service\` — the single service object the dispatching command selected"'
check "#185 terraform-gen refuses on a missing/malformed service, never picks its own" \
  'prose "$TFGEN" | grep -qF "never from \`context.services[0]\` or any other service you pick yourself"'
check "#185 terraform-gen's no-real-service refusal checks the service input, not context.services" \
  'prose "$TFGEN" | grep -qF "If no \`service\`"'

# --- #194: a bootstrap whose setup catches its own exception reads as healthy from source alone -
EVALCMD="commands/otel-evaluate.md"
AUDITOR2="agents/brownfield-auditor.md"
SILENTFX="fixtures/python-silent-bootstrap-failure"

check "#194 /otel-evaluate adds a bootstrap-health verification step (the command has Bash)" \
  'prose "$EVALCMD" | grep -qF "Verify the bootstrap actually initializes"'
check "#194 the check is reasoned around the no-op provider lacking a working shutdown method" \
  'prose "$EVALCMD" | grep -qF "lacks a working \`shutdown\` method"'
check "#194 deps-absent defers rather than assuming health (checked: false, not healthy)" \
  'prose "$EVALCMD" | grep -qF "{\"checked\": false, \"reason\": \"<what is missing>\"}" && prose "$EVALCMD" | grep -qiE "do not assume health"'
check "#194 the result is passed to the auditor as bootstrapHealth" \
  'prose "$EVALCMD" | grep -qF "\`bootstrapHealth\`: the per-service result from Step 3"'
check "#194 auditor's Input defines bootstrapHealth as a fact, not a claim to re-derive" \
  'prose "$AUDITOR2" | grep -qF "NOT something" && prose "$AUDITOR2" | grep -qF "take it as given"'
check "#194 a try/except around setup must NOT be read as a clean bill of health" \
  'prose "$AUDITOR2" | grep -qiE "do not read a .try./.except. \(or .try./.catch.\) around setup as a clean bill of"'
check "#194 a caught-and-silenced signal is reported HIGH, correctly below the CRITICAL (crash) bar" \
  'prose "$AUDITOR2" | grep -qF "HIGH\` Telemetry Configuration finding" \
     && prose "$AUDITOR2" | grep -qF "does not clear the" && prose "$AUDITOR2" | grep -qF "\`CRITICAL\` bar"'
check "#194 checked:false is reported as unverified, never as healthy" \
  'prose "$AUDITOR2" | grep -qiE "checked: false. means unknown, not healthy"'

check "#194 fixture's setup() wraps the broken import in its own try/except (the repro)" \
  'grep -q "try:" "$SILENTFX/tracing.py" && grep -q "except Exception" "$SILENTFX/tracing.py"'
check "#194 fixture's pyproject.toml pins OTel with minimum-version floors only (>=)" \
  'grep -qE "opentelemetry-sdk>=" "$SILENTFX/pyproject.toml"'
check "#194 fixture carries the exact wrong import that raises under current SDK versions" \
  'grep -qF "from opentelemetry.sdk.logs import LoggerProvider" "$SILENTFX/tracing.py"'

# --- #177: a header claiming "otel-as-code v0.1.0" is eight-plus minor versions stale ------------
# Scoped to the exact contiguous phrase, not bare "0.1.0" — ROADMAP.md's "0.1.0 MVP — shipped"
# milestone reference and every SKILL.md's own frontmatter `version: 0.1.0` are unrelated and
# legitimately unaffected by this fix; only a HEADER stamping this literal phrase is the bug.
check "#177 no file anywhere stamps the literal 'otel-as-code v0.1.0' header" \
  '! grep -rq "otel-as-code v0\.1\.0" \
     --include="*.md" --include="*.cs" --include="*.snap" --include="*.js" --include="*.py" \
     --include="*.go" --include="*.rb" --include="*.env" \
     commands/ agents/ skills/ tests/snapshots/'
check "#177 scanner's Input defines pluginVersion, copied verbatim (mirrors #202's scanTime)" \
  'prose "$SCANNER" | grep -qF "\`pluginVersion\` — the installed plugin" \
     && prose "$SCANNER" | grep -qF "never a literal placeholder"'
check "#177 every one of the 8 scanner-dispatching commands passes pluginVersion" \
  '( for f in commands/otel-init.md commands/otel-evaluate.md commands/otel-remediate.md \
       commands/otel-collector.md commands/otel-backend.md commands/otel-business-attrs.md \
       commands/otel-uninstrument.md commands/otel-instrument.md; do \
         grep -q "pluginVersion" "$f" || exit 1; \
       done )'
check "#177 instrumentation-gen's Input defines pluginVersion, stamped into <PLUGIN_VERSION>" \
  'prose agents/instrumentation-gen.md | grep -qF "Stamp it into the" \
     && prose agents/instrumentation-gen.md | grep -qF "<PLUGIN_VERSION>\` header placeholder"'
check "#177 terraform-gen's Input defines pluginVersion the same way" \
  'prose agents/terraform-gen.md | grep -qF "<PLUGIN_VERSION>\` placeholder; you cannot read"'
check "#177 otel-collector.md reads plugin.json itself (direct write, no subagent)" \
  'prose commands/otel-collector.md | grep -qF "read the \`version\` field from" \
     && prose commands/otel-collector.md | grep -qF "ACTUAL installed version"'
check "#177 golden snapshots show the CURRENT installed plugin version, not a stale literal" \
  'PLUGVER=$(python3 -c "import json; print(json.load(open(\".claude-plugin/plugin.json\"))[\"version\"])"); \
   [ "$(grep -rl "otel-as-code v${PLUGVER}" tests/snapshots/ | wc -l)" -eq 21 ]'

# --- #191: the printed "docker run" omits the endpoint otelcol-contrib refuses to start without -
COLLECTOR_CMD="commands/otel-collector.md"

check "#191 the printed docker run sets OTEL_EXPORTER_OTLP_ENDPOINT, not just the app hint" \
  'prose "$COLLECTOR_CMD" | grep -qF -- "-e OTEL_EXPORTER_OTLP_ENDPOINT="'
check "#191 the two OTEL_EXPORTER_OTLP_ENDPOINT hops are explicitly distinguished" \
  'prose "$COLLECTOR_CMD" | grep -qiE "COLLECTOR.s own upstream" \
     && prose "$COLLECTOR_CMD" | grep -qiE "DIFFERENT hop from the next line"'
check "#191 the app-side line is explicitly labeled as the other hop" \
  'prose "$COLLECTOR_CMD" | grep -qF "NOT the line above"'

# --- #188: fastify/koa/nestjs had no detection rule, although instrumentation-gen branches on them
FASTIFYFX="fixtures/nodejs-fastify-app"
KOAFX="fixtures/nodejs-koa-app"
NESTFX="fixtures/nodejs-nestjs-app"

check "#188 framework enum names fastify/koa/nestjs in the prose (not just the schema)" \
  'prose "$SCANNER" | grep -qF "\`express\`, \`fastify\`, \`koa\`, \`nestjs\`"'
check "#188 nestjs is detected from @nestjs/core, never a literal nestjs dependency" \
  'grep -qF "@nestjs/core" "$SCANNER" && prose "$SCANNER" | grep -qiE "Nest.s packages are scoped"'
check "#188 nestjs is checked BEFORE fastify (platform-fastify must not win)" \
  'prose "$SCANNER" | grep -qiE "Check \`nestjs\` FIRST, before \`fastify\`"'
check "#188 the don't-collapse count was updated to include all three new values" \
  'prose "$SCANNER" | grep -qF "these twelve to \`other\`" && grep -qF "fastify\`/\`koa\`/\`nestjs\`" "$SCANNER"'
check "#188 schema framework enum carries fastify/koa/nestjs too" \
  'grep -qF "<express|fastify|koa|nestjs|fastapi" "$SCANNER"'

check "#188 fastify fixture carries the literal fastify dependency (the trap)" \
  'grep -q "\"fastify\":" "$FASTIFYFX/package.json"'
check "#188 koa fixture carries the literal koa dependency (the trap)" \
  'grep -q "\"koa\":" "$KOAFX/package.json"'
check "#188 nestjs fixture carries BOTH @nestjs/core AND @nestjs/platform-fastify (the priority trap)" \
  'grep -q "@nestjs/core" "$NESTFX/package.json" && grep -q "@nestjs/platform-fastify" "$NESTFX/package.json"'
for fx in "$FASTIFYFX" "$KOAFX" "$NESTFX"; do
  check "#188 $(basename "$fx") stays greenfield (no OTel dep)" \
    "! grep -rqi opentelemetry $fx"
done

# --- #210: a Spark/batch workload must not collapse into generatorSupported:true for jvm --------
SPARKFX="fixtures/java-spark-batch-job"

check "#210 jvm's generatorSupported:true carries an explicit batch-job exception" \
  'prose "$SCANNER" | grep -qF "\`jvm\` — **except a batch job**"'
check "#210 all four batch signals are named: spark-submit, SparkSession, org.apache.spark, CronJob/Job" \
  'grep -qF "\`spark-submit\`" "$SCANNER" && grep -qF "\`SparkSession\`" "$SCANNER" \
     && grep -qF "\`org.apache.spark\`" "$SCANNER" && prose "$SCANNER" | grep -qF "\`kind: CronJob\`"'
check "#210 a detected batch job is generatorSupported:false but still inScope:true" \
  'prose "$SCANNER" | grep -qF "generatorSupported: false\`, \`inScope: true\`"'
check "#210 instrumentableReason example names the Spark/batch shape" \
  'prose "$SCANNER" | grep -qF "Spark batch job (spark-submit / SparkSession / org.apache.spark)"'

check "#210 fixture's pom.xml carries the org.apache.spark dependency group (the trap)" \
  'grep -q "<groupId>org.apache.spark</groupId>" "$SPARKFX/pom.xml"'
check "#210 fixture's source constructs a SparkSession" \
  'grep -rq "SparkSession" "$SPARKFX/src"'
check "#210 fixture's Dockerfile ENTRYPOINT runs spark-submit" \
  'grep -q "spark-submit" "$SPARKFX/Dockerfile"'
check "#210 fixture's k8s manifest is a CronJob, not a Deployment" \
  'grep -q "kind: CronJob" "$SPARKFX/k8s/cronjob.yaml"'
check "#210 fixture stays greenfield (no OTel dep)" \
  '! grep -rqi opentelemetry "$SPARKFX"'

# --- #184: drift_check.py had no NuGet source, so .NET pins were invisible to every report ------
DRIFTPY="scripts/drift_check.py"

check "#184 drift_check.py defines a NuGet lookup" \
  'grep -qF "def latest_nuget(pkg):" "$DRIFTPY"'
check "#184 drift_check.py parses the .NET pins from instrumentation-gen.md" \
  'grep -qF "def dotnet_pins():" "$DRIFTPY"'
check "#184 main() wires dotnet_pins into the report, not just defines it" \
  'grep -qF "for pkg, pinned in dotnet_pins():" "$DRIFTPY"'
check "#184 the module docstring lists .NET alongside the other ecosystems it checks" \
  'grep -qF ".NET OTel SDK packages" "$DRIFTPY"'
check "#184 no .NET pin location still reads the stale 1.18.0" \
  '! grep -E "OpenTelemetry\.[A-Za-z.]+.*1\.18\.0" agents/instrumentation-gen.md tests/snapshots/instrument/dotnet/checkout-api.csproj'
check "#184 the .NET pins agree between the generator and its golden for each package, in lockstep" \
  'python3 -c "
import re
gen = open(\"agents/instrumentation-gen.md\").read()
gold = open(\"tests/snapshots/instrument/dotnet/checkout-api.csproj\").read()
gen_pins = dict(re.findall(r\"dotnet add package (OpenTelemetry\.[A-Za-z.]+)\s+#\s*([0-9.]+)\", gen))
gold_pins = dict(re.findall(r\"PackageReference Include=.(OpenTelemetry\.[A-Za-z.]+). Version=.([0-9.]+).\", gold))
assert set(gen_pins) == set(gold_pins) and gen_pins == gold_pins, (gen_pins, gold_pins)
assert len(gen_pins) == 4, gen_pins
"'

# --- #205: .NET OTel call sites in a sibling Domain/Infrastructure project were missed ----------
SIBLINGFX="fixtures/dotnet-sibling-projects"

check "#205 scanner follows the host's ProjectReference items for existingOtel detection" \
  'prose "$SCANNER" | grep -qF "also follow the host project" && prose "$SCANNER" | grep -qF "\`<ProjectReference>\` items"'
check "#205 recorded paths need not be under rootDir" \
  'prose "$SCANNER" | grep -qF "need to be under \`rootDir\`"'
check "#205 ProjectReference following has no depth limit (nested library references too)" \
  'prose "$SCANNER" | grep -qiE "no depth limit"'

check "#205 fixture's host Api.csproj references the sibling Api.Domain project (the trap)" \
  'grep -q "ProjectReference Include=\"../Api.Domain/Api.Domain.csproj\"" "$SIBLINGFX/src/Api/Api.csproj"'
check "#205 fixtures ActivitySource lives in Api.Domain, outside Api own rootDir" \
  'grep -rq "new ActivitySource" "$SIBLINGFX/src/Api.Domain" && ! grep -rq "new ActivitySource" "$SIBLINGFX/src/Api"/*.cs'
check "#205 fixture stays greenfield (no OTel package reference)" \
  '! grep -rqiE "Include=\"OpenTelemetry" "$SIBLINGFX"'

# --- #224: deploymentEnvConfigured must count build-time-prefixed variants, not just bare DEPLOYMENT_ENV ---
VITEFX="fixtures/vite-browser-deployment-env"
SCANNER="agents/repo-context-scanner.md"
GEN="agents/instrumentation-gen.md"

check "#224 scanner counts VITE_/NEXT_PUBLIC_/REACT_APP_-prefixed DEPLOYMENT_ENV as true, not just bare" \
  'prose "$SCANNER" | grep -qF "Build-time-prefixed variants also count as \`true\` (#224)" \
   && prose "$SCANNER" | grep -qF "\`VITE_DEPLOYMENT_ENV\` (Vite), \`NEXT_PUBLIC_DEPLOYMENT_ENV\`" \
   && prose "$SCANNER" | grep -qF "\`REACT_APP_DEPLOYMENT_ENV\` (Create React App)"'
check "#224 scanner records which exact variable name was found as evidence" \
  'prose "$SCANNER" | grep -qF "record **which exact variable name was found** in" \
   && prose "$SCANNER" | grep -qF "deploymentEnvConfigured: true via VITE_DEPLOYMENT_ENV"'
check "#224 scanner checks the prefixed variants IN ADDITION TO bare DEPLOYMENT_ENV, not instead of it" \
  'prose "$SCANNER" | grep -qF "never instead of, the bare"'
check "#224 instrumentation-gen notes VITE_/REACT_APP_ never reach it (runtime:browser is refused) but NEXT_PUBLIC_ can" \
  'prose "$GEN" | grep -qF "only ever appear on a \`runtime: browser\` service, which this generator" \
   && prose "$GEN" | grep -qF "is the one exception"'
check "#224 instrumentation-gen says to generate the env read against the confirmed prefixed name for Next.js SSR" \
  'prose "$GEN" | grep -qF "generate the" && prose "$GEN" | grep -qF "Next.js bootstrap'"'"'s env read against the confirmed name instead of bare"'
check "#224 vite-browser-deployment-env fixture matches the issue's repro: a Vite SPA with VITE_DEPLOYMENT_ENV baked in" \
  'grep -qF "VITE_DEPLOYMENT_ENV=production" "$VITEFX/.env.example" \
   && grep -q "\"vite\"" "$VITEFX/package.json" \
   && [ ! -f "$VITEFX/server.js" ]'

echo "Results: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
