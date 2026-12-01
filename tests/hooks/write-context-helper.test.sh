#!/usr/bin/env bash
# tests/hooks/write-context-helper.test.sh
# Locks #211: scripts/write_context.py takes over writing .claude/otel-context.json so a command
# never has to transcribe the scanner's ~10 KB JSON response by hand. Exercises the real script
# against constructed inputs -- both the success path and every refusal path -- rather than
# grepping prose, since the thing under test is actual script behavior.
set -uo pipefail
cd "$(dirname "$0")/../.."
pass=0; fail=0
check() { if eval "$2"; then echo "PASS: $1"; pass=$((pass+1)); else echo "FAIL: $1"; fail=$((fail+1)); fi; }

SCRIPT="scripts/write_context.py"
TMPD="$(mktemp -d)"
trap 'rm -rf "$TMPD"' EXIT

NOW="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
REAL_VERSION="$(python3 -c "import json; print(json.load(open('.claude-plugin/plugin.json'))['version'])")"

make_json() {
  # make_json <scannedAt> <pluginVersion> <businessAttrsJson> <servicesJson>
  python3 -c "
import json, sys
print(json.dumps({
    'schemaVersion': '1.0',
    'scannedAt': sys.argv[1],
    'pluginVersion': sys.argv[2],
    'businessAttrs': json.loads(sys.argv[3]),
    'services': json.loads(sys.argv[4]),
}))
" "$1" "$2" "$3" "$4"
}

check "script file exists and is referenced by /otel-init Step 4" \
  'test -f "$SCRIPT" && grep -qF "scripts/write_context.py" commands/otel-init.md'

check "every command that refreshes the cache cross-references write_context.py, not a bare write" \
  'for f in commands/otel-instrument.md commands/otel-evaluate.md commands/otel-backend.md \
            commands/otel-collector.md commands/otel-business-attrs.md commands/otel-remediate.md \
            commands/otel-uninstrument.md; do
     grep -qF "scripts/write_context.py" "$f" || exit 1
   done'

# --- success path ---
make_json "$NOW" "$REAL_VERSION" '["order.id"]' '[{"id":"svc1","name":"checkout-api"}]' > "$TMPD/good.json"
check "valid input with no existing cache writes successfully" \
  'python3 "$SCRIPT" --output "$TMPD/out1.json" --plugin-root "$(pwd)" < "$TMPD/good.json" \
     && test -f "$TMPD/out1.json"'

check "written file round-trips the same services" \
  'python3 -c "import json; d=json.load(open(\"$TMPD/out1.json\")); assert d[\"services\"][0][\"id\"]==\"svc1\""'

# --- schema shape ---
check "missing services key is refused, nothing written" \
  '! (echo "{\"schemaVersion\":\"1.0\"}" | python3 "$SCRIPT" --output "$TMPD/out2.json") \
     && test ! -f "$TMPD/out2.json"'

check "invalid JSON on stdin is refused, nothing written" \
  '! (echo "not json" | python3 "$SCRIPT" --output "$TMPD/out3.json") \
     && test ! -f "$TMPD/out3.json"'

# --- the scanner's merge note (#368) ---
# With priorContext the scanner replies with the JSON and then one line naming what it carried
# over; the note line is taken from the scanner's own Output section, so the two cannot drift.
NOTE_LINE="$(grep -o '`Merged prior cache:[^`]*' agents/repo-context-scanner.md | head -1 | tr -d '`')"
check "the scanner's Output section still asks for the merge-note line this script accepts" \
  '[ -n "$NOTE_LINE" ]'
{ cat "$TMPD/good.json"; echo; echo "$NOTE_LINE"; } > "$TMPD/with-note.txt"
check "a reply with the merge note after the JSON is written, and the note is printed, not stored" \
  'out=$(python3 "$SCRIPT" --output "$TMPD/out-note.json" --plugin-root "$(pwd)" < "$TMPD/with-note.txt") \
     && printf "%s" "$out" | grep -qF "NOTE: $NOTE_LINE" \
     && python3 -c "import json; d=json.load(open(\"$TMPD/out-note.json\")); assert d[\"services\"][0][\"id\"]==\"svc1\"" \
     && ! grep -q "Merged prior cache" "$TMPD/out-note.json"'
