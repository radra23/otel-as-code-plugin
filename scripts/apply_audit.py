#!/usr/bin/env python3
"""Apply brownfield-auditor's write-back block to the context cache (#373).

usage: apply_audit.py --cache .claude/otel-context.json --now <date -u output> --out <file> < block

/otel-evaluate Step 5 used to read each finding's status out of the report's prose and edit the
cache by judgement. Across 9 field audits that dropped notes the auditor promoted to findings
(labelled `confirmed`), splits (one cached entry becoming six), category moves (a CV re-filed as
CF), refuted or corrected notes, and a PI entry sitting in conformanceIssues. The auditor now ends
its report with an `otel-writeback` block, one entry per finding that touches the cache, and this
script applies it with fixed rules keyed on the TARGET field, never on the finding's category.

stdin is the block's JSON array, or the whole report (the last ```otel-writeback fence is used).
Each entry:
  id        the finding's stable ID                      service  the service's `id`
  status    new | confirmed | corrected | refuted
  target    conformanceIssues | highCardinalityAttributes | notes | none
  match     the cached entry it is about: {"file", "violation"[, "line"]} for conformanceIssues,
            the attribute key or the note's exact text otherwise
  value     the new entry, same shape ({"file", "line", "violation", "severity"} for
            conformanceIssues; auditor severities map to the cache's: CRITICAL/HIGH -> error,
            MEDIUM/MINOR -> warning)
  replaces  [{"target", "match"}, ...]: cached entries this finding supersedes, removed when it
            is applied (a note promoted to a finding; one entry split into several, where every
            part names the same old entry and the first one to apply removes it)
  reason    for refuted: why, e.g. "recategorised:CF" for a finding moved to another category

Rules:
  conformanceIssues        new: append with "source": "auditor" (deduplicated by file and
                           violation); corrected: update the match in place; refuted: keep it,
                           with "refuted": true, "refutedAt" and "reason" (#226: retained history)
  highCardinalityAttributes new: add the key; corrected: rename it; refuted: remove it
  notes                    new: append; corrected: replace the text; refuted: remove it
  none, or confirmed       nothing (a promoted note is `new`, never `confirmed`)
An entry whose match, or any of whose replaces, finds nothing in the cache is skipped as a whole,
with a WARN: a write-back never guesses which entry was meant. Every service an entry changes gets
`derived.derivedAt` set to --now.

Prints one line per entry (APPLIED / SKIP / WARN) and a summary. When something changed, writes
the updated cache to --out, for `write_context.py --input <out> --existing <cache> --edit`; when
nothing changed, writes nothing. Exit 0 in both cases. Exit 1, nothing written, when the block is
missing or malformed, or the cache cannot be read.
"""
import argparse
import copy
import json
import re
import sys

STATUSES = ("new", "confirmed", "corrected", "refuted")
TARGETS = ("conformanceIssues", "highCardinalityAttributes", "notes", "none")
SEVERITY = {"critical": "error", "high": "error", "medium": "warning", "minor": "warning",
            "error": "error", "warning": "warning"}


def fail(msg):
    print(f"REFUSED: {msg} -- nothing written.", file=sys.stderr)
    sys.exit(1)


def read_block(text):
    fences = re.findall(r"```otel-writeback[ \t]*\n(.*?)\n```", text, re.S)
    body = fences[-1] if fences else text
    try:
        block = json.loads(body)
    except ValueError as e:
        fail(f"the write-back block is not valid JSON ({e})")
    if not isinstance(block, list):
        fail("the write-back block is not a JSON array")
    for i, e in enumerate(block):
        where = f"entry {i}" + (f" ({e.get('id')})" if isinstance(e, dict) and e.get("id") else "")
        if not isinstance(e, dict):
            fail(f"{where} is not an object")
        for key in ("id", "service", "status", "target"):
            if not isinstance(e.get(key), str) or not e[key]:
                fail(f"{where} has no '{key}'")
        if e["status"] not in STATUSES:
            fail(f"{where}: status {e['status']!r} is not one of {', '.join(STATUSES)}")
        if e["target"] not in TARGETS:
            fail(f"{where}: target {e['target']!r} is not one of {', '.join(TARGETS)}")
        if e["target"] != "none":
            if e["status"] in ("new", "corrected") and "value" not in e:
                fail(f"{where}: a {e['status']} entry needs 'value'")
            if e["status"] in ("corrected", "refuted") and "match" not in e:
                fail(f"{where}: a {e['status']} entry needs 'match'")
        reps = e.get("replaces", [])
        if not isinstance(reps, list) or not all(
                isinstance(r, dict) and r.get("target") in TARGETS[:3] and "match" in r for r in reps):
            fail(f"{where}: 'replaces' must be a list of {{\"target\", \"match\"}} objects")
    return block


def find(derived, target, match):
    """Indexes of the cached entries `match` names in derived[target] (empty when none)."""
    items = derived.get(target) or []
    if target == "conformanceIssues":
        if not isinstance(match, dict) or "file" not in match or "violation" not in match:
            return []
        return [i for i, c in enumerate(items) if isinstance(c, dict)
                and c.get("file") == match["file"] and c.get("violation") == match["violation"]
                and ("line" not in match or c.get("line") == match["line"])]
    return [i for i, c in enumerate(items) if c == match]


