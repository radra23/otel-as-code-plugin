#!/usr/bin/env bash
# scripts/py.sh
# Runs Python for the commands, chosen the way the hooks choose it (#367): every command that runs
# a plugin script, and the cache fingerprint, goes through here rather than calling `python3` by
# name. On Windows `python3` is often the Microsoft Store App Execution Alias stub, which is on
# PATH but exits 49 ("Python was not found"), so a bare `python3` failed the fingerprint and
# write_context.py while a working `python` was installed. The probe lives once, in
# hooks/otel-python.sh (each candidate is RUN, not just looked up); this file only reuses it.
#
#   bash "${CLAUDE_PLUGIN_ROOT}/scripts/py.sh" <the arguments you would give python3>
#
# Exits 127 with a one-line reason when no candidate runs.
. "$(dirname "${BASH_SOURCE[0]}")/../hooks/otel-python.sh"
if [ -z "$PY" ]; then
  echo "otel-as-code: no working Python 3 found (tried python3, then python, by running each; on Windows python3 is often the Microsoft Store stub). Install Python 3, or set OTEL_HOOK_PYTHON to its path." >&2
  exit 127
fi
py "$@"