check "a second JSON object after the first is refused, nothing written" \
  '! ({ cat "$TMPD/good.json"; cat "$TMPD/good.json"; } | python3 "$SCRIPT" --output "$TMPD/out-two.json" 2>/dev/null) \
     && test ! -f "$TMPD/out-two.json"'
check "a fenced block after the JSON is refused, nothing written" \
  '! ({ cat "$TMPD/good.json"; printf "\`\`\`json\n{}\n\`\`\`\n"; } | python3 "$SCRIPT" --output "$TMPD/out-fence.json" 2>/dev/null) \
     && test ! -f "$TMPD/out-fence.json"'

# --- scannedAt / pluginVersion real-value checks (#177, #202) ---
MIDNIGHT="$(date -u +%Y-%m-%d)T00:00:00Z"
make_json "$MIDNIGHT" "$REAL_VERSION" '[]' '[]' > "$TMPD/bad_time.json"
check "a midnight-exactly scannedAt is refused as an invented timestamp" \
  '! (python3 "$SCRIPT" --output "$TMPD/out4.json" < "$TMPD/bad_time.json")'

make_json "$NOW" "0.0.0" '[]' '[]' > "$TMPD/stale_version.json"
check "pluginVersion mismatched against the real plugin.json is refused" \
  '! (python3 "$SCRIPT" --output "$TMPD/out5.json" --plugin-root "$(pwd)" < "$TMPD/stale_version.json")'

check "pluginVersion is not checked when --plugin-root is omitted" \
  'python3 "$SCRIPT" --output "$TMPD/out6.json" < "$TMPD/stale_version.json"'

# --- cache ownership contract: user-owned fields must never be silently emptied (#211) ---
make_json "$NOW" "$REAL_VERSION" '["order.id"]' '[{"id":"svc1","name":"checkout-api"}]' > "$TMPD/existing_attrs.json"
make_json "$NOW" "$REAL_VERSION" '[]' '[{"id":"svc1","name":"checkout-api"}]' > "$TMPD/empty_attrs.json"
make_json "$NOW" "$REAL_VERSION" '["order.id"]' '[{"id":"svc1","name":"checkout-api"}]' > "$TMPD/carried_attrs.json"

check "a refresh that would empty top-level businessAttrs is refused" \
  '! (python3 "$SCRIPT" --output "$TMPD/out7.json" --existing "$TMPD/existing_attrs.json" \
       --plugin-root "$(pwd)" < "$TMPD/empty_attrs.json") \
     && test ! -f "$TMPD/out7.json"'

check "the same refresh succeeds once businessAttrs is carried over (merge, not replace)" \
  'python3 "$SCRIPT" --output "$TMPD/out8.json" --existing "$TMPD/existing_attrs.json" \
     --plugin-root "$(pwd)" < "$TMPD/carried_attrs.json"'

# Rule 4: business attributes need "confirmed": true on every write, first scan included. The
# commands write the cache through this script, which hooks/write-guard.sh never sees.
make_json "$NOW" "$REAL_VERSION" '[{"name":"order.value","kind":"histogram","confirmed":true}]' '[{"id":"svc1","name":"checkout-api"}]' > "$TMPD/confirmed_attr.json"
make_json "$NOW" "$REAL_VERSION" '[{"name":"order.value","kind":"histogram","confirmed":true},{"name":"cart.size","kind":"gauge"}]' '[{"id":"svc1","name":"checkout-api"}]' > "$TMPD/unconfirmed_attr.json"
make_json "$NOW" "$REAL_VERSION" '[{"name":"cart.size","kind":"gauge","confirmed":"yes"}]' '[{"id":"svc1","name":"checkout-api"}]' > "$TMPD/truthy_attr.json"

check "a confirmed business attribute is written" \
  'python3 "$SCRIPT" --output "$TMPD/out_conf.json" --plugin-root "$(pwd)" < "$TMPD/confirmed_attr.json" >/dev/null \
     && test -f "$TMPD/out_conf.json"'
check "an unconfirmed business attribute is refused on a first write, and nothing is written" \
  '! (python3 "$SCRIPT" --output "$TMPD/out_unconf.json" --plugin-root "$(pwd)" < "$TMPD/unconfirmed_attr.json") 2>/dev/null \
     && test ! -f "$TMPD/out_unconf.json"'
check "the refusal names the unconfirmed attribute" \
  '{ python3 "$SCRIPT" --output "$TMPD/out_unconf2.json" --plugin-root "$(pwd)" < "$TMPD/unconfirmed_attr.json" 2>&1 || true; } | grep -q "cart.size"'