def ci_value(value):
    if not isinstance(value, dict) or not {"file", "violation"} <= set(value):
        return None
    out = {k: value[k] for k in ("file", "line", "violation", "severity") if k in value}
    sev = str(out.get("severity", "warning")).lower()
    out["severity"] = SEVERITY.get(sev, "warning")
    return out


def apply(cache, block, now):
    services = {s.get("id"): s for s in cache.get("services", []) if isinstance(s, dict)}
    touched, applied = set(), 0
    removed = set()  # (service, target, match) a replaces already took out in this run
    for e in block:
        tag = f"{e['service']}:{e['id']} ({e['status']}, {e['target']})"
        if e["status"] == "confirmed" or e["target"] == "none":
            if e.get("replaces"):
                print(f"WARN: {tag} has 'replaces' but changes nothing; a finding promoted from a "
                      f"note is 'new' -- replaces ignored")
            else:
                print(f"SKIP: {tag} -- nothing to write")
            continue
        svc = services.get(e["service"])
        if svc is None:
            print(f"WARN: {tag} -- no service '{e['service']}' in the cache; skipped")
            continue
        derived = copy.deepcopy(svc.get("derived") or {})
        for key in ("conformanceIssues", "highCardinalityAttributes", "notes"):
            derived.setdefault(key, [])
        target, status = e["target"], e["status"]

        hits = find(derived, target, e["match"]) if status in ("corrected", "refuted") else []
        if status in ("corrected", "refuted") and not hits:
            print(f"WARN: {tag} -- its match is not in the cache: {json.dumps(e['match'])}; skipped")
            continue
        if target == "conformanceIssues" and status == "new" and ci_value(e["value"]) is None:
            print(f"WARN: {tag} -- value needs 'file' and 'violation'; skipped")
            continue
        if target != "conformanceIssues" and status in ("new", "corrected") \
                and not isinstance(e.get("value"), str):
            print(f"WARN: {tag} -- value must be a string for {target}; skipped")
            continue
        rep_hits, missing = [], None
        for r in e.get("replaces", []):
            key = (e["service"], r["target"], json.dumps(r["match"], sort_keys=True))
            idx = find(derived, r["target"], r["match"])
            if not idx and key not in removed:  # a split: every part names the same old entry
                missing = r
                break
            if idx:
                rep_hits.append((r["target"], idx))
                removed.add(key)
        if missing is not None:
            print(f"WARN: {tag} -- a 'replaces' entry is not in the cache: {json.dumps(missing)}; "
                  f"skipped")
            continue
        for rtarget, idx in rep_hits:  # removed first, so the indexes below are the current ones
            derived[rtarget] = [x for i, x in enumerate(derived[rtarget]) if i not in idx]
        if status in ("corrected", "refuted"):
            hits = find(derived, target, e["match"])
            if not hits:
                print(f"WARN: {tag} -- its 'replaces' removed its own match; skipped")
                continue

        if target == "conformanceIssues":
            if status == "new":
                v = ci_value(e["value"])
                v["source"] = "auditor"
                if not find(derived, target, {"file": v["file"], "violation": v["violation"]}):
                    derived[target].append(v)
            elif status == "corrected":
                v = ci_value({**derived[target][hits[0]], **(e["value"] or {})})
                for i in hits:
                    derived[target][i].update(v)
            else:
                for i in hits:
                    derived[target][i]["refuted"] = True
                    derived[target][i]["refutedAt"] = now
                    if e.get("reason"):
                        derived[target][i]["reason"] = e["reason"]
        else:
            value = e.get("value")
            items = derived[target]
            if status == "new":
                if value not in items:
                    items.append(value)
            elif status == "corrected":
                items[hits[0]] = value
                derived[target] = [x for i, x in enumerate(items) if i not in hits[1:]]
            else:
                derived[target] = [x for i, x in enumerate(items) if i not in hits]

        derived["derivedAt"] = now
        svc["derived"] = derived
        touched.add(e["service"])
        applied += 1
        print(f"APPLIED: {tag}" + (f", replacing {len(rep_hits)} cached entr"
                                   f"{'y' if len(rep_hits) == 1 else 'ies'}" if rep_hits else ""))
    return applied, touched


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--cache", required=True, help="the context cache to apply the block to")
    ap.add_argument("--now", required=True, help="the real `date -u +%%Y-%%m-%%dT%%H:%%M:%%SZ` output")
    ap.add_argument("--out", required=True, help="where to write the updated cache")
    args = ap.parse_args()
    if not re.fullmatch(r"\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ", args.now):
        fail(f"--now {args.now!r} is not a UTC timestamp from `date -u +%Y-%m-%dT%H:%M:%SZ`")
    block = read_block(sys.stdin.read())
    try:
        with open(args.cache, encoding="utf-8") as f:
            cache = json.load(f)
    except (OSError, ValueError) as e:
        fail(f"could not read --cache {args.cache}: {e}")
    if not isinstance(cache, dict) or not isinstance(cache.get("services"), list):
        fail(f"--cache {args.cache} is not a context object with a services list")
    applied, touched = apply(cache, block, args.now)
    if not applied:
        print(f"OK: {len(block)} entr{'y' if len(block) == 1 else 'ies'}, nothing to write")
        return 0
    with open(args.out, "w", encoding="utf-8") as f:
        json.dump(cache, f, indent=2)
        f.write("\n")
    print(f"OK: {applied} change(s) to {len(touched)} service(s) written to {args.out}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
