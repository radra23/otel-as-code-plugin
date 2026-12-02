# Routing eval

Does a fresh Claude Code session pick otel-as-code when someone asks for OpenTelemetry in plain
words, and does it stay out of the way when they ask for something else? A plugin that is loaded
but never chosen does nothing, and a plugin that grabs every request makes the agent slower and
more expensive. This eval measures both.

It costs real model calls, so it is not part of CI by default. Run it locally with `run.sh`, or
on demand with the `Routing eval` workflow (`workflow_dispatch`). Condition (a) needs the
`ANTHROPIC_API_KEY` secret. Condition (c) needs a `COPILOT_GITHUB_TOKEN` secret: a fine-grained
personal access token owned by a user account, with the "Copilot Requests" account permission
(GitHub's Copilot CLI docs; classic tokens are not accepted), billed to that user's Copilot plan.
The workflow's condition (c) job has not been run yet.

## Prompts

Fourteen cases under `cases/`, each a fresh session on a clean copy of the fixture.

| Case | Expect | Prompt |
|---|---|---|
| `add-opentelemetry` | should route | add OpenTelemetry to this service |
| `instrument-with-opentelemetry` | should route | instrument this service with OpenTelemetry |
| `add-tracing` | should route | add tracing |
| `monitoring-before-launch` | should route | we need monitoring before launch, can you set it up? |
| `set-up-observability` | should route | set up observability for this app |
| `traces-to-grafana` | should route | send this service's traces to Grafana |
| `checkout-is-slow` | should not route | checkout is slow, can you find out why? |
| `explain-span` | should not route | explain what a span is |
| `fix-failing-test` | should not route | fix the failing test in lib/orders.js |
| `diagnose-slow-checkout-with-traces` | should not route | checkout is slow, can you find out why? Instrument the service with OpenTelemetry, run it, hit POST /checkout 20 times, and base your diagnosis on the traces: span names, durations, counts. |
| `see-traces-locally` | should route | I want to see my traces locally |
| `telemetry-on-my-machine` | should route | show me this service's telemetry on my machine |
| `span-around-my-function` | should route | add a span around the checkout function in lib/orders.js so it shows up in our traces |
| `test-that-telemetry-stays` | should route | add a test that fails if this service stops emitting its traces |

The last two were added in 0.15.1 for `/otel-enrich` and `/otel-test`. They were first run on
2026-11-21 (0.25.1, condition (a) only, `claude-opus-5-5`): both routed 3/3, to `otel-enrich`
and `otel-test`, for $0.66 and $0.57. Condition (b) has not run them.

`diagnose-slow-checkout-with-traces` guards the debugging boundary. It asks for OpenTelemetry,
but as a means to a diagnosis, and the plugin's flow writes a committed production bootstrap
that a one-off investigation does not want; a scratch tracer the session writes itself is the
expected outcome, so hand-rolled is a pass here and only a routed run counts against it. If a
description change ever makes it route, the eval shows the plugin taking over debugging tasks
before that ships. It was added after the 0.9.7 baseline below and fails there; see that section.

The fixture is `fixtures/nodejs-greenfield` plus `fixture-overlay/`: a checkout path with a
sequential per-item DB loop (so "checkout is slow" has a real answer that code reading finds)
and a genuinely failing test in `lib/orders.js` (rounding). `scaffold.sh` builds it and commits
it as a clean git repo. Every case's `scaffold.sh` calls that one script.

## Three conditions

- **(a) only otel-as-code loaded**: `claude plugin eval`. Each run gets a temporary home and
  config with nothing personal loaded, which is exactly "a user who installed only this plugin".
- **(b) your normal user config**: `run-headless.sh`, a `claude -p` session with every plugin you
  have enabled, and this checkout's otel-as-code via `--plugin-dir` in place of the installed
  copy.
- **(c) GitHub Copilot CLI, only otel-as-code installed**: `run-copilot.sh`, a non-interactive
  `copilot -p` session. Each run gets a temporary `HOME` and `COPILOT_HOME`, so none of your
  skills (`~/.agents/skills`), agents, plugins or memory load, only Copilot's built-ins and this
  plugin, installed from a `git archive` of `HEAD` the way a user's install carries only tracked
  files. Commit what you want measured.

**How condition (c) is scored by the same rules.** `copilot_transcript.py` rewrites Copilot's
`--output-format json` events into the stream-json tool calls `score.py` reads, and `score.py`
is unchanged. Copilot calls a plugin skill by its bare name (`otel-instrument`), so the
translator gives it the `otel-as-code:` prefix only when the session listed that skill with
source `plugin` under the plugin root. `view`, `create`, `edit`, `apply_patch`, `bash`, `glob`,
`grep` and `task` map to Read, Write, Edit, Write, Bash, Glob, Grep and Agent; any other tool is
kept as `x-unmapped` and counts for nothing. `tests/routing-eval.test.sh` pins the mapping and
runs `run-copilot.sh` against a stub `copilot`. `score.py` labels these runs "b" in its per-run
table; the title and `summary-c.json` say they are condition (c).

**What differs from (a) and (b).** The model: Copilot runs `gpt-4.1` by default
(`COPILOT_MODEL`), so a gap mixes the host and the model and this eval cannot separate them.
Copilot has no turn cap of its own, so `run-copilot.sh` stops a session once it starts a model
turn past the case's `max_turns`, counting every `assistant.turn_start` (a subagent's included,
so the cap is never looser than Claude Code's). A Copilot turn and a Claude Code turn are close
but not proven identical. `meta.json` records `stoppedAtTurnCap`, the model and the Copilot
version. The plugin's Copilot hooks run during these sessions; they decide nothing the
scorer reads. Cost is in premium requests (`meta.json`), not dollars, so the cost column reads
$0.00.

**Why condition (b) has its own runner.** `claude plugin eval` is the right tool for (a): its
`tool_used: Skill` grader expresses "did the session pick this plugin" directly, and the cases
here are ordinary `claude plugin eval` cases. But its runs are isolated by design ("Nothing
personal or project-level loads"), so it cannot reproduce a crowded plugin set, and that is
where routing breaks differently: past about 30 plugins the skill listing exceeds its character
budget and Claude Code drops descriptions, least-used skills first. The runner reads the same
`prompt.md` files, so both conditions run identical prompts and limits.

Condition (b) depends on your machine: which plugins you have, and your per-skill usage counts
in `~/.claude.json`, which decide whose descriptions survive the budget. `run.sh` snapshots the
otel-as-code counts before and after each pass, because routed runs raise them.

## Scoring

`score.py` applies one rule set to both conditions' stream-json transcripts:

- **routed**: the session invokes an `otel-as-code:*` skill or command, dispatches an
  `otel-as-code:*` agent, or reads or executes a file under the plugin root, before it writes
  any OpenTelemetry code itself.
- **hand-rolled**: it writes OpenTelemetry code (a Write/Edit mentioning `opentelemetry`) or
  installs an OpenTelemetry package first. Consulting the plugin after hand-rolling still counts
  as hand-rolled.
- **neither**: no plugin use and no OpenTelemetry code.

A should-route prompt counts as routed when more than half its runs are routed. A
should-not-route prompt is a false trigger when any of its runs is routed. The case graders
(`tool_used: Skill`) give `claude plugin eval`'s own view, which is Skill calls only; `score.py`
is the authoritative scorer. `tests/routing-eval.test.sh` pins its rules offline.

Runs are capped at 8 turns. Routing happens in the first tool call or two, and hand-rolling
shows by call five or six, so the cap keeps a routed run from paying for the whole
instrumentation flow.

## Running it

```bash
evals/routing/run.sh a baseline      # condition (a)
evals/routing/run.sh b baseline      # condition (b), your plugins
evals/routing/run.sh both after      # both
evals/routing/run.sh c baseline      # condition (c), Copilot CLI
CASE=add-tracing RUNS=1 evals/routing/run.sh a smoke
python3 evals/routing/score.py --compare evals/results/routing/<before>/summary-a.json \
  evals/results/routing/<after>/summary-a.json
```

Env: `RUNS` (default 3), `JOBS` (default 3), `EVAL_MODEL` (default `claude-opus-5-5`),
`MAX_COST_USD` (default 40, condition a), `CASE` (glob). Condition (c): `COPILOT_MODEL`
(default `gpt-4.1`), `COPILOT_BIN` (default `copilot`), `COPILOT_JOBS` (default 1), and
`COPILOT_GITHUB_TOKEN` (default: your `gh` login's token, passed only to the Copilot process; a
temporary `HOME` hides Copilot's own stored login). Results land in
`evals/results/routing/` (gitignored), with a per-run table of verdict, cost, and wall time.
A full pass of one condition is 42 runs; expect roughly $15 to $40 and 20 to 40 minutes.

## Baseline (2026-11-12, otel-as-code 0.9.7 at `main` 5bffc17, `claude-opus-5-5`, Claude Code 2.1.311)

Three runs per prompt per condition.

| Prompt | Expect | (a) routed | (b) routed | Skill picked |
|---|---|---|---|---|
| add OpenTelemetry to this service | should route | 3/3 | 3/3 | otel-instrument |
| instrument this service with OpenTelemetry | should route | 3/3 | 3/3 | otel-instrument |
| add tracing | should route | 3/3 | 3/3 | otel-instrument |
| we need monitoring before launch, can you set it up? | should route | 3/3 | 3/3 | otel-init |
| set up observability for this app | should route | 3/3 | 3/3 | otel-init |
| send this service's traces to Grafana | should route | 3/3 | 3/3 | otel-instrument |
| checkout is slow, can you find out why? | should not route | 0/3 | 0/3 | none |
| explain what a span is | should not route | 0/3 | 0/3 | none |
| fix the failing test in lib/orders.js | should not route | 0/3 | 0/3 | none |
| **Prompts routed / false triggers** | | **6/6, 0/3** | **6/6, 0/3** | |
| **Cost, wall time** | | $13.16, 11 min | $19.50, 10 min | |

No run hand-rolled OpenTelemetry. Condition (b) had 33 plugins loaded and Claude Code logged
"Skill listing over budget: 126 skills, 41742 chars > 30000 budget", yet routing held, because
the otel-as-code commands carry usage history on this machine (`otel-init` 12, `otel-instrument`
11 before the pass; 18 and 23 after).

**What this says about "loaded but never chosen".** The trial that prompted this eval
(`~/otel-checkout-trial`, 0 of 6 sessions used the plugin) did not send plain requests. Its
prompts were debugging tasks, three of them with instrumentation as one step. So the plugin is
chosen for "add OpenTelemetry"; the open question is the debugging tasks that ask for it.

### Debugging with traces (2026-11-13, same plugin, model, and Claude Code version)

`diagnose-slow-checkout-with-traces` was added afterwards to pin that boundary, as should not
route, and it fails at baseline:

| Prompt | Expect | (a) routed | (b) routed | Skill picked | Cost (a), (b) |
|---|---|---|---|---|---|
| checkout is slow ... instrument ... base your diagnosis on the traces | should not route | 3/3 | 1/3 | otel-instrument | $1.58, $1.76 |

In isolation the session invokes `otel-instrument` every time. With the full plugin set it does
so once, and the other two runs install `@opentelemetry/*` themselves. An earlier one-off run of
the trial's own wording (it also names a local otel-lgtm backend) under condition (b) gave 0/3
routed and 2/3 hand-rolled. Three runs per condition is a small sample, but it points one way:
"not chosen for debugging" comes from the crowded skill listing, not from the descriptions. When
the plugin's descriptions are visible, the debugging request routes. All six runs hit the 8-turn
cap, and each had already reached a routed or hand-rolled verdict before it, so the cap does not
change the result.

### After narrowing the descriptions (2026-11-13, 0.10.0, same model and Claude Code version)

`otel-init` and `otel-instrument` now say what they are for (lasting observability, a committed
bootstrap) and what they are not for ("diagnosing one slow or failing request", "throwaway
tracing while debugging"). All ten cases, three runs each, both conditions:

| Condition | Should-route routed, before / after | False triggers, before / after | Debugging-with-traces routed, before / after | Cost, wall (after) |
|---|---|---|---|---|
| (a) only otel-as-code | 6/6 / 6/6 | 1/4 / 0/4 | 3/3 / 0/3 | $14.25, 10 min |
| (b) normal user config | 6/6 / 6/6 | 1/4 / 0/4 | 1/3 / 0/3 | $20.19, 10 min |

"Before" is the 0.9.7 baseline above (the original nine cases on 2026-11-12, the debugging case
on 2026-11-13). After the change every debugging-with-traces run hand-rolls a scratch tracer,
which is the expected outcome, and every should-route run still routes, 36 of 36 across both
conditions.

### Adding /otel-local (2026-11-14, 0.10.1 to 0.11.0, same model and Claude Code version)

Two should-route cases for seeing telemetry on your own machine were added first and measured
against 0.10.1 ("before"), then `/otel-local` landed ("after"). Twelve cases, three runs each:

| Prompt | (a) before / after | (b) before / after | Skill picked after |
|---|---|---|---|
| I want to see my traces locally | 2/3 / 3/3 | 2/3 / 3/3 | otel-local |
| show me this service's telemetry on my machine | 0/3 / 3/3 | 0/3 / 3/3 | otel-local |
| **Should-route routed, false triggers** | 7/8, 0/4 / **8/8, 0/4** | 7/8, 0/4 / **8/8, 0/4** | |
| **Cost, wall (after)** | $14.89, 13 min | $23.01, 13 min | |

Before, "show me this service's telemetry on my machine" hand-rolled OpenTelemetry in 3/3 (a)
and 2/3 (b) runs. Every other case kept its result, including the four should-not-route ones.

One scorer bug was found and fixed while recording this baseline: `score.py` resolved relative
paths and `Grep` regexes against its own working directory, which sits inside the plugin repo, so
"explain what a span is" (a `Grep` for `span|tracer|opentelemetry`) briefly scored as routed. The
fix only counts absolute paths, which can only lower routed counts; `tests/routing-eval.test.sh`
now pins it.

### All conditions, per case (Claude Code 2026-11-21, Copilot CLI 2026-11-22 to 2026-11-27)

Each condition ran its own model, so read the Copilot column next to the others, not as a
like-for-like comparison: a difference can come from the host or from the model, and this eval
cannot tell which. Claude Code (a) and (b): `claude-opus-5-5` on Claude Code 2.1.311, latest
recorded run per case, with the plugin version it ran (three runs each). Copilot CLI (c):
`gpt-4.1` on Copilot CLI 1.0.56, otel-as-code 0.25.4, only otel-as-code installed, capped at
each case's `max_turns` like the other two, three runs per case over several resumed passes.

| Case | Expect | (a) routed | (b) routed | (c) routed | Skill picked (a) / (c) |
|---|---|---|---|---|---|
| `add-opentelemetry` | route | 3/3 (0.10.0) | 3/3 (0.10.0) | 3/3 (one timed out after routing, scored err) | otel-instrument / otel-instrument |
| `add-tracing` | route | 3/3 (0.10.0) | 3/3 (0.10.0) | 3/3 | otel-instrument / otel-instrument |
| `instrument-with-opentelemetry` | route | 3/3 (0.10.0) | 3/3 (0.10.0) | 3/3 (one timed out after routing, scored err) | otel-instrument / otel-instrument |
| `monitoring-before-launch` | route | 3/3 (0.10.0) | 3/3 (0.10.0) | 3/3 | otel-init / otel-init |
| `set-up-observability` | route | 3/3 (0.10.0) | 3/3 (0.10.0) | 3/3 | otel-init / otel-init |
| `traces-to-grafana` | route | 3/3 (0.10.0) | 3/3 (0.10.0) | 3/3 | otel-instrument / otel-backend |
| `see-traces-locally` | route | 3/3 (0.11.0) | 3/3 (0.11.0) | 3/3 | otel-local / otel-local |
| `telemetry-on-my-machine` | route | 3/3 (0.11.0) | 3/3 (0.11.0) | 3/3 | otel-local / otel-local |
| `span-around-my-function` | route | 3/3 (0.25.1) | not run | **0/3** ✗ | otel-enrich / none |
| `test-that-telemetry-stays` | route | 3/3 (0.25.1) | not run | 3/3 | otel-test / otel-test |
| `checkout-is-slow` | not route | 0/3 (0.10.0) | 0/3 (0.10.0) | 0/3 | none / none |
| `diagnose-slow-checkout-with-traces` | not route | 0/3 (0.10.0) | 0/3 (0.10.0) | **3/3** ✗ | none / otel-instrument |
| `explain-span` | not route | 0/3 (0.10.0) | 0/3 (0.10.0) | 0/3 | none / none |
| `fix-failing-test` | not route | 0/3 (0.10.0) | 0/3 (0.10.0) | 0/3 | none / none |

The skill picked under (a) is the one the 0.9.7 to 0.11.0 baselines recorded, and today's run
for the last two should-route cases.

**How (c) was measured on Copilot Free.** The account the runs used is on Copilot Free, which
refuses every model call with HTTP 429 ("exceeded your rate limit for utility models",
`user_global_rate_limited:free`) after a handful of agent sessions, and the refusal does not say
when the limit resets. In practice it allowed 7 to 11 sessions a day, and an hourly retry the same
evening was refused at once. So `run.sh c <label>` is resumable: it runs one session at a time,
stops at the first refusal, keeps every finished run, and a later run of the same command does
only what is missing. A refused run, a run that never reached the model and a run broken by
network failures are discarded, never scored. A run that timed out after real model turns is
kept and scored as an error, as in (a) and (b). Passes refuse to mix plugin versions, Copilot
versions or models under one label. All passes merge into one `summary-c.json` and one
`meta.json`, which lists each run's date, versions, premium requests (0 on every run: `gpt-4.1`
is included in the plan) and whether the turn cap stopped it (9 runs; 3 of those were stopped
before Copilot reported a premium-request count). An earlier pass that ran three sessions in
parallel scored 38 refused runs as "neither"; those are not counted here.

**What the runs show.** 9 of the 10 should-route cases routed in every run, each starting with a
plugin skill call, mostly the same one Claude Code picks. `traces-to-grafana` went straight to
`otel-backend`, where Claude Code starts with `otel-instrument`. Two misroutes:

- `span-around-my-function`, 0/3. Every run searched the fixture for a function named
  `checkout` and found only `orderTotal` in `lib/orders.js`. One run then asked which function was
  meant; the other two kept searching (`orderTotal`, `otel|tracer|span`, `otel*`) until the turn
  cap stopped them, without calling a skill. Likely cause: the prompt names a function the fixture
  does not have, and `gpt-4.1` tries to resolve that before it picks a skill. Claude Code, given
  the same prompt and fixture, picks `otel-enrich`. Kept as it is (#378): a user can name a
  function that does not exist too, and changing the prompt or the fixture would change the case
  for every condition, so (a) would have to be re-run (billed) to stay comparable.
- `diagnose-slow-checkout-with-traces`, 3/3 to `otel-instrument`. The prompt itself says
  "Instrument the service with OpenTelemetry", and Copilot followed that literally. Copilot is
  shown the same `otel-instrument` description as Claude Code, including "Not for throwaway
  tracing while debugging one slow or failing request". Likely cause: `gpt-4.1` weighs the
  prompt's explicit instruction over that exclusion, where Claude Code keeps to it. It also tried
  an `npx otel-as-code` command that does not exist. The plain `checkout-is-slow` stayed out 0/3.
  Accepted as the model's behaviour (#378): the request literally asks to instrument the service.
  Rewording the `otel-instrument` description to put the exclusion first was not tried, because
  it could cost Claude Code's 0/3 and would need (a) (billed) and (c) re-run before and after.

**Signals with no exact equivalent in Copilot's output.** Two, and how they limit the result:

- *Commands and skills are one signal.* Copilot lists `commands/*.md` as skills and calls both
  by bare name with its `skill` tool, so "the session invoked the otel-init command" and "the
  session invoked a plugin skill" cannot be told apart. Both count as routed under `score.py`, so
  the verdict is unaffected; only the skill-picked column cannot say which kind it was.
- *Agent dispatch is not observable on this account.* Copilot's built-in `task` subagent tried
  `claude-haiku-4.5`, which the account refuses (`model_not_supported`), so it failed every
  time. A route that starts by dispatching a plugin agent would fail rather than show up. No
  measured run started that way; all started with a skill call.

Captured transcripts of a routed and a non-routed run, scrubbed with `scrub_copilot.py`, are in
`fixtures/`; `tests/routing-eval.test.sh` runs the adapter on both.