check "only a literal true counts as confirmed (\"yes\" is refused)" \
  '! (python3 "$SCRIPT" --output "$TMPD/out_truthy.json" --plugin-root "$(pwd)" < "$TMPD/truthy_attr.json") 2>/dev/null \
     && test ! -f "$TMPD/out_truthy.json"'

python3 -c "
import json
d = json.load(open('$TMPD/existing_attrs.json'))
d['services'][0]['scopeOverride'] = 'out'
json.dump(d, open('$TMPD/existing_scope.json', 'w'))
"
check "a refresh that would drop a service's scopeOverride (#207) is refused" \
  '! (python3 "$SCRIPT" --output "$TMPD/out9.json" --existing "$TMPD/existing_scope.json" \
       --plugin-root "$(pwd)" < "$TMPD/existing_attrs.json")'

# --- #164: services going from non-empty to empty ---
make_json "$NOW" "$REAL_VERSION" '["order.id"]' '[]' > "$TMPD/empty_services.json"

check "services going from non-empty to empty is refused by default (#164)" \
  '! (python3 "$SCRIPT" --output "$TMPD/out10.json" --existing "$TMPD/existing_attrs.json" \
       --plugin-root "$(pwd)" < "$TMPD/empty_services.json") \
     && test ! -f "$TMPD/out10.json"'

check "--allow-empty-services overrides the #164 refusal" \
  'python3 "$SCRIPT" --output "$TMPD/out11.json" --existing "$TMPD/existing_attrs.json" \
     --plugin-root "$(pwd)" --allow-empty-services < "$TMPD/empty_services.json"'

# --- critique follow-up: refuse-not-crash on I/O failures (never a traceback instead of REFUSED) ---
check "a bad --output path (nonexistent parent dir) is refused cleanly, not a traceback" \
  'OUT=$(python3 "$SCRIPT" --output "$TMPD/no/such/dir/out.json" < "$TMPD/good.json" 2>&1); \
   rc=$?; [ "$rc" -ne 0 ] && echo "$OUT" | grep -qF "REFUSED:" && ! echo "$OUT" | grep -qF "Traceback"'

mkdir -p "$TMPD/badplugin/.claude-plugin"
echo "{not valid json" > "$TMPD/badplugin/.claude-plugin/plugin.json"
check "a malformed plugin.json is refused cleanly, not a traceback" \
  'OUT=$(python3 "$SCRIPT" --output "$TMPD/out_badplugin.json" --plugin-root "$TMPD/badplugin" \
       < "$TMPD/good.json" 2>&1); rc=$?; \
   [ "$rc" -ne 0 ] && echo "$OUT" | grep -qF "REFUSED:" && ! echo "$OUT" | grep -qF "Traceback" \
   && test ! -f "$TMPD/out_badplugin.json"'

# --- cache ownership contract: conflicts[] resolution and user-added services must survive a refresh ---
python3 -c "
import json
json.dump({
    'schemaVersion': '1.0', 'scannedAt': '$NOW', 'pluginVersion': '$REAL_VERSION',
    'services': [
        {'id': 'svc1', 'name': 'checkout-api'},
        {'id': 'manual-svc', 'name': 'manual-service', 'nameSource': 'user-added'},
    ],
    'conflicts': [
        {'serviceId': 'svc1', 'attribute': 'service.name', 'sources': [],
         'resolvedValue': 'checkout-api', 'resolvedSource': 'user', 'resolvedAt': '$NOW'}
    ],
}, open('$TMPD/existing_full.json', 'w'))
"

python3 -c "
import json
d = json.load(open('$TMPD/existing_full.json'))
d['services'] = [s for s in d['services'] if s['id'] != 'manual-svc']
json.dump(d, open('$TMPD/drop_user_added.json', 'w'))
"
check "a refresh that drops a user-added service is refused" \
  '! (python3 "$SCRIPT" --output "$TMPD/out12.json" --existing "$TMPD/existing_full.json" \
       --plugin-root "$(pwd)" < "$TMPD/drop_user_added.json") \
     && test ! -f "$TMPD/out12.json"'

check "the same refresh succeeds once the user-added service is carried over" \
  'python3 "$SCRIPT" --output "$TMPD/out13.json" --existing "$TMPD/existing_full.json" \
     --plugin-root "$(pwd)" < "$TMPD/existing_full.json"'

