#!/usr/bin/env python3
"""Compare a service's installed OpenTelemetry packages with its lockfile (#370).

usage: deps_match.py --root <repo root> --service-root <rootDir> --language nodejs|python

/otel-evaluate Step 3 imports a service's bootstrap to see whether it registers real providers.
That measures whatever is installed, and a field run found node_modules stale against the
lockfile (@opentelemetry/api 1.9.1 installed, 1.10.0 locked): the result described code the
service does not ship. This script runs first; on a mismatch the command records the check as
not run instead of reporting it.

It only reads files: it never runs npm, pip or the service's interpreter, so it behaves the same
on Windows and needs no network.

  nodejs  the nearest package-lock.json from --service-root up to --root. Every lock entry for an
          @opentelemetry/* package is compared with <lockfile dir>/<entry>/package.json. A locked
          package that is not installed counts, unless the lock marks it dev, optional or peer
          (an install that omits those is normal). yarn.lock and pnpm-lock.yaml are not read.
  python  the service's .venv or venv (lib/python*/site-packages, or Lib/site-packages on
          Windows), read through its *.dist-info folders. The versions come from uv.lock, else
          poetry.lock, else the `==` pins in requirements.txt, for opentelemetry-* names only. A
          pinned requirement that is not installed counts; a uv/poetry entry that is not installed
          does not (those files lock every platform and group, not what this venv needs).

Prints one JSON object and exits 0:
  {"match": true}                                      everything compared agrees
  {"match": false, "mismatches": [{"package", "installed", "locked"}], "lockfile": ...}
  {"match": null, "reason": "..."}                     nothing to compare against
`installed` is null for a locked package that is not installed. Exit 2 on a usage error.
"""
import argparse
import glob
import json
import os
import re
import sys


def norm(name):
    return re.sub(r"[-_.]+", "-", name).lower()


def within(path, root):
    path, root = os.path.realpath(path), os.path.realpath(root)
    return path == root or path.startswith(root.rstrip(os.sep) + os.sep)


def find_up(start, root, name):
    d = os.path.abspath(start)
    while True:
        cand = os.path.join(d, name)
        if os.path.isfile(cand):
            return cand
        parent = os.path.dirname(d)
        if parent == d or not within(parent, root):
            return None
        d = parent


def read_json(path):
    try:
        with open(path, encoding="utf-8") as f:
            return json.load(f)
    except (OSError, ValueError):
        return None


def node(root, service_root):
    lock = find_up(service_root, root, "package-lock.json")
    if not lock:
        return {"match": None, "reason": "no package-lock.json (yarn and pnpm lockfiles are not read)"}
    data = read_json(lock)
    if not isinstance(data, dict) or not isinstance(data.get("packages"), dict):
        return {"match": None, "reason": "package-lock.json has no `packages` map (lockfileVersion 2 or later is read)"}
    lockdir = os.path.dirname(lock)
    mismatches, compared = [], 0
    for key, entry in sorted(data["packages"].items()):
        if "node_modules/" not in key or not isinstance(entry, dict):
            continue
        name = key.rsplit("node_modules/", 1)[1]
        if not name.startswith("@opentelemetry/") or entry.get("link") or "version" not in entry:
            continue
        pkg = read_json(os.path.join(lockdir, *key.split("/"), "package.json"))
        installed = pkg.get("version") if isinstance(pkg, dict) else None
        if installed is None and (entry.get("dev") or entry.get("optional") or entry.get("peer")
                                  or entry.get("devOptional")):
            continue
        compared += 1
        if installed != entry["version"]:
            mismatches.append({"package": key, "installed": installed, "locked": entry["version"]})
    return result(mismatches, compared, os.path.relpath(lock, root))


def venv_packages(service_root):
    for venv in (".venv", "venv"):
        base = os.path.join(service_root, venv)
        sites = glob.glob(os.path.join(base, "lib", "python*", "site-packages")) \
            + glob.glob(os.path.join(base, "Lib", "site-packages"))
        if not sites:
            continue
        found = {}
        for site in sites:
            for info in glob.glob(os.path.join(site, "*.dist-info")):
                stem = os.path.basename(info)[: -len(".dist-info")]
                if "-" not in stem:
                    continue
                name, version = stem.split("-", 1)
                found[norm(name)] = version
        return venv, found
    return None, None


def toml_packages(path):
    try:
        import tomllib
    except ImportError:
        return None
    try:
        with open(path, "rb") as f:
            data = tomllib.load(f)
    except (OSError, ValueError):
        return None
    return {norm(p["name"]): str(p["version"]) for p in data.get("package", [])
            if isinstance(p, dict) and "name" in p and "version" in p}


PIN = re.compile(r"^\s*([A-Za-z0-9][A-Za-z0-9._-]*)\s*(?:\[[^\]]*\])?\s*==\s*([^\s;,#*]+)\s*(?:[;#].*)?$")


def requirement_pins(path):
    pins = {}
    try:
        with open(path, encoding="utf-8") as f:
            for line in f:
                m = PIN.match(line)
                if m:
                    pins[norm(m.group(1))] = m.group(2)
    except OSError:
        return None
    return pins


def python(root, service_root):
    venv, installed = venv_packages(service_root)
    if installed is None:
        return {"match": None, "reason": "no .venv or venv with a site-packages folder in the service"}
    for name in ("uv.lock", "poetry.lock"):
        lock = find_up(service_root, root, name)
        if lock:
            locked = toml_packages(lock)
            if locked is None:
                return {"match": None, "reason": f"{name} could not be read (needs Python 3.11+ for tomllib)"}
            missing_counts = False
            break
    else:
        lock = os.path.join(service_root, "requirements.txt")
        locked = requirement_pins(lock) if os.path.isfile(lock) else None
        if locked is None:
            return {"match": None, "reason": "no uv.lock, poetry.lock or requirements.txt"}
        missing_counts = True
    mismatches, compared = [], 0
    for name, version in sorted(locked.items()):
        if not name.startswith("opentelemetry-"):
            continue
        have = installed.get(name)
        if have is None and not missing_counts:
            continue
        compared += 1
        if have != version:
            mismatches.append({"package": name, "installed": have, "locked": version})
    return result(mismatches, compared, os.path.relpath(lock, root))


def result(mismatches, compared, lockfile):
    lockfile = lockfile.replace(os.sep, "/")
    if mismatches:
        return {"match": False, "mismatches": mismatches, "lockfile": lockfile}
    if compared == 0:
        return {"match": None, "reason": f"{lockfile} locks no OpenTelemetry package that is installed or required"}
    return {"match": True, "lockfile": lockfile}


def main():
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--root", required=True)
    ap.add_argument("--service-root", required=True)
    ap.add_argument("--language", required=True, choices=("nodejs", "python"))
    args = ap.parse_args()
    service_root = os.path.join(args.root, args.service_root) \
        if not os.path.isabs(args.service_root) else args.service_root
    if not os.path.isdir(service_root) or not within(service_root, args.root):
        print(f"deps_match.py: {args.service_root} is not a folder under {args.root}", file=sys.stderr)
        return 2
    out = (node if args.language == "nodejs" else python)(args.root, service_root)
    print(json.dumps(out))
    return 0


if __name__ == "__main__":
    sys.exit(main())
