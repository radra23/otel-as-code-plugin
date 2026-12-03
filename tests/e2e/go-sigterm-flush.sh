#!/usr/bin/env bash
# tests/e2e/go-sigterm-flush.sh
# Proves #414 on a real Go server: with the generated tracing.go and the printed wiring
# (ShutdownOnSignal), a SIGTERM sent half a second after the last request still delivers that
# request's span and the request duration metric, although neither the span batch (5 s) nor the
# metric export (60 s) is due. Without ShutdownOnSignal the same stop loses them: a server blocks
# in ListenAndServe, and on SIGTERM Go ends the process without running main's deferred
# shutdown. The flush must not change how the process ends: still killed by the signal.
#
# The app is fixtures/go-greenfield (its main.go carries the printed wiring) with the golden
# tracing.go, go.mod and go.sum, exporting to a fresh OTLP/gRPC sink (otlp-grpc-sink.py) per case.
# Cases:
#   SIGTERM, Ctrl-C (SIGINT)             the last request's span and duration metric arrive
#   the ShutdownOnSignal line removed    the span is lost: the bug this fixes, so the check can tell
#   collector down                       the stop is bounded (the flush gives up after 5 s)
#   started with SIGINT ignored          Ctrl-C still does nothing; a later SIGTERM still flushes
# Needs Go 1.26+, python3 with venv, curl, and network for the Go proxy and PyPI. No Docker.
set -uo pipefail
cd "$(dirname "$0")"
HERE=$PWD
WORK=$(mktemp -d)
SINK_PID=""; APP_PID=""
cleanup() { [ -n "$SINK_PID" ] && kill -9 "$SINK_PID" 2>/dev/null; [ -n "$APP_PID" ] && kill -9 "$APP_PID" 2>/dev/null; rm -rf "$WORK"; }
trap cleanup EXIT
wait_exit() {   # wait_exit <pid> <seconds>: wait, killing it if it outlives the limit. Sets RC.
  local pid="$1" limit="$2" n=0
  while kill -0 "$pid" 2>/dev/null && [ "$n" -lt $((limit * 4)) ]; do sleep 0.25; n=$((n+1)); done
  if kill -0 "$pid" 2>/dev/null; then kill -9 "$pid" 2>/dev/null; wait "$pid" 2>/dev/null; RC=hung; else wait "$pid"; RC=$?; fi
}
free_port() { python3 -c 'import socket;s=socket.socket();s.bind(("127.0.0.1",0));print(s.getsockname()[1])'; }

mkdir -p "$WORK/app" "$WORK/bare"
cp ../../fixtures/go-greenfield/main.go ../snapshots/instrument/go/tracing.go ../snapshots/instrument/go/go.mod \
   ../snapshots/instrument/go/go.sum "$WORK/app/" || { echo "FAIL: could not seed the app" >&2; exit 1; }
grep -q "^	ShutdownOnSignal(shutdown, logsShutdown)$" "$WORK/app/main.go" \
  || { echo "FAIL: the fixture's main.go no longer carries the printed ShutdownOnSignal line" >&2; exit 1; }
# The same app without the line: the wiring as it was before #414.
cp "$WORK/app/"* "$WORK/bare/"
grep -v "ShutdownOnSignal(shutdown, logsShutdown)" "$WORK/app/main.go" > "$WORK/bare/main.go"
(cd "$WORK/app" && go build -o "$WORK/with" .) && (cd "$WORK/bare" && go build -o "$WORK/without" .) \
  || { echo "FAIL: go build" >&2; exit 1; }
echo "installing the sink's grpcio..."
python3 -m venv "$WORK/venv" && "$WORK/venv/bin/pip" install -q --disable-pip-version-check grpcio \
  || { echo "FAIL: pip install grpcio" >&2; exit 1; }