python3 -c "
import json
d = json.load(open('$TMPD/existing_full.json'))
d['conflicts'][0]['resolvedValue'] = None
d['conflicts'][0]['resolvedSource'] = None
d['conflicts'][0]['resolvedAt'] = None
json.dump(d, open('$TMPD/reset_conflict.json', 'w'))
"
check "a refresh that resets a resolved conflict's resolvedValue is refused" \
  '! (python3 "$SCRIPT" --output "$TMPD/out14.json" --existing "$TMPD/existing_full.json" \
       --plugin-root "$(pwd)" < "$TMPD/reset_conflict.json") \
     && test ! -f "$TMPD/out14.json"'

python3 -c "
import json
d = json.load(open('$TMPD/existing_full.json'))
d['conflicts'] = []
json.dump(d, open('$TMPD/drop_conflict.json', 'w'))
"
check "a refresh that drops a resolved conflict entry entirely is refused" \
  '! (python3 "$SCRIPT" --output "$TMPD/out15.json" --existing "$TMPD/existing_full.json" \
       --plugin-root "$(pwd)" < "$TMPD/drop_conflict.json") \
     && test ! -f "$TMPD/out15.json"'

check "an UNRESOLVED conflict (resolvedValue already null) may be dropped without refusal" \
  'python3 -c "
import json
d = json.load(open(\"$TMPD/existing_full.json\"))
d[\"conflicts\"][0][\"resolvedValue\"] = None
d[\"conflicts\"][0][\"resolvedSource\"] = None
d[\"conflicts\"][0][\"resolvedAt\"] = None
json.dump(d, open(\"$TMPD/existing_unresolved.json\", \"w\"))
d[\"conflicts\"] = []
print(json.dumps(d))
" | python3 "$SCRIPT" --output "$TMPD/out16.json" --existing "$TMPD/existing_unresolved.json" --plugin-root "$(pwd)"'

# --- #250: bad input of the wrong shape gets the one-line reason, never a traceback ---
# refused_cleanly <name> <stdin file> [extra args...]: exit non-zero, a REFUSED: line, no
# Traceback, and nothing written.
refused_cleanly() {
  local name="$1" input="$2"; shift 2
  local out="$TMPD/out_shape_$RANDOM.json" msg rc
  msg=$(python3 "$SCRIPT" --output "$out" "$@" < "$input" 2>&1); rc=$?
  check "$name" '[ "$rc" -ne 0 ] && echo "$msg" | grep -qF "REFUSED:" \
     && ! echo "$msg" | grep -qF "Traceback" && test ! -e "$out"'
}
echo '[]' > "$TMPD/stdin_list.json"
echo '"a string"' > "$TMPD/stdin_str.json"
make_json "$NOW" "$REAL_VERSION" '[]' '[1]' > "$TMPD/stdin_svc_int.json"
python3 -c "
import json
json.dump({'schemaVersion': '1.0', 'scannedAt': 123, 'services': []}, open('$TMPD/stdin_time_int.json', 'w'))
json.dump({'schemaVersion': '1.0', 'scannedAt': '$NOW', 'services': [], 'conflicts': [1]},
          open('$TMPD/stdin_conflict_int.json', 'w'))
"
refused_cleanly "a JSON array on stdin is refused with one line (#250)" "$TMPD/stdin_list.json"
refused_cleanly "a JSON string on stdin is refused with one line" "$TMPD/stdin_str.json"
refused_cleanly "a services entry that is not an object is refused" "$TMPD/stdin_svc_int.json"
refused_cleanly "a non-string scannedAt is refused" "$TMPD/stdin_time_int.json"
refused_cleanly "a conflicts entry that is not an object is refused" "$TMPD/stdin_conflict_int.json"

mkdir -p "$TMPD/existing_is_dir"
echo '[]' > "$TMPD/existing_list.json"
echo '{"services": [1]}' > "$TMPD/existing_svc_int.json"
echo '{"services": "x"}' > "$TMPD/existing_svc_str.json"
echo '{"services": [{"id": "a"}], "conflicts": [1]}' > "$TMPD/existing_conflict_int.json"
refused_cleanly "--existing naming a directory is refused with one line (#250)" "$TMPD/good.json" \
  --existing "$TMPD/existing_is_dir"
refused_cleanly "--existing holding a JSON array is refused" "$TMPD/good.json" --existing "$TMPD/existing_list.json"
refused_cleanly "--existing with a non-object services entry is refused" "$TMPD/good.json" \
  --existing "$TMPD/existing_svc_int.json"
refused_cleanly "--existing with services that is not a list is refused" "$TMPD/good.json" \
  --existing "$TMPD/existing_svc_str.json"
refused_cleanly "--existing with a non-object conflicts entry is refused" "$TMPD/good.json" \
  --existing "$TMPD/existing_conflict_int.json" --allow-empty-services

# --- #250: the write is atomic, so an interrupted write leaves the old cache whole ---
# Run the real script in-process, with json.dump cut off halfway by a KeyboardInterrupt, the
# way a Ctrl-C or a killed session lands mid-write. The old cache must be byte-for-byte intact,
# and no temp file may be left beside it.
mkdir -p "$TMPD/atomic"
cp "$TMPD/good.json" "$TMPD/atomic/otel-context.json"
cp "$TMPD/atomic/otel-context.json" "$TMPD/atomic_before.json"
cat > "$TMPD/interrupt.py" <<'INTERRUPT'
import json, runpy, sys
script, output = sys.argv[1], sys.argv[2]
def cut_off(obj, f, **kw):
    f.write(json.dumps(obj, **kw)[:40])
    f.flush()
    raise KeyboardInterrupt
json.dump = cut_off
sys.argv = [script, "--output", output]
try:
    runpy.run_path(script, run_name="__main__")
except KeyboardInterrupt:
    print("INTERRUPTED")
INTERRUPT
INTERRUPTED=$(python3 "$TMPD/interrupt.py" "$SCRIPT" "$TMPD/atomic/otel-context.json" \
  < "$TMPD/confirmed_attr.json" 2>&1)
check "the interrupt test really cut the write off mid-way (guards the test itself)" \
  '[ "$INTERRUPTED" = "INTERRUPTED" ]'
check "an interrupted write leaves the existing cache intact (#250)" \
  'cmp -s "$TMPD/atomic/otel-context.json" "$TMPD/atomic_before.json"'
check "an interrupted write leaves no temp file behind" \
  '[ "$(ls -A "$TMPD/atomic")" = "otel-context.json" ]'
check "a normal write over an existing cache replaces it" \
  'python3 "$SCRIPT" --output "$TMPD/atomic/otel-context.json" < "$TMPD/confirmed_attr.json" >/dev/null \
     && grep -qF "order.value" "$TMPD/atomic/otel-context.json" \
     && [ "$(ls -A "$TMPD/atomic")" = "otel-context.json" ]'
chmod 644 "$TMPD/atomic/otel-context.json"
check "a replaced cache keeps the old file's permissions, not a temp file's 0600" \
  'python3 "$SCRIPT" --output "$TMPD/atomic/otel-context.json" < "$TMPD/confirmed_attr.json" >/dev/null \
     && [ "$(python3 -c "import os,stat,sys; print(oct(stat.S_IMODE(os.stat(sys.argv[1]).st_mode)))" "$TMPD/atomic/otel-context.json")" = "0o644" ]'

# --- #376: a cache git does not ignore is added to .git/info/exclude, never to .gitignore ---
G="$TMPD/repo376"
git init -q "$G" && mkdir -p "$G/.claude"
gitq() { git -C "$G" -c user.email=t@t -c user.name=t "$@"; }
OUT376=$(python3 "$SCRIPT" --output "$G/.claude/otel-context.json" < "$TMPD/good.json" 2>&1)
check "an unignored cache gets /.claude/otel-context.json in .git/info/exclude, and says so (#376)" \
  'grep -qxF "/.claude/otel-context.json" "$G/.git/info/exclude" \
     && echo "$OUT376" | grep -qF "added to .git/info/exclude"'
check "after the write, git status shows no untracked cache (#376)" \
  '[ -z "$(gitq status --porcelain --untracked-files=all)" ]'
check "the tracked .gitignore is never created or edited by the write (#376)" \
  '! test -e "$G/.gitignore"'
OUT376b=$(python3 "$SCRIPT" --output "$G/.claude/otel-context.json" < "$TMPD/good.json" 2>&1)
check "a second write adds no duplicate rule and prints no note (#376)" \
  '[ "$(grep -cxF "/.claude/otel-context.json" "$G/.git/info/exclude")" = 1 ] \
     && ! echo "$OUT376b" | grep -qE "^(NOTE|WARN): .*exclude"'

G2="$TMPD/repo376-ignored"
git init -q "$G2" && mkdir -p "$G2/.claude" && printf '.claude/otel-context.json\n' > "$G2/.gitignore"
cp "$G2/.git/info/exclude" "$TMPD/exclude-before" 2>/dev/null || : > "$TMPD/exclude-before"
OUT376c=$(python3 "$SCRIPT" --output "$G2/.claude/otel-context.json" < "$TMPD/good.json" 2>&1)
check "a cache .gitignore already covers is left alone: exclude unchanged, no note (#376)" \
  'cmp -s "$G2/.git/info/exclude" "$TMPD/exclude-before" && ! echo "$OUT376c" | grep -qF "exclude"'

G3="$TMPD/repo376-tracked"
git init -q "$G3" && mkdir -p "$G3/.claude" && echo '{}' > "$G3/.claude/otel-context.json"
git -C "$G3" add .claude/otel-context.json
OUT376d=$(python3 "$SCRIPT" --output "$G3/.claude/otel-context.json" < "$TMPD/good.json" 2>&1); rc376d=$?
check "a TRACKED cache is still written, with a warning that no ignore rule applies (#376)" \
  '[ $rc376d -eq 0 ] && echo "$OUT376d" | grep -qF "is tracked by git" \
     && ! grep -qF "otel-context.json" "$G3/.git/info/exclude"'

gitq commit -q --allow-empty -m init
gitq worktree add -q "$TMPD/wt376" 2>/dev/null
mkdir -p "$TMPD/wt376/.claude"
python3 "$SCRIPT" --output "$TMPD/wt376/.claude/otel-context.json" < "$TMPD/good.json" >/dev/null 2>&1
check "in a linked worktree the rule lands in the exclude git reads there (#376)" \
  '[ -z "$(git -C "$TMPD/wt376" status --porcelain --untracked-files=all)" ]'

# --- #377: the scanner writes its reply to a file; the command never hands it back or retypes it ---
# Field replies ran to 53-69 KB, past what a subagent hands back. Build one that size, write it with
# the heredoc the scanner's Output section prescribes (delimiter read from the doc), then --input.
G4="$TMPD/repo377"; git init -q "$G4"; mkdir -p "$G4/.claude"
DELIM=$(grep -oE "<<'[A-Z_]+'" agents/repo-context-scanner.md | head -1 | tr -d "<'")
python3 - "$NOW" "$REAL_VERSION" > "$TMPD/big377.json" <<'PY'
import json, sys
svcs = [{"id": f"svc{i}", "name": f"service-{i}", "rootDir": f"services/s{i}", "language": "python",
         "existingOtel": {"traces": False, "metrics": False, "logs": False, "bootstrapFiles": []},
         "derived": {"notes": ["x" * 300 for _ in range(3)]}} for i in range(60)]
print(json.dumps({"schemaVersion": "2", "scannedAt": sys.argv[1], "pluginVersion": sys.argv[2],
                  "businessAttrs": [], "services": svcs}, indent=2))
PY
{ printf "cat > .claude/otel-scan.json <<'%s'\n" "$DELIM"; cat "$TMPD/big377.json";
  echo "Merged prior cache: kept 0 confirmed business attributes."; echo "$DELIM"; } > "$TMPD/scanner377.sh"
(cd "$G4" && bash "$TMPD/scanner377.sh")
check "the scanner doc's heredoc delimiter is present and the 70 KB reply lands intact (#377)" \
  '[ -n "$DELIM" ] && [ "$(wc -c < "$G4/.claude/otel-scan.json")" -gt 60000 ] \
     && python3 -c "import json,sys; json.JSONDecoder().raw_decode(open(sys.argv[1]).read())" "$G4/.claude/otel-scan.json"'
OUT377=$(cd "$G4" && python3 "$OLDPWD/$SCRIPT" --input .claude/otel-scan.json --output .claude/otel-context.json \
  --existing .claude/otel-context.json --plugin-root "$OLDPWD" 2>&1); rc377=$?
check "--input writes the cache from the file, with all 60 services (#377)" \
  '[ $rc377 -eq 0 ] && python3 -c "import json,sys; assert len(json.load(open(sys.argv[1]))[\"services\"])==60" "$G4/.claude/otel-context.json"'
check "--input prints the merge line from the file as a NOTE (#377, #368)" \
  'echo "$OUT377" | grep -qF "NOTE: Merged prior cache: kept 0 confirmed business attributes."'
check "--input deletes the scan file after a successful write (#377)" '[ ! -e "$G4/.claude/otel-scan.json" ]'
check "neither the scan file nor the cache shows in git status (#377, #376)" \
  '[ -z "$(git -C "$G4" status --porcelain --untracked-files=all)" ]'

echo '{"schemaVersion":"1.0"}' > "$G4/.claude/otel-scan.json"
OUT377b=$(python3 "$SCRIPT" --input "$G4/.claude/otel-scan.json" --output "$G4/.claude/otel-context.json" 2>&1); rc377b=$?
check "a refused --input leaves the scan file in place and keeps the old cache (#377)" \
  '[ $rc377b -ne 0 ] && [ -e "$G4/.claude/otel-scan.json" ] \
     && python3 -c "import json,sys; assert len(json.load(open(sys.argv[1]))[\"services\"])==60" "$G4/.claude/otel-context.json"'
check "a refused scan file is still kept out of git status (#377)" \
  '[ -z "$(git -C "$G4" status --porcelain --untracked-files=all)" ]'
check "a missing --input file is refused with a one-line reason, nothing written (#377)" \
  '! python3 "$SCRIPT" --input "$TMPD/nope.json" --output "$TMPD/out377.json" 2>"$TMPD/err377" \
     && test ! -f "$TMPD/out377.json" && [ "$(wc -l < "$TMPD/err377")" -le 1 ] && ! grep -q Traceback "$TMPD/err377"'
check "stdin still works without --input (#377)" \
  'python3 "$SCRIPT" --output "$TMPD/out377s.json" < "$TMPD/good.json" >/dev/null && test -f "$TMPD/out377s.json"'

flat() { tr '\n' ' ' < "$1" | tr -s ' '; }
check "/otel-init Step 4 runs write_context.py with --input .claude/otel-scan.json and no heredoc (#377)" \
  'awk "/^## Step 4/,/^## Step 5/" commands/otel-init.md | grep -qF -- "--input .claude/otel-scan.json" \
     && ! grep -qF "<the scanner'"'"'s raw JSON response, verbatim>" commands/otel-init.md'
check "/otel-init Step 2 passes outputPath .claude/otel-scan.json (#377)" \
  'awk "/^## Step 2/,/^## Step 3/" commands/otel-init.md | grep -qF "\`outputPath\`: \`.claude/otel-scan.json\`"'
check "every other command that dispatches the scanner passes outputPath (#377)" \
  'for f in $(grep -l "repo-context-scanner" commands/*.md); do [ "$f" = commands/otel-init.md ] && continue
     grep -qF "outputPath" "$f" || { echo "  missing in $f"; exit 1; }; done'
check "the scanner writes only outputPath, returns a Wrote line, and keeps the inline reply without it (#377)" \
  'flat agents/repo-context-scanner.md | grep -qF "You write no file but one: \`outputPath\`" \
     && flat agents/repo-context-scanner.md | grep -qF "Then return only \`Wrote <outputPath>\`" \
     && flat agents/repo-context-scanner.md | grep -qF "**Without \`outputPath\`,** return ONLY the following JSON object"'
check "/otel-init ignores the scan file with the cache (#377)" \
  'grep -qF "append the three specific paths if absent: \`.claude/otel-context.json\`, \`.claude/otel-scan.json\`" <(flat commands/otel-init.md)'
check "an empty scan, which never reaches write_context.py, removes the scan file too (#377)" \
  'flat commands/otel-init.md | grep -qF "Delete the scanner'"'"'s reply file too (\`rm -f .claude/otel-scan.json\`, #377)"'
check "/otel-evaluate --no-cache-write reads and removes the scan file (#377)" \
  'flat commands/otel-evaluate.md | grep -qF "delete the file (\`rm -f .claude/otel-scan.json\`)"'

# --- --help renders the numbered-list docstring readably (not collapsed run-on prose) ---
check "--help preserves the docstring's numbered-list line breaks" \
  'python3 "$SCRIPT" --help | grep -qF "2. services going from non-empty to empty"'

echo
echo "write-context-helper: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