pass=0; fail=0
# run_case <name> <binary> <signal> <expect: arrives|lost> <expected exit> [endpoint: sink|down]
run_case() {
  local name="$1" bin="$2" sig="$3" expect="$4" want_rc="$5" endpoint="${6:-sink}"
  local sink_port app_port out="$WORK/out-$RANDOM" rc t0 took
  sink_port=$(free_port); app_port=$(free_port); mkdir -p "$out"
  if [ "$endpoint" = sink ]; then
    "$WORK/venv/bin/python" "$HERE/otlp-grpc-sink.py" "$out" "$sink_port" > "$out/sink.log" 2>&1 & SINK_PID=$!
    for _ in $(seq 1 50); do grep -q "sink on" "$out/sink.log" 2>/dev/null && break; sleep 0.1; done
  fi
  # A background job of a script starts with SIGINT ignored; a terminal's foreground process does
  # not. Start it the terminal's way (exec keeps the PID), so Ctrl-C means what it means there.
  PORT="$app_port" OTEL_EXPORTER_OTLP_ENDPOINT="http://127.0.0.1:$sink_port" OTEL_SERVICE_NAME="sigterm-test" \
    python3 -c 'import os, signal, sys; signal.signal(signal.SIGINT, signal.SIG_DFL); os.execv(sys.argv[1], sys.argv[1:])' \
    "$bin" > "$out/app.log" 2>&1 & APP_PID=$!
  for _ in $(seq 1 60); do curl -fsS "http://127.0.0.1:$app_port/health" >/dev/null 2>&1 && break; sleep 0.25; done
  rm -f "$out"/trace-*.bin "$out"/metrics-*.bin   # anything exported while starting does not count
  curl -fsS -o /dev/null "http://127.0.0.1:$app_port/search?q=sigterm"; local body=$?
  sleep 0.5
  t0=$(python3 -c 'import time; print(time.time())')
  kill -"$sig" "$APP_PID"
  wait_exit "$APP_PID" 30; rc=$RC; APP_PID=""
  took=$(python3 -c "import time,sys; print(round(time.time() - float(sys.argv[1]), 1))" "$t0")
  sleep 0.3
  [ -n "$SINK_PID" ] && { kill -9 "$SINK_PID" 2>/dev/null; wait "$SINK_PID" 2>/dev/null; SINK_PID=""; }
  local span=0 metric=0 ok=1 why=""
  grep -a -q "GET /search" "$out"/trace-*.bin 2>/dev/null && span=1
  grep -a -q "http.server.request.duration" "$out"/metrics-*.bin 2>/dev/null && metric=1
  [ "$body" -eq 0 ] || { ok=0; why="the request itself failed (curl $body)"; }
  case "$expect" in
    arrives) [ "$span" = 1 ] || { ok=0; why="${why:+$why; }the request's span never reached the sink"; }
             [ "$metric" = 1 ] || { ok=0; why="${why:+$why; }the request duration metric never reached the sink"; } ;;
    lost)    [ "$span" = 0 ] || { ok=0; why="${why:+$why; }the span arrived anyway, so this case cannot tell the fix from the bug"; } ;;
    bounded) python3 -c "import sys; sys.exit(0 if float(sys.argv[1]) < 8 else 1)" "$took" \
               || { ok=0; why="${why:+$why; }the stop took ${took}s with the collector down (expected under 8 s)"; } ;;
  esac
  [ "$rc" = "$want_rc" ] || { ok=0; why="${why:+$why; }exit status $rc, expected $want_rc"; }
  if [ "$ok" -eq 1 ]; then echo "PASS: $name (exit $rc, ${took}s)"; pass=$((pass+1))
  else echo "FAIL: $name: $why"; tail -5 "$out/app.log" | sed 's/^/    /'; fail=$((fail+1)); fi
}

# 143 and 130: killed by SIGTERM and SIGINT, as without the flush.
run_case "SIGTERM: the last request's span and duration metric arrive" "$WORK/with" TERM arrives 143
run_case "Ctrl-C (SIGINT): the same"                                    "$WORK/with" INT  arrives 130
run_case "without ShutdownOnSignal, SIGTERM loses the span (the bug #414 fixes)" "$WORK/without" TERM lost 143
run_case "collector down: the stop is bounded, and still by the signal" "$WORK/with" TERM bounded 143 down

# Started with SIGINT ignored (as a script's background job is), Ctrl-C must still do nothing: the
# flush must not turn an ignored signal into a stop. A SIGTERM afterwards still flushes.
ign_case() {
  local sink_port app_port out="$WORK/out-ignored" alive=0 rc
  sink_port=$(free_port); app_port=$(free_port); mkdir -p "$out"
  "$WORK/venv/bin/python" "$HERE/otlp-grpc-sink.py" "$out" "$sink_port" > "$out/sink.log" 2>&1 & SINK_PID=$!
  for _ in $(seq 1 50); do grep -q "sink on" "$out/sink.log" 2>/dev/null && break; sleep 0.1; done
  PORT="$app_port" OTEL_EXPORTER_OTLP_ENDPOINT="http://127.0.0.1:$sink_port" OTEL_SERVICE_NAME="sigterm-test" \
    python3 -c 'import os, signal, sys; signal.signal(signal.SIGINT, signal.SIG_IGN); os.execv(sys.argv[1], sys.argv[1:])' \
    "$WORK/with" > "$out/app.log" 2>&1 & APP_PID=$!
  for _ in $(seq 1 60); do curl -fsS "http://127.0.0.1:$app_port/health" >/dev/null 2>&1 && break; sleep 0.25; done
  rm -f "$out"/trace-*.bin
  curl -fsS -o /dev/null "http://127.0.0.1:$app_port/search?q=ignored"
  kill -INT "$APP_PID"; sleep 1.5
  kill -0 "$APP_PID" 2>/dev/null && alive=1
  kill -TERM "$APP_PID"; wait_exit "$APP_PID" 30; rc=$RC; APP_PID=""
  sleep 0.3; kill -9 "$SINK_PID" 2>/dev/null; wait "$SINK_PID" 2>/dev/null; SINK_PID=""
  if [ "$alive" = 1 ] && [ "$rc" = 143 ] && grep -a -q "GET /search" "$out"/trace-*.bin 2>/dev/null; then
    echo "PASS: started with SIGINT ignored, Ctrl-C still does nothing; a SIGTERM after it still flushes"; pass=$((pass+1))
  else
    echo "FAIL: SIGINT ignored at start: alive after Ctrl-C=$alive, exit after SIGTERM=$rc"; fail=$((fail+1))
  fi
}
ign_case

echo
echo "go-sigterm-flush: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
