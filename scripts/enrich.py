#!/usr/bin/env python3
"""Add and remove /otel-enrich's in-code telemetry: the one place this plugin edits code a person
wrote, so the edit is made by code, shown as a diff first, and removable exactly.

Every enrichment is INSERT-ONLY: new lines between two marker comments, never a changed line.

    // otel-as-code: enrich begin <id>        (# in Python)
    ...lines this script added...
    // otel-as-code: enrich end <id>

So removal needs no record of what was there before: it deletes the marker blocks and nothing
else. That matters because enrichment is committed and lives for months, long after any local
state file is gone. The code it adds calls the plain OpenTelemetry API (no helper file), which
does nothing when no SDK is loaded.

  enrich.py span --file F --function NAME --span-name S --tracer-name T
                 [--line N] [--id ID] [--root R] [--dry-run]
      Wrap one function in a span. NAME is `fn` or `Class.method`; --line picks one when the name
      occurs more than once. Prints the unified diff, then writes it (--dry-run: writes nothing
      and exits 1 if there is a diff). Python gets a decorator above the `def`; JavaScript gets
      one block at the top of the function body and one at the end, the body lines untouched.
      TypeScript (.ts, .mts, .cts) is JavaScript here, its callback carrying the function's return
      type. Go gets two lines at the top of the body, `Start` from the function's own context (a
      `context.Context` parameter, or an `*http.Request`'s) and a deferred `End`; NAME is `Func` or
      `Type.Method`, and a function with neither parameter is refused rather than given a new trace.
      Java gets one line above the method, `@WithSpan("S")` written with its full name, which the
      OpenTelemetry Java agent turns into the span (it records an exception the method throws);
      NAME is `method`, `Class.method` or `Outer.Inner.method`, and --line (the line the
      declaration or its name starts on) picks an overload. A constructor, or a method with no
      body, is refused. The result must still parse (Python `compile`, `node --check`, for
      TypeScript the project's own `tsc`, for Go `gofmt -e`, for Java the JDK's own parser), or
      nothing is written.

  enrich.py metric --file F --function NAME --at LINE --where before|after --name METRIC
                   --meter-name T [--value EXPR] [--line N] [--context FILE] [--root R] [--dry-run]
      Emit one confirmed business metric. METRIC must be a confirmed counter, histogram or gauge in
      the context cache (default <root>/.claude/otel-context.json), which also supplies its kind
      and unit: a name the user did not confirm is never emitted. Adds the instrument near the top
      of the file and one line at the call site: before or after line LINE, which must be a place
      inside NAME where a new statement can go. --value is the expression to record (a histogram
      or gauge needs one; a counter adds 1 without it). No metric attributes are added. Go records
      with the function's own context (its context.Context parameter, or an *http.Request's), every
      instrument is a Float64 one and --value is passed as float64(<value>). Java puts the
      instrument in a `private static final` field above the closing brace of the method's
      top-level class (full type names, from GlobalOpenTelemetry), and LINE must start (before) or
      end (after) a statement of its own in a block of the method; the parser checks the result,
      nothing compiles it.

  enrich.py clients [--service-root DIR] [--language nodejs|python] [--bootstrap F] [--json] [--root R]
      Report which database and queue clients the service uses and whether each is traced, read
      from its manifest and imports against scripts/client-coverage.json. Writes nothing. A client
      the table does not list is not checked, and the report says so.

  enrich.py client --name CLIENT --bootstrap F [--service-root DIR] [--root R] [--dry-run]
      Python: turn on the instrumentation package for one client the report marks `install` or
      `turn-on`. Adds the requirement to requirements.txt and the two lines that turn it on to the
      end of the GENERATED bootstrap, each in a block with the id client-<name>.

  enrich.py span ... --client CLIENT [--signal db|messaging --system NAME] [--kind producer|consumer]
      The span, as a client span with the system's name as its one attribute, for a client no
      instrumentation package covers. Refused for a client a package covers: one client span per
      call is the rule, and the package's span would be the second.

  enrich.py remove [--id ID ...] [--file F] [--root R] [--dry-run]
      Delete enrichment blocks: all of them, or only the given ids or file. A file's tracer block
      goes when its last span goes, its meter block when its last metric goes. All or nothing: a begin without its end, a line of your
      own that still uses a name the enrichment defined (otelSpan, say), or a result that no
      longer parses, refuses and writes nothing.

  enrich.py list [--root R]
      Print every enrichment block: file, id, line.

  enrich.py handwritten [--service-root DIR] [--json] [--root R]
      Report the telemetry the service's own code sets up by hand: every getMeter( / getTracer(
      (JavaScript, TypeScript), get_meter( / get_tracer( (Python), .Meter( / .Tracer( (Go) and
      getMeter( / getTracer( / meterBuilder( / tracerBuilder( (Java, not under src/test) call
      outside an enrichment
      block, in a file this plugin did not generate (a file whose first lines say "generated by
      otel-as-code": the bootstrap, the telemetry test). /otel-test learns what to assert only from
      `list`, so what this finds is what its test does not cover. Line-based: a call split over
      lines is still found by its first line; a commented-out line is skipped. Writes nothing.

Exit 0 done (or nothing to do); 1 --dry-run found changes; 2 REFUSED, with one line saying why and
nothing written. Standard library only.
"""
import argparse
import ast
import difflib
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile

TRACER_ID = "otel-tracer"
METER_ID = "otel-meter"
SHARED_IDS = (TRACER_ID, METER_ID)
METRIC_PREFIX = "metric-"      # ids of metric enrichments; they need the meter block, spans the tracer
METRIC_KINDS = ("counter", "histogram", "gauge")
METRIC_NAME_RE = re.compile(r"^[A-Za-z][A-Za-z0-9_.\-/]{0,254}$")
# A histogram's default buckets (0, 5, 10, 25, ... 10000) suit milliseconds and counts. In seconds
# everything under 5 s lands in one bucket and every quantile reads 2.5, so a histogram recorded in
# seconds gets the boundaries the HTTP semantic conventions recommend for durations.
SECONDS_BOUNDS = "0.005, 0.01, 0.025, 0.05, 0.075, 0.1, 0.25, 0.5, 0.75, 1, 2.5, 5, 7.5, 10"
UNIT_RE = re.compile(r"^[A-Za-z0-9{}_/%.*\- ]{1,63}$")
JS_EXTS = (".js", ".cjs", ".mjs")
# TypeScript is JavaScript to the scanner below, which also steps over type annotations. Its syntax
# check is the project's own `tsc`: `node --check` can't parse TypeScript (decorators, parameter
# properties). JSX (.tsx, .jsx) is refused: its text is not code, and the scanner would misread it.
TS_EXTS = (".ts", ".mts", ".cts")
PY_EXTS = (".py",)
GO_EXTS = (".go",)
JAVA_EXTS = (".java",)
SKIP_DIRS = {".git", "node_modules", ".venv", "venv", "env", "dist", "build", "target", "vendor",
             "__pycache__", ".next", ".nuxt", "site-packages", ".tox", "coverage"}
MARKER_RE = re.compile(r"^[ \t]*(//|#) otel-as-code: enrich (begin|end) ([a-z0-9][a-z0-9-]{0,59})[ \t]*$")
ID_RE = re.compile(r"^[a-z0-9][a-z0-9-]{0,59}$")
SPAN_NAME_RE = re.compile(r"^[A-Za-z0-9_][A-Za-z0-9_.\-/ ]{0,99}$")
JS_OURS = ("otelTracer", "otelSpan", "otelErr", "otelTrace", "OtelStatus")
PY_OURS = ("_otel_tracer", "_otel_trace")
GO_OURS = ("otelTrace", "otelSpan", "otelCtx")   # file and function scope; the tracer is per file
GO_OTEL = "go.opentelemetry.io/otel"
GO_OTEL_METRIC = "go.opentelemetry.io/otel/metric"     # its own module: go.mod requires it separately
# Java spans are the agent's: one annotation the OpenTelemetry Java agent turns into a span (with
# the exception recorded and the error status set), written with its full name so no import is added.
JAVA_WITH_SPAN = "io.opentelemetry.instrumentation.annotations.WithSpan"
JAVA_ANNOTATIONS = "io.opentelemetry.instrumentation:opentelemetry-instrumentation-annotations"
JAVA_API = "io.opentelemetry:opentelemetry-api"
# The agent bridges the app's opentelemetry-api to its own SDK only up to the API version it is built
# on. Both pins move with OTEL_JAVA_AGENT_VERSION in agents/instrumentation-gen.md; tests/e2e/enrich.sh
# fails when they disagree with it or with the agent's own POM.
JAVA_AGENT_VERSION = "2.34.0"
JAVA_API_VERSION = "1.68.0"
JAVA_NO_AFTER = ("RETURN", "THROW", "BREAK", "CONTINUE", "YIELD")
CLIENT_PREFIX = "client-"      # ids of the blocks that turn an instrumentation package on
GENERATED_RE = re.compile(r"generated by otel-as-code", re.I)
COVERAGE_FILE = os.path.join(os.path.dirname(os.path.abspath(__file__)), "client-coverage.json")


class Refused(Exception):
    pass


def read(path):
    with open(path, encoding="utf-8", newline="") as f:
        return f.read()


def write_atomically(path, text):
    """Temp file beside the target, then rename: an interrupted write never leaves half a file."""
    target = os.path.realpath(path)
    mode = os.stat(target).st_mode & 0o7777
    fd, tmp = tempfile.mkstemp(prefix=".otel-enrich.", suffix=".tmp", dir=os.path.dirname(target))
    try:
        with os.fdopen(fd, "w", encoding="utf-8", newline="") as f:
            f.write(text)
        os.chmod(tmp, mode)
        os.replace(tmp, target)
    except BaseException:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise


def is_ts(path):
    return os.path.splitext(path)[1].lower() in TS_EXTS


def lang_of(path):
    """"js" for JavaScript and TypeScript (is_ts tells them apart), "py" for Python, "go" for Go,
    "java" for Java."""
    ext = os.path.splitext(path)[1].lower()
    supported = ", ".join(JS_EXTS + TS_EXTS + PY_EXTS + GO_EXTS + JAVA_EXTS)
    if re.search(r"\.d\.[mc]?ts$", path.lower()):
        raise Refused(f"{os.path.basename(path)} is a type declaration file; it has no function bodies to enrich.")
    if ext in JS_EXTS + TS_EXTS:
        return "js"
    if ext in PY_EXTS:
        return "py"
    if ext in GO_EXTS:
        if path.lower().endswith("_test.go"):
            raise Refused(f"{os.path.basename(path)} is a Go test file; enrich the code it tests instead.")
        return "go"
    if ext in JAVA_EXTS:
        return "java"
    if ext in (".tsx", ".jsx"):
        raise Refused(f"{os.path.basename(path)}: JSX (.tsx, .jsx) is not supported yet; enrich a function in a "
                      f".ts or .js module instead (supported: {supported}).")
    raise Refused(f"{os.path.basename(path)}: unsupported file type (supported: {supported}).")


def resolve(root, rel):
    """A source file under root that a person owns: not a dependency, not our own generated file."""
    base = os.path.realpath(root)
    full = os.path.realpath(os.path.join(base, rel))
    if not (full == base or full.startswith(base + os.sep)):
        raise Refused(f"{rel} is outside the project root {base}.")
    if not os.path.isfile(full):
        raise Refused(f"{rel} is not a file under {base}.")
    parts = os.path.relpath(full, base).split(os.sep)
    hit = [p for p in parts[:-1] if p in SKIP_DIRS]
    if hit:
        raise Refused(f"{rel} is under {hit[0]}/, which is not the project's own code.")
    return full, os.path.relpath(full, base)


def split_lines(text):
    nl = "\r\n" if "\r\n" in text else "\n"
    return text.splitlines(keepends=True), nl


def blocks_of(lines, rel):
    """[(id, begin_index, end_index)] for every enrichment block, or Refused when the markers
    don't pair up (a begin without its end, an end without a begin, a block inside a block)."""
    out, open_id, open_at = [], None, None
    for i, line in enumerate(lines):
        m = MARKER_RE.match(line.rstrip("\r\n"))
        if not m:
            continue
        edge, bid = m.group(2), m.group(3)
        if edge == "begin":
            if open_id is not None:
                raise Refused(f"{rel}:{i + 1}: enrichment block {bid} begins inside block {open_id} "
                              f"(line {open_at + 1}); fix the markers by hand.")
            open_id, open_at = bid, i
        else:
            if open_id != bid:
                raise Refused(f"{rel}:{i + 1}: `enrich end {bid}` has no matching begin; fix the markers by hand.")
            out.append((bid, open_at, i))
            open_id = None
    if open_id is not None:
        raise Refused(f"{rel}:{open_at + 1}: `enrich begin {open_id}` has no matching end; fix the markers by hand.")
    return out


def outside_blocks(lines, blocks):
    inside = set()
    for _, b, e in blocks:
        inside.update(range(b, e + 1))
    return "".join(line for i, line in enumerate(lines) if i not in inside)


# --- syntax checks ------------------------------------------------------------------------------

def check_python(text, rel):
    try:
        compile(text, rel, "exec", dont_inherit=True)
    except SyntaxError as e:
        return f"line {e.lineno}: {e.msg}"
    return None


def check_js(text, full):
    """`node --check` on a temp file beside the real one, so module type resolves the same way."""
    node = shutil.which("node")
    if not node:
        raise Refused("node is not on PATH, so the edited file can't be syntax-checked; nothing written.")
    fd, tmp = tempfile.mkstemp(prefix=".otel-enrich-check.", suffix=os.path.splitext(full)[1],
                               dir=os.path.dirname(full))
    try:
        with os.fdopen(fd, "w", encoding="utf-8", newline="") as f:
            f.write(text)
        r = subprocess.run([node, "--check", tmp], capture_output=True, text=True, timeout=60)
    finally:
        os.unlink(tmp)
    if r.returncode == 0:
        return None
    err = [ln for ln in r.stderr.splitlines() if "Error" in ln]
    return err[0] if err else "does not parse"


def find_tsc(full, root):
    """The project's own TypeScript compiler, from the nearest node_modules at or above the file and
    never above the project root: a tsc found further up is not the project's, and running it would
    run a file from outside the project. A node_modules linked from inside the root is the project's."""
    base = os.path.realpath(root)
    d = os.path.dirname(full)
    while d == base or d.startswith(base + os.sep):
        tsc = os.path.join(d, "node_modules", "typescript", "bin", "tsc")
        if os.path.isfile(tsc):
            return tsc
        d = os.path.dirname(d)
    return None


TSC_ERROR_RE = re.compile(r"^(?P<file>[^(\s][^(]*)\((?P<line>\d+),\d+\): error (?P<code>TS\d+): (?P<msg>.*)$")


def check_ts(text, full, root):
    """Syntax only: the project's `tsc` on a copy in an empty temp directory (no tsconfig, nothing
    imported resolved, no lib), keeping only its TS1xxx errors, which are the syntax ones. Types are
    the project's build's business, and an import that can't be resolved here is not an error."""
    node = shutil.which("node")
    if not node:
        raise Refused("node is not on PATH, so the edited file can't be syntax-checked; nothing written.")
    tsc = find_tsc(full, root)
    if not tsc:
        raise Refused(f"{os.path.basename(full)}: no `typescript` in a node_modules at or above it inside the "
                      f"project root, so the edited file can't be syntax-checked. Install the project's "
                      f"dependencies (npm install) and run this again; nothing written.")
    name = "check" + os.path.splitext(full)[1].lower()
    with tempfile.TemporaryDirectory(prefix="otel-enrich-ts.") as d:
        with open(os.path.join(d, name), "w", encoding="utf-8", newline="") as f:
            f.write(text)
        r = subprocess.run([node, tsc, "--noEmit", "--pretty", "false", "--noResolve", "--noLib",
                            "--target", "esnext", "--module", "esnext", "--experimentalDecorators", name],
                           cwd=d, capture_output=True, text=True, timeout=120)
    out = (r.stdout + r.stderr).splitlines()
    for ln in out:
        m = TSC_ERROR_RE.match(ln.strip())
        if m and m.group("file") == name and m.group("code").startswith("TS1") and len(m.group("code")) == 6:
            return f"line {m.group('line')}: {m.group('msg')} ({m.group('code')})"
    if r.returncode != 0 and not any(re.search(r"error TS2\d{3}:", ln) for ln in out):
        # Not a type error in the file (those are expected with no lib): tsc itself did not run.
        raise Refused(f"the project's tsc ({tsc}) did not run cleanly: {' '.join(out)[:300]}; nothing written.")
    return None


def check_go(text):
    """`gofmt -e` on a copy in a temp directory: a parse, nothing compiled, nothing formatted."""
    gofmt = shutil.which("gofmt")
    if not gofmt:
        raise Refused("gofmt is not on PATH (it comes with Go), so the edited file can't be syntax-checked; "
                      "nothing written.")
    with tempfile.TemporaryDirectory(prefix="otel-enrich-go.") as d:
        path = os.path.join(d, "check.go")
        with open(path, "w", encoding="utf-8", newline="") as f:
            f.write(text)
        r = subprocess.run([gofmt, "-e", "-l", path], capture_output=True, text=True, timeout=60)
    if r.returncode == 0:
        return None
    err = [ln.replace(path + ":", "line ", 1) for ln in r.stderr.splitlines() if ln.strip()]
    return err[0] if err else "does not parse"


# The JDK's own parser (com.sun.source, the compiler's tree API) run by the java launcher on this
# source, which it compiles in memory (Java 11+): a parse only, nothing resolved, so the project's
# dependencies need not be on any classpath. It reports the parse error, or every method declared.
JAVA_HELPER = r"""import com.sun.source.tree.*;
import com.sun.source.util.*;
import javax.tools.*;
import java.util.*;

public class OtelEnrichJava {
  static String q(String s) {
    StringBuilder b = new StringBuilder("\"");
    for (char c : s.toCharArray()) {
      if (c == '"' || c == '\\') b.append('\\').append(c);
      else if (c < 0x20) b.append(String.format("\\u%04x", (int) c));
      else b.append(c);
    }
    return b.append('"').toString();
  }

  // Whether only whitespace lies between position i and the start (dir -1) or the end (dir 1) of its
  // line; going forward, a // comment counts as nothing.
  static boolean onlySpace(String src, long i, int dir) {
    for (int k = (int) i + dir; k >= 0 && k < src.length() && src.charAt(k) != '\n'; k += dir) {
      char ch = src.charAt(k);
      if (dir > 0 && ch == '/' && k + 1 < src.length() && src.charAt(k + 1) == '/') return true;
      if (!Character.isWhitespace(ch)) return false;
    }
    return true;
  }

  public static void main(String[] a) throws Exception {
    JavaCompiler c = ToolProvider.getSystemJavaCompiler();
    if (c == null) { System.out.println("{\"nojdk\":true}"); return; }
    DiagnosticCollector<JavaFileObject> d = new DiagnosticCollector<>();
    StandardJavaFileManager fm = c.getStandardFileManager(d, null, null);
    JavacTask t = (JavacTask) c.getTask(null, fm, d, List.of("-proc:none"), null, fm.getJavaFileObjects(a[0]));
    Iterable<? extends CompilationUnitTree> units = t.parse();
    for (Diagnostic<? extends JavaFileObject> x : d.getDiagnostics()) {
      if (x.getKind() == Diagnostic.Kind.ERROR) {
        System.out.println("{\"error\":" + q("line " + x.getLineNumber() + ": " + x.getMessage(null)) + "}");
        return;
      }
    }
    SourcePositions sp = Trees.instance(t).getSourcePositions();
    StringBuilder out = new StringBuilder("{\"methods\":[");
    boolean[] first = {true};
    for (CompilationUnitTree cu : units) {
      LineMap lm = cu.getLineMap();
      String src = cu.getSourceFile().getCharContent(true).toString();
      new TreePathScanner<Void, Void>() {
        @Override public Void visitMethod(MethodTree m, Void v) {
          List<String> path = new ArrayList<>();
          ClassTree top = null;
          for (TreePath p = getCurrentPath().getParentPath(); p != null; p = p.getParentPath()) {
            Tree l = p.getLeaf();
            if (l instanceof ClassTree) top = (ClassTree) l;
            if (l instanceof ClassTree) {
              String n = ((ClassTree) l).getSimpleName().toString();
              path.add(0, n.isEmpty() ? "<anonymous>" : n);
            } else if (l instanceof MethodTree || l instanceof LambdaExpressionTree) {
              path.add(0, "<local>");
            }
          }
          Tree owner = getCurrentPath().getParentPath().getLeaf();
          String ownerKind = owner instanceof ClassTree ? ((ClassTree) owner).getKind().toString() : "";
          long start = sp.getStartPosition(cu, m);
          List<String> annos = new ArrayList<>();
          for (AnnotationTree at : m.getModifiers().getAnnotations()) annos.add(at.getAnnotationType().toString());
          String name = m.getName().toString();
          boolean ctor = name.equals("<init>");
          // The method's name is the first occurrence of it after the return type.
          long namePos = start;
          if (!ctor && m.getReturnType() != null) {
            int k = src.indexOf(name, (int) sp.getEndPosition(cu, m.getReturnType()));
            if (k >= 0) namePos = k;
          }
          // Whether the declaration (its first annotation or modifier) is the first code on its line.
          boolean ownLine = true;
          for (long k = start - 1; k >= 0 && src.charAt((int) k) != '\n'; k--) {
            if (!Character.isWhitespace(src.charAt((int) k))) { ownLine = false; break; }
          }
          if (!first[0]) out.append(',');
          first[0] = false;
          out.append("{\"path\":[");
          for (int i = 0; i < path.size(); i++) out.append(i > 0 ? "," : "").append(q(path.get(i)));
          out.append("],\"name\":").append(q(ctor ? "<init>" : name))
             .append(",\"startLine\":").append(lm.getLineNumber(start))
             .append(",\"nameLine\":").append(lm.getLineNumber(namePos))
             .append(",\"ownLine\":").append(ownLine)
             .append(",\"body\":").append(m.getBody() != null)
             .append(",\"owner\":").append(q(ownerKind))
             .append(",\"annotations\":[");
          for (int i = 0; i < annos.size(); i++) out.append(i > 0 ? "," : "").append(q(annos.get(i)));
          out.append("]");
          // The outermost class: where a metric's instrument field goes, above its closing brace.
          if (top != null) {
            long close = sp.getEndPosition(cu, top) - 1;
            Tree first = top.getMembers().isEmpty() ? null : top.getMembers().get(0);
            out.append(",\"top\":{\"kind\":").append(q(top.getKind().toString()))
               .append(",\"close\":").append(lm.getLineNumber(close))
               .append(",\"closeOwn\":").append(onlySpace(src, close, -1))
               .append(",\"member\":").append(first == null ? 0 : lm.getLineNumber(sp.getStartPosition(cu, first)))
               .append("}");
          }
          // Every statement directly in a block (or a case) of the body, outside local and anonymous
          // classes: the places a new statement can go. [start, end, own start, own end, kind]
          if (m.getBody() != null) {
            out.append(",\"stmts\":[");
            boolean[] f2 = {true};
            new TreeScanner<Void, Void>() {
              void add(List<? extends StatementTree> ss) {
                if (ss == null) return;
                for (StatementTree s : ss) {
                  long b = sp.getStartPosition(cu, s), e = sp.getEndPosition(cu, s);
                  String kind = s.getKind().toString();
                  if (s instanceof ExpressionStatementTree
                      && ((ExpressionStatementTree) s).getExpression() instanceof MethodInvocationTree) {
                    String sel = ((MethodInvocationTree) ((ExpressionStatementTree) s).getExpression())
                        .getMethodSelect().toString();
                    if (sel.equals("super") || sel.equals("this")) kind = "CONSTRUCTOR_CALL";
                  }
                  if (!f2[0]) out.append(',');
                  f2[0] = false;
                  out.append('[').append(lm.getLineNumber(b)).append(',').append(lm.getLineNumber(e - 1))
                     .append(',').append(onlySpace(src, b, -1)).append(',').append(onlySpace(src, e - 1, 1))
                     .append(',').append(q(kind)).append(']');
                }
              }
              @Override public Void visitBlock(BlockTree b, Void v) { add(b.getStatements()); return super.visitBlock(b, v); }
              @Override public Void visitCase(CaseTree c, Void v) { add(c.getStatements()); return super.visitCase(c, v); }
              @Override public Void visitClass(ClassTree c, Void v) { return null; }
            }.scan(m.getBody(), null);
            out.append("]");
          }
          out.append("}");
          return super.visitMethod(m, v);
        }
      }.scan(cu, null);
    }
    System.out.println(out.append("]}"));
  }
}
"""


def java_cmd():
    """The java launcher: $JAVA_HOME's, else the one on PATH; None when neither runs."""
    home = os.environ.get("JAVA_HOME")
    cands = [os.path.join(home, "bin", "java")] if home else []
    cands.append(shutil.which("java"))
    for c in cands:
        if c and os.path.isfile(c) and os.access(c, os.X_OK):
            return c
    return None


def java_parse(text):
    """{"error": message or None, "methods": [...]} for one Java source text."""
    java = java_cmd()
    if not java:
        raise Refused("java is not on PATH and JAVA_HOME is not set, so the edited file can't be "
                      "syntax-checked; nothing written. A JDK 11 or later is needed.")
    with tempfile.TemporaryDirectory(prefix="otel-enrich-java.") as d:
        helper = os.path.join(d, "OtelEnrichJava.java")
        src = os.path.join(d, "Check.java")
        for path, body in ((helper, JAVA_HELPER), (src, text)):
            with open(path, "w", encoding="utf-8", newline="") as f:
                f.write(body)
        r = subprocess.run([java, "-Dfile.encoding=UTF-8", helper, src], capture_output=True, text=True,
                           timeout=120, cwd=d)
    try:
        doc = json.loads(r.stdout.strip().splitlines()[-1])
    except (ValueError, IndexError):
        doc = None
    if r.returncode != 0 or not isinstance(doc, dict):
        why = " ".join((r.stderr or r.stdout).split())[:300]
        raise Refused(f"{java} could not run the syntax check ({why}); a JDK 11 or later is needed. "
                      f"Nothing written.")
    if doc.get("nojdk"):
        raise Refused(f"{java} is a Java runtime without the compiler (a JRE), so the edited file can't be "
                      f"syntax-checked; point JAVA_HOME at a JDK 11 or later. Nothing written.")
    return {"error": doc.get("error"), "methods": doc.get("methods") or []}


def check(lang, text, full, rel, root):
    if lang == "txt":       # a requirements file: nothing to parse
        return None
    if lang == "py":
        return check_python(text, rel)
    if lang == "go":
        return check_go(text)
    if lang == "java":
        return java_parse(text)["error"]
    return check_ts(text, full, root) if is_ts(full) else check_js(text, full)


# --- JavaScript: find a function's body without a parser ----------------------------------------
# A small scanner that knows strings, template literals, comments and regex literals, used to match
# brackets. It is not a parser; `node --check` on the result is the backstop.

REGEX_PREV_WORDS = {"return", "typeof", "case", "in", "of", "delete", "void", "throw", "new", "do",
                    "else", "yield", "await"}


def js_code(text, start=0):
    """Yield (index, char) for every character of code from `start`: nothing inside a string, a
    comment, a regex literal, or the text part of a template literal."""
    i, n = start, len(text)
    stack = []          # one entry per open template literal: brace depth inside its ${ }
    prev = ""           # last significant code character
    word = ""           # identifier ending at prev
    while i < n:
        c = text[i]
        two = text[i:i + 2]
        if two == "//":
            j = text.find("\n", i)
            i = n if j < 0 else j
            continue
        if two == "/*":
            j = text.find("*/", i + 2)
            i = n if j < 0 else j + 2
            continue
        if c in "'\"":
            i += 1
            while i < n and text[i] != c and text[i] != "\n":
                i += 2 if text[i] == "\\" else 1
            i += 1
            prev, word = c, ""
            continue
        if c == "`" or (c == "}" and stack and stack[-1] == 0):
            if c == "}":
                stack.pop()
            i += 1
            while i < n and text[i] != "`":
                if text[i] == "\\":
                    i += 2
                elif text[i:i + 2] == "${":
                    stack.append(0)
                    i += 2
                    break
                else:
                    i += 1
            else:
                i += 1
                prev, word = "`", ""
                continue
            prev, word = "{", ""
            continue
        if c == "/" and (prev == "" or prev in "(,=:[!&|?{};+-*%<>~^" or word in REGEX_PREV_WORDS):
            i += 1
            in_class = False
            while i < n and text[i] != "\n" and (in_class or text[i] != "/"):
                if text[i] == "\\":
                    i += 1
                elif text[i] == "[":
                    in_class = True
                elif text[i] == "]":
                    in_class = False
                i += 1
            i += 1
            prev, word = "/", ""
            continue
        if stack:
            if c == "{":
                stack[-1] += 1
            elif c == "}":
                stack[-1] -= 1
        yield i, c
        if not c.isspace():
            if c.isalnum() or c in "_$":
                glued = i > 0 and (text[i - 1].isalnum() or text[i - 1] in "_$")
                word = word + c if glued else c
            else:
                word = ""
            prev = c
        i += 1


def js_match(text, open_idx):
    """Index of the bracket closing the one at open_idx, or -1."""
    opener = text[open_idx]
    closer = {"(": ")", "{": "}", "[": "]"}[opener]
    depth = 0
    for i, c in js_code(text, open_idx):
        if c == opener:
            depth += 1
        elif c == closer:
            depth -= 1
            if depth == 0:
                return i
    return -1


def js_next(text, idx):
    """(index, char) of the next significant code character at or after idx, or (-1, '')."""
    for i, c in js_code(text, idx):
        if not c.isspace():
            return i, c
    return -1, ""


def ts_after_return_type(text, idx, arrow_ok):
    """(index, char) just past a TypeScript return type annotation that starts at idx (after its
    `:`): the `{` of the body, the `=>` of an arrow function (only when arrow_ok), or whatever ends
    the annotation instead (`;` for an overload or interface signature: no body). A `{` where a
    type is expected opens a type literal, not the body."""
    depth, expect, last = 0, True, idx - 1
    skip = -1
    for i, c in js_code(text, idx):
        if i <= skip or c.isspace():
            continue
        if text[last + 1:i].strip()[:1] in ("'", '"', "`"):
            expect = False          # a string literal type, which js_code steps over
        last = i
        if text[i:i + 2] == "=>":
            skip = i + 1
            if depth == 0 and arrow_ok and not expect:
                return i, "="
            expect = True
        elif c in "([{<":
            if c == "{" and depth == 0 and not expect:
                return i, c
            depth, expect = depth + 1, True
        elif c in ")]}>":
            if depth == 0:
                return i, c
            depth, expect = depth - 1, False
        elif depth == 0 and c in ";,=":
            return i, c
        elif c in "|&?:.,":
            expect = True
        else:
            expect = False
    return -1, ""


def js_candidates(text, name, ts=False):
    """Every place `name` is defined as a function: [(decl_index, body_open_index, is_async,
    return type or None)].
    Raises Refused for a shape that can't take an insert-only wrap. With ts, TypeScript's extras
    are allowed too: type parameters, a return type, a variable's type, and member modifiers."""
    n = re.escape(name)
    code_at = {i for i, _ in js_code(text)}
    tp = r"(?:<[^()]{0,200}?>\s*)?" if ts else ""             # <T extends { id: string }>
    vt = r"(?::\s*[^=;{}()]+?\s*)?" if ts else ""              # const handler: Handler = ...
    mods = r"(?:(?:public|private|protected|static|override|readonly)\s+)*" if ts else r"(?:static\s+)?"
    patterns = [
        rf"(?P<async>async\s+)?function\s*(?P<gen>\*)?\s*{n}\s*{tp}(?=\()",
        rf"(?:const|let|var)\s+{n}\s*{vt}=\s*(?P<async>async\s+)?(?:function\s*(?P<gen>\*)?\s*[A-Za-z_$\w]*\s*)?{tp}(?=\(|[A-Za-z_$][\w$]*\s*=>)",
        rf"(?<![\w$]){n}\s*[:=]\s*(?P<async>async\s+)?(?:function\s*(?P<gen>\*)?\s*[A-Za-z_$\w]*\s*)?{tp}(?=\(|[A-Za-z_$][\w$]*\s*=>)",
        rf"(?m)^[ \t]*{mods}(?P<async>async\s+)?(?P<gen>\*\s*)?{n}\s*{tp}(?=\()",
    ]
    found, refused = {}, []
    for k, pat in enumerate(patterns):
        for m in re.finditer(pat, text):
            start = m.start() + (len(m.group(0)) - len(m.group(0).lstrip()))
            if start not in code_at:
                continue  # inside a string or a comment
            pos = m.end()
            is_method = k == 3
            ret = None      # a TypeScript return type, as written
            if text[pos] == "(":
                close = js_match(text, pos)
                if close < 0:
                    continue
                j, c = js_next(text, close + 1)
                if ts and c == ":":
                    t0 = j + 1
                    j, c = ts_after_return_type(text, t0, k in (1, 2) and "function" not in m.group(0))
                    ret = text[t0:j].strip() if j > t0 else None
            else:  # single bare parameter of an arrow function
                j, c = js_next(text, pos + len(re.match(r"[A-Za-z_$][\w$]*", text[pos:]).group(0)))
            arrow = text[j:j + 2] == "=>"
            if arrow:
                j, c = js_next(text, j + 2)
                if c != "{":
                    refused.append(Refused(
                        f"`{name}` is an arrow function with an expression body (no braces); give it a "
                        f"block body first, or enrich the function that calls it."))
                    continue
            if c != "{":
                continue  # a call, not a definition
            if is_method and not arrow and re.match(r"(?:if|for|while|switch|catch|function|return)$", name):
                continue
            if m.group("gen"):
                refused.append(Refused(f"`{name}` is a generator; a span around it would end before it runs."))
                continue
            if j not in found or start < found[j][0]:
                found[j] = (start, j, bool(m.group("async")) or (j in found and found[j][2]), ret)
    return [found[k] for k in sorted(found)] + refused


def js_is_esm(text, full):
    ext = os.path.splitext(full)[1].lower()
    if ext == ".mjs" or ext in TS_EXTS:     # TypeScript writes `import` whatever it compiles to
        return True
    if ext == ".cjs":
        return False
    d = os.path.dirname(full)
    while True:
        pj = os.path.join(d, "package.json")
        if os.path.isfile(pj):
            try:
                return json.loads(read(pj)).get("type") == "module"
            except (OSError, ValueError):
                return False
        parent = os.path.dirname(d)
        if parent == d:
            break
        d = parent
    return bool(re.search(r"(?m)^(?:import\s|export\s)", text))


def js_tracer_line(lines):
    """Index to insert the tracer block at: after a shebang, a header comment (comment lines from
    the top of the file up to the first blank line), directives and the leading import statements,
    and before the first other statement."""
    last, header = 0, True
    in_block_comment = in_import = False
    for i, line in enumerate(lines):
        s = line.strip()
        advance = False
        if in_block_comment:
            in_block_comment = "*/" not in s
            advance = header
        elif in_import:
            in_import = not re.search(r"""from\s*['"][^'"]+['"]\s*;?\s*$""", s)
            advance = not in_import
        elif i == 0 and s.startswith("#!"):
            advance = True
        elif s == "":
            header = False
        elif s.startswith("//"):
            advance = header
        elif s.startswith("/*"):
            in_block_comment = "*/" not in s
            advance = header
        elif re.match(r"""['"]use \w+['"];?$""", s):
            advance, header = True, False
        elif re.match(r"import\b", s) and not s.startswith("import("):
            # `\)?`: TypeScript's `import x = require('y');` ends its line too
            in_import = not re.search(r"""['"][^'"]+['"]\)?\s*;?\s*$""", s)
            advance, header = not in_import, False
        else:
            break
        if advance:
            last = i + 1
    return last


def js_locate(text, rel, args):
    """(decl index, body-open index, body-close index, is_async) of the function args names."""
    name = args.function.split(".")[-1]
    scope_text, offset = text, 0
    if "." in args.function:
        cls = args.function.split(".")[0]
        m = re.search(rf"class\s+{re.escape(cls)}\b[^{{]*{{", text)
        if not m:
            raise Refused(f"class `{cls}` not found in {rel}.")
        end = js_match(text, m.end() - 1)
        scope_text, offset = text[:end + 1], m.end() - 1
    if name == "constructor":
        raise Refused("a constructor can't be wrapped in a span; enrich the method that does the work.")
    cands = []
    for c in js_candidates(scope_text, name, ts=is_ts(rel)):
        if isinstance(c, Refused):
            cands.append(c)
        elif c[0] >= offset:
            cands.append(c)
    line_of = lambda idx: text.count("\n", 0, idx) + 1
    real = [c for c in cands if not isinstance(c, Refused)]
    if args.line:
        real = [c for c in real if line_of(c[0]) == args.line]
        if not real:
            raise Refused(f"no definition of `{args.function}` starts on line {args.line} of {rel}.")
    if not real:
        for c in cands:
            if isinstance(c, Refused):
                raise c
        raise Refused(f"no function named `{args.function}` found in {rel}.")
    if len(real) > 1:
        where = ", ".join(str(line_of(c[0])) for c in real)
        raise Refused(f"`{args.function}` is defined {len(real)} times in {rel} (lines {where}); pass --line.")
    decl, body_open, is_async, ret = real[0]
    body_close = js_match(text, body_open)
    if body_close < 0:
        raise Refused(f"can't find the end of `{args.function}` in {rel}.")
    return decl, body_open, body_close, is_async, ret


def shared_line(at, blocks):
    """Move an insertion index out of any existing enrichment block it would land inside."""
    for _, b, e in blocks:
        if b < at <= e:
            return e + 1
    return at


def ts_callback_type(ret, function):
    """The return type annotation for the span's callback, from the function's own. The body's
    `return` statements move into the callback; without the same annotation there they lose their
    contextual type, and a literal such as `status: 'confirmed'` widens to string and no longer
    matches the declared type (measured with tsc --strict). A type predicate becomes boolean, an
    assertion signature void: the callback has no parameter for them to name."""
    if "//" in ret or "/*" in ret:
        raise Refused(f"`{function}`'s return type contains a comment, which can't be copied onto one line; "
                      f"move the comment out of the type first.")
    if re.match(r"asserts\s", ret):
        return ": void"
    if re.match(r"[A-Za-z_$][\w$]*\s+is\s", ret):
        return ": boolean"
    return ": " + (" ".join(ret.split()) if "\n" in ret else ret)


def js_span(lines, nl, text, full, rel, args, blocks):
    decl, body_open, body_close, is_async, ret = js_locate(text, rel, args)
    line_of = lambda idx: text.count("\n", 0, idx) + 1
    open_line, close_line = line_of(body_open) - 1, line_of(body_close) - 1
    after_open = text[body_open + 1:text.find("\n", body_open) if "\n" in text[body_open:] else len(text)]
    before_close = text[text.rfind("\n", 0, body_close) + 1:body_close]
    if open_line == close_line or after_open.strip() or before_close.strip():
        raise Refused(f"`{args.function}` has code on the same line as its opening or closing brace; "
                      f"put the body on its own lines first (an insert-only edit can't split a line).")
    inside = {i for _, b, e in blocks for i in range(b, e + 1)}
    if any(i in inside for i in (open_line + 1, close_line - 1)) and any(
            b == open_line + 1 for _, b, _ in blocks):
        raise Refused(f"`{args.function}` already has an enrichment block at the top of its body.")
    body = [ln for ln in lines[open_line + 1:close_line] if ln.strip()]
    decl_indent = re.match(r"[ \t]*", lines[line_of(decl) - 1]).group(0)
    indent = re.match(r"[ \t]*", body[0]).group(0) if body else decl_indent + "  "
    a = "async " if is_async else ""
    opts = ""
    if args.client_span:
        kind, key, system = args.client_span
        opts = f"{{ kind: {SPAN_KINDS[kind]} /* SpanKind.{kind.upper()} */, attributes: {{ '{key}': '{system}' }} }}, "
    rt = ts_callback_type(ret, args.function) if ret else ""
    top = [f"{indent}// otel-as-code: enrich begin {args.id}{nl}",
           f"{indent}return otelTracer.startActiveSpan('{args.span_name}', {opts}{a}(otelSpan){rt} => {{ try {{{nl}",
           f"{indent}// otel-as-code: enrich end {args.id}{nl}"]
    # A caught value is `unknown` in strict TypeScript, and recordException takes an Exception.
    err = "otelErr as Error" if is_ts(full) else "otelErr"
    bottom = [f"{indent}// otel-as-code: enrich begin {args.id}{nl}",
              f"{indent}}} catch (otelErr) {{ otelSpan.recordException({err}); "
              f"otelSpan.setStatus({{ code: OtelStatus.ERROR }}); throw otelErr; }} "
              f"finally {{ otelSpan.end(); }} }});{nl}",
              f"{indent}// otel-as-code: enrich end {args.id}{nl}"]
    out = lines[:open_line + 1] + top + lines[open_line + 1:close_line] + bottom + lines[close_line:]
    if not any(bid == TRACER_ID for bid, _, _ in blocks):
        if js_is_esm(text, full):
            imp = "import { trace as otelTrace, SpanStatusCode as OtelStatus } from '@opentelemetry/api';"
        else:
            imp = "const { trace: otelTrace, SpanStatusCode: OtelStatus } = require('@opentelemetry/api');"
        at = shared_line(js_tracer_line(lines), blocks)
        tracer = [f"// otel-as-code: enrich begin {TRACER_ID}{nl}", imp + nl,
                  f"const otelTracer = otelTrace.getTracer('{args.tracer_name}');{nl}",
                  f"// otel-as-code: enrich end {TRACER_ID}{nl}"]
        if at > open_line:
            raise Refused(f"can't place the tracer above `{args.function}` in {rel}.")
        out = out[:at] + tracer + out[at:]
    notes = [] if is_async else [f"note: `{args.function}` is not async: if it returns a promise, the span "
                                 f"ends when the function returns, not when the promise settles."]
    return out, notes


# --- Python: the ast module finds the function exactly ------------------------------------------

def py_locate(text, rel, args):
    """(module tree, the function node args names)."""
    try:
        tree = ast.parse(text)
    except SyntaxError as e:
        raise Refused(f"{rel} does not parse with this Python ({e.msg}, line {e.lineno}); nothing written.")
    want = args.function.split(".")
    found = []

    def walk(node, path):
        for child in ast.iter_child_nodes(node):
            if isinstance(child, (ast.FunctionDef, ast.AsyncFunctionDef, ast.ClassDef)):
                p = path + [child.name]
                if not isinstance(child, ast.ClassDef) and p[-len(want):] == want:
                    found.append(child)
                walk(child, p)
            else:
                walk(child, path)
    walk(tree, [])
    if args.line:
        found = [f for f in found if f.lineno == args.line]
        if not found:
            raise Refused(f"no definition of `{args.function}` starts on line {args.line} of {rel}.")
    if not found:
        raise Refused(f"no function named `{args.function}` found in {rel}.")
    if len(found) > 1:
        raise Refused(f"`{args.function}` is defined {len(found)} times in {rel} "
                      f"(lines {', '.join(str(f.lineno) for f in found)}); pass --line.")
    return tree, found[0]


def py_top_line(tree):
    """Line index after the module docstring and the leading imports."""
    at = 0
    for node in tree.body:
        is_doc = (node is tree.body[0] and isinstance(node, ast.Expr)
                  and isinstance(getattr(node, "value", None), ast.Constant) and isinstance(node.value.value, str))
        if is_doc or isinstance(node, (ast.Import, ast.ImportFrom)):
            at = node.end_lineno
        else:
            break
    return at


def py_span(lines, nl, text, full, rel, args, blocks):
    tree, fn = py_locate(text, rel, args)

    def yields(node):
        for child in ast.iter_child_nodes(node):
            if isinstance(child, (ast.FunctionDef, ast.AsyncFunctionDef, ast.Lambda, ast.ClassDef)):
                continue
            if isinstance(child, (ast.Yield, ast.YieldFrom)) or yields(child):
                return True
        return False
    if yields(fn):
        raise Refused(f"`{args.function}` is a generator; a span around it would end before it runs.")
    def_line = fn.lineno - 1
    if any(e == def_line - 1 for _, _, e in blocks):
        raise Refused(f"`{args.function}` already has an enrichment block above it.")
    indent = re.match(r"[ \t]*", lines[def_line]).group(0)
    extra = ""
    if args.client_span:
        kind, key, system = args.client_span
        extra = f', kind=_otel_trace.SpanKind.{kind.upper()}, attributes={{"{key}": "{system}"}}'
    deco = [f"{indent}# otel-as-code: enrich begin {args.id}{nl}",
            f'{indent}@_otel_tracer.start_as_current_span("{args.span_name}"{extra}){nl}',
            f"{indent}# otel-as-code: enrich end {args.id}{nl}"]
    out = lines[:def_line] + deco + lines[def_line:]
    if not any(bid == TRACER_ID for bid, _, _ in blocks):
        at = shared_line(py_top_line(tree), blocks)
        first = min([fn.lineno] + [d.lineno for d in fn.decorator_list]) - 1
        if at > first:
            raise Refused(f"can't place the tracer above `{args.function}` in {rel}.")
        tracer = [f"# otel-as-code: enrich begin {TRACER_ID}{nl}",
                  f"from opentelemetry import trace as _otel_trace{nl}",
                  f'_otel_tracer = _otel_trace.get_tracer("{args.tracer_name}"){nl}',
                  f"# otel-as-code: enrich end {TRACER_ID}{nl}"]
        if at and lines[at - 1].strip() and not lines[at - 1].endswith(("\n", "\r")):
            tracer = [nl] + tracer
        out = out[:at] + tracer + out[at:]
    return out, []


# --- Go: find a func declaration without a parser -----------------------------------------------
# go_blank() hides comments, strings and runes (each character becomes a space, newlines stay), so
# brackets can be matched and declarations found on the plain code. `gofmt -e` on the result is the
# backstop, as `node --check` is for JavaScript.

def go_blank(text):
    out, i, n = list(text), 0, len(text)

    def blank(a, b):
        for k in range(a, b):
            if out[k] not in "\r\n":
                out[k] = " "
    while i < n:
        c = text[i]
        if text.startswith("//", i):
            j = text.find("\n", i)
            j = n if j < 0 else j
            blank(i, j)
            i = j
        elif text.startswith("/*", i):
            j = text.find("*/", i + 2)
            j = n if j < 0 else j + 2
            blank(i, j)
            i = j
        elif c == "`":
            j = text.find("`", i + 1)
            j = n if j < 0 else j + 1
            blank(i + 1, j - 1)
            i = j
        elif c in "\"'":
            j = i + 1
            while j < n and text[j] != c and text[j] != "\n":
                j += 2 if text[j] == "\\" else 1
            blank(i + 1, min(j, n))
            i = j + 1
        else:
            i += 1
    return "".join(out)


def go_match(code, i):
    """Index of the bracket closing the one at code[i] (code from go_blank), or -1."""
    pairs = {"(": ")", "[": "]", "{": "}"}
    stack = []
    for j in range(i, len(code)):
        ch = code[j]
        if ch in pairs:
            stack.append(pairs[ch])
        elif ch in ")]}":
            if not stack or stack.pop() != ch:
                return -1
            if not stack:
                return j
    return -1


GO_FUNC_RE = re.compile(r"^func[ \t]*(\([^)]*\))?[ \t]*([A-Za-z_]\w*)[ \t]*(?=[\[(])", re.M)


def go_params(params):
    """[(name, type)] from a parameter list's text (no parentheses). Grouped names (`a, b int`)
    share the type after them; a list of bare types has no names (each name is None)."""
    parts, depth, cur = [], 0, ""
    for ch in params:
        if ch == "," and depth == 0:
            parts.append(cur)
            cur = ""
            continue
        depth += (ch in "([{") - (ch in ")]}")
        cur += ch
    parts.append(cur)
    parts = [" ".join(p.split()) for p in parts if p.strip()]
    if not any(" " in p and not p.startswith(("func", "chan", "map[", "[]", "*", "...", "interface", "struct"))
               for p in parts):
        return [(None, p) for p in parts]          # types only: func(context.Context, int)
    out, typ = [], None
    for p in reversed(parts):
        if " " in p:
            name, typ = p.split(" ", 1)
        else:
            name = p
        out.append((name, typ))
    return list(reversed(out))


def go_locate(text, rel, args):
    """(func index, body-open index, params) of the func or method args names."""
    code = go_blank(text)
    want = args.function.split(".")
    if len(want) > 2:
        raise Refused(f"`{args.function}`: name a function as `Func` or a method as `Type.Method`.")
    found = []
    for m in GO_FUNC_RE.finditer(code):
        recv, name = m.group(1), m.group(2)
        if name != want[-1]:
            continue
        rtype = None
        if recv:
            rm = re.search(r"\*?\s*([A-Za-z_]\w*)\s*(?:\[[^\]]*\])?\s*$", recv[1:-1].strip())
            rtype = rm.group(1) if rm else None
        if (len(want) == 2) != bool(recv) or (len(want) == 2 and rtype != want[0]):
            continue
        i = m.end()
        if code[i] == "[":                      # type parameters
            i = go_match(code, i) + 1
            if i <= 0:
                continue
            while code[i] in " \t":
                i += 1
        if code[i] != "(":
            continue
        close = go_match(code, i)
        if close < 0:
            continue
        params = text[i + 1:close]
        # The body's `{` is the first one at depth 0 after the parameters that does not open a
        # struct or interface type in the results.
        j, body = close + 1, -1
        while j < len(code):
            ch = code[j]
            if ch in "([":
                j = go_match(code, j)
                if j < 0:
                    break
            elif ch == "{":
                if re.search(r"(?:struct|interface)\s*$", code[:j]):
                    j = go_match(code, j)
                    if j < 0:
                        break
                else:
                    body = j
                    break
            elif ch == "\n" and not code[close + 1:j].strip().endswith(","):
                break                           # a declaration without a body (assembly)
            j += 1
        if body >= 0:
            found.append((m.start(), body, params))
    line_of = lambda idx: text.count("\n", 0, idx) + 1
    if args.line:
        found = [f for f in found if line_of(f[0]) == args.line]
        if not found:
            raise Refused(f"no definition of `{args.function}` starts on line {args.line} of {rel}.")
    if not found:
        raise Refused(f"no func named `{args.function}` found in {rel} (a method is `Type.Method`).")
    if len(found) > 1:
        where = ", ".join(str(line_of(f[0])) for f in found)
        raise Refused(f"`{args.function}` is defined {len(found)} times in {rel} (lines {where}); pass --line.")
    return found[0]


def go_fmt_statement(stmt):
    """One statement as gofmt writes it (gofmt's spacing of an operator depends on how deeply it is
    nested, so a --value typed `a / b` comes out `a/b` inside the call). Unchanged when gofmt can't
    parse it: the check on the whole file then reports why."""
    gofmt = shutil.which("gofmt")
    if not gofmt:
        return stmt
    r = subprocess.run([gofmt], input=f"package p\n\nfunc _() {{\n\t{stmt}\n}}\n", capture_output=True,
                       text=True, timeout=60)
    body = r.stdout.splitlines()[3:-1] if r.returncode == 0 else []
    return body[0].strip() if len(body) == 1 else stmt


def go_tracer_line(text):
    """Index of the line after the package clause and the import declarations."""
    code = go_blank(text)
    m = re.search(r"^package[ \t]+\w+[ \t]*$", code, re.M)
    if not m:
        raise Refused("no `package` clause found; is this a Go source file?")
    end = m.end()
    pos = end
    while True:
        im = re.compile(r"\s*import\b[ \t]*").match(code, pos)
        if not im:
            break
        k = im.end()
        if code[k] == "(":
            k = go_match(code, k)
            if k < 0:
                raise Refused("an import block has no closing parenthesis.")
            end = pos = k + 1
        else:
            nl = code.find("\n", k)
            end = pos = len(code) if nl < 0 else nl
    return code.count("\n", 0, end) + 1


def go_tracer_var(full):
    """The tracer variable for one file: `otelTracer` + the file's name (orders.go ->
    otelTracerOrders). A package-level name is shared by every file of the package, so one name for
    all would be declared twice as soon as a second file is enriched, and removing one file's last
    span would take away a tracer another file still uses."""
    stem = os.path.splitext(os.path.basename(full))[0]
    return "otelTracer" + "".join(p[:1].upper() + p[1:] for p in re.split(r"[^A-Za-z0-9]+", stem) if p)


def go_meter_var(full):
    """The meter variable for one file (orders.go -> otelMeterOrders), per file for the same reason
    as the tracer's."""
    return "otelMeter" + go_tracer_var(full)[len("otelTracer"):]


def go_package_text(full):
    """The code of every other .go file beside this one: package-level names are shared with them."""
    out = []
    d = os.path.dirname(full)
    for f in sorted(os.listdir(d)):
        other = os.path.join(d, f)
        if f.endswith(".go") and other != full and os.path.isfile(other):
            try:
                out.append(go_blank(read(other)))
            except (OSError, UnicodeDecodeError):
                continue
    return "\n".join(out)


def go_ctx_expr(params, function):
    """The expression for the function's own context: its context.Context parameter, or the
    request's context for a handler; Refused when it has neither (or only an unnamed one)."""
    named = go_params(params)
    ctx = next((n for n, t in named if t == "context.Context"), None)
    req = next((n for n, t in named if t == "*http.Request"), None)
    if ctx == "_" or (ctx is None and req == "_"):
        raise Refused(f"`{function}`'s context parameter is named `_`; give it a name first, so the "
                      f"telemetry can use it.")
    if ctx is None and req is None and any(t in ("context.Context", "*http.Request") for _, t in named):
        raise Refused(f"`{function}`'s context parameter has no name; give it one first, so the telemetry "
                      f"can use it.")
    if ctx is None and req is None:
        raise Refused(f"`{function}` takes no context.Context or *http.Request to record with. Pass a ctx "
                      f"into it first, or emit from the function that has one.")
    return (ctx, None) if ctx else (None, req)


def go_value_ok(expr):
    code, depth = go_blank(expr), 0
    for c in code:
        if c in "([{":
            depth += 1
        elif c in ")]}":
            depth -= 1
            if depth < 0:
                return False
        elif c == ";" and depth == 0:
            return False
    return depth == 0 and bool(expr.strip())


GO_NO_AFTER = re.compile(r"(return|panic\(|break|continue|goto|fallthrough)\b")


def go_metric_site(lines, text, rel, args, blocks):
    """(insertion line index, indent, ctx expression) for the call-site line in a Go function."""
    decl, body_open, params = go_locate(text, rel, args)
    ctx, req = go_ctx_expr(params, args.function)
    code = go_blank(text)
    body_close = go_match(code, body_open)
    line_of = lambda idx: text.count("\n", 0, idx) + 1
    first, last = line_of(body_open) + 1, line_of(body_close) - 1
    if not first <= args.at <= last:
        raise Refused(f"line {args.at} is not inside the body of `{args.function}` (lines {first} to {last}).")
    code_lines = code.splitlines(keepends=True)
    stripped = code_lines[args.at - 1].strip()
    if not stripped:
        raise Refused(f"line {args.at} is blank (or only a comment); name the line of the statement to put "
                      f"this next to.")
    if args.where == "after" and GO_NO_AFTER.match(stripped):
        raise Refused(f"line {args.at} is a {re.match(r'[a-z]+', stripped).group(0)}; a line after it would never "
                      f"run. Use --where before.")
    if args.where == "before" and (stripped[0] in "})]" or re.match(r"(case\b|default\s*:)", stripped)):
        raise Refused(f"line {args.at} closes a block or starts a case; name the line of a statement (or use "
                      f"--where after the block's last statement).")
    if args.where == "after" and (stripped.endswith("{") or re.match(r"(case\b|default\s*:)", stripped)):
        raise Refused(f"line {args.at} opens a block; use --where before on the first line inside it, or name a "
                      f"line after the block.")
    idx = args.at - 1 if args.where == "before" else args.at
    offset = sum(len(ln) for ln in lines[:idx])
    depth = 0
    for c in code[body_open + 1:offset]:
        depth += (c in "([") - (c in ")]")
    prev = code[body_open:offset].rstrip()[-1:]
    if depth != 0 or prev in ",+-*/%&|=.:([<!^":
        raise Refused(f"line {args.at} ({args.where}) is in the middle of a statement or a bracketed expression; "
                      f"name a line where a new statement can go.")
    expr = ctx if ctx else f"{req}.Context()"
    return idx, re.match(r"[ \t]*", lines[args.at - 1]).group(0), expr


def go_span(lines, nl, text, full, rel, args, blocks):
    if args.client_span:
        raise Refused("client spans (--client) are not supported for Go yet; wrap the calling function "
                      "without --client, or use the client's own instrumentation package.")
    decl, body_open, params = go_locate(text, rel, args)
    tv = go_tracer_var(full)
    word = re.compile(rf"(?<![\w.]){re.escape(tv)}(?!\w)")
    if not any(bid == TRACER_ID for bid, _, _ in blocks) and word.search(go_blank(text)):
        raise Refused(f"{rel} already uses the name `{tv}`, which this enrichment would add.")
    for f in sorted(os.listdir(os.path.dirname(full))):
        other = os.path.join(os.path.dirname(full), f)
        if f.endswith(".go") and other != full and os.path.isfile(other):
            try:
                if word.search(go_blank(read(other))):
                    raise Refused(f"{f}, in the same package, already uses the name `{tv}`, which this "
                                  f"enrichment would add to {rel}.")
            except (OSError, UnicodeDecodeError):
                continue
    line_of = lambda idx: text.count("\n", 0, idx) + 1
    open_line = line_of(body_open) - 1
    rest = go_blank(text)[body_open + 1:]
    if rest.split("\n", 1)[0].strip():
        raise Refused(f"`{args.function}` has code on the same line as its opening brace; put the body on its "
                      f"own lines first (an insert-only edit can't split a line).")
    if any(b == open_line + 1 for _, b, _ in blocks):
        raise Refused(f"`{args.function}` already has an enrichment block at the top of its body.")
    named = go_params(params)
    ctx = next((n for n, t in named if t == "context.Context"), None)
    req = next((n for n, t in named if t == "*http.Request"), None)
    if ctx == "_" or (ctx is None and req == "_"):
        raise Refused(f"`{args.function}`'s context parameter is named `_`; give it a name first, so the span "
                      f"can start from it.")
    if ctx is None and req is None and any(t in ("context.Context", "*http.Request") for _, t in named):
        raise Refused(f"`{args.function}`'s context parameter has no name; give it one first, so the span "
                      f"can start from it.")
    if ctx is None and req is None:
        raise Refused(f"`{args.function}` takes no context.Context or *http.Request, so its span would start a "
                      f"new trace instead of joining the caller's. Pass a ctx into it first, or wrap the "
                      f"function that has one.")
    body = [ln for ln in lines[open_line + 1:] if ln.strip()]
    decl_indent = re.match(r"[ \t]*", lines[line_of(decl) - 1]).group(0)
    indent = re.match(r"[ \t]*", body[0]).group(0) if body and body[0].strip() != "}" else decl_indent + "\t"
    code = go_blank(text)
    body_close = go_match(code, body_open)
    if body_close < 0:
        raise Refused(f"can't find the end of `{args.function}` in {rel}.")
    if ctx:
        # The span's context replaces ctx for the rest of the body, so what the function calls nests
        # under the span. A body that never uses ctx again gets `_`: an assignment nothing reads is
        # what ineffassign and staticcheck report.
        used = re.search(rf"(?<![\w.]){re.escape(ctx)}(?!\w)", code[body_open + 1:body_close])
        lhs = ctx if used else "_"
        span = [f'{indent}{lhs}, otelSpan := {tv}.Start({ctx}, "{args.span_name}"){nl}',
                f"{indent}defer otelSpan.End(){nl}"]
    else:
        span = [f'{indent}otelCtx, otelSpan := {tv}.Start({req}.Context(), "{args.span_name}"){nl}',
                f"{indent}defer otelSpan.End(){nl}",
                f"{indent}{req} = {req}.WithContext(otelCtx){nl}"]
    top = [f"{indent}// otel-as-code: enrich begin {args.id}{nl}"] + span + \
          [f"{indent}// otel-as-code: enrich end {args.id}{nl}"]
    out = lines[:open_line + 1] + top + lines[open_line + 1:]
    if not any(bid == TRACER_ID for bid, _, _ in blocks):
        meter_blocks = [b for bid, b, _ in blocks if bid == METER_ID]
        if len(meter_blocks) >= 2:
            # Between the meter's imports and its var: every import before any other declaration.
            at = meter_blocks[1]
        else:
            at = go_tracer_line(text)
            if at < len(lines) and not lines[at].strip():
                at += 1                         # after the blank line that follows the imports
            at = shared_line(at, blocks)
        if at > line_of(decl) - 1:
            raise Refused(f"can't place the tracer above `{args.function}` in {rel}.")
        # Its own import declaration (Go allows several), so the file's import block is not touched.
        # The blank lines are inside the markers and are the ones gofmt asks for between declarations.
        tracer = [f"// otel-as-code: enrich begin {TRACER_ID}{nl}",
                  f'import otelTrace "{GO_OTEL}"{nl}', nl,
                  f'var {tv} = otelTrace.Tracer("{args.tracer_name}"){nl}', nl,
                  f"// otel-as-code: enrich end {TRACER_ID}{nl}"]
        out = out[:at] + tracer + out[at:]
    notes = [f"note: Go has no exceptions: the span does not record an error `{args.function}` returns, and a "
             f"panic ends it without an error status."]
    return out, notes


# --- Java: one annotation the agent turns into a span -------------------------------------------

def java_locate(text, rel, args):
    """The method args names (`method`, `Class.method`, `Outer.Inner.method`), from the JDK's parser."""
    parsed = java_parse(text)
    if parsed["error"]:
        raise Refused(f"{rel} does not parse ({parsed['error']}); nothing written.")
    want = args.function.split(".")
    # A constructor is found by its class's name (Pricing.Pricing, or Pricing), so it can be refused
    # as one rather than reported missing.
    key = lambda m: m["path"] + [m["path"][-1] if m["name"] == "<init>" and m["path"] else m["name"]]
    found = [m for m in parsed["methods"] if key(m)[-len(want):] == want]
    if args.line:
        found = [m for m in found if args.line in (m["startLine"], m["nameLine"])]
        if not found:
            raise Refused(f"no declaration of `{args.function}` starts on line {args.line} of {rel}.")
    if not found:
        raise Refused(f"no method named `{args.function}` found in {rel} (a method is `method` or `Class.method`).")
    if len(found) > 1:
        where = ", ".join(str(m["nameLine"]) for m in found)
        raise Refused(f"`{args.function}` is declared {len(found)} times in {rel} (lines {where}, overloads?); "
                      f"pass --line.")
    return found[0]


def java_span(lines, nl, text, full, rel, args, blocks):
    if args.client_span:
        raise Refused("client spans (--client) are not supported for Java; the Java agent already traces "
                      "the database and queue clients it supports. Wrap the calling method without --client.")
    m = java_locate(text, rel, args)
    if m["name"] == "<init>":
        raise Refused(f"`{args.function}` is a constructor; wrap a method instead (a span around object "
                      f"construction says little a caller's span does not).")
    if not m["body"]:
        what = "an interface method" if m["owner"] in ("INTERFACE", "ANNOTATION_TYPE") else "abstract (or native)"
        raise Refused(f"`{args.function}` is {what} and has no body; an annotation there makes no span. "
                      f"Wrap the class's own implementation instead.")
    if any(a.split(".")[-1] == "WithSpan" for a in m["annotations"]):
        raise Refused(f"`{args.function}` already has a @WithSpan annotation, so it already has a span.")
    if not m["ownLine"]:
        raise Refused(f"`{args.function}` starts on a line that has other code before it (line "
                      f"{m['startLine']}); put the declaration on its own line first (an insert-only edit "
                      f"can't split a line).")
    at = m["startLine"] - 1
    if any(e == at - 1 for _, _, e in blocks):
        raise Refused(f"`{args.function}` already has an enrichment block above it.")
    indent = re.match(r"[ \t]*", lines[at]).group(0)
    block = [f"{indent}// otel-as-code: enrich begin {args.id}{nl}",
             f'{indent}@{JAVA_WITH_SPAN}("{args.span_name}"){nl}',
             f"{indent}// otel-as-code: enrich end {args.id}{nl}"]
    notes = ["note: the OpenTelemetry Java agent makes this span (it records an exception the method throws, "
             "with the error status); without -javaagent the annotation does nothing. The span's "
             f"instrumentation scope is the agent's annotation support, not `{args.tracer_name}`."]
    return lines[:at] + block + lines[at:], notes


# --- business metrics: an instrument near the top of the file, one line at the call site --------

def confirmed_metric(context_path, name):
    """The confirmed businessAttrs entry for `name`, or Refused. Only what the user approved in
    /otel-business-attrs may be emitted; a name that is not in the cache is never invented here."""
    try:
        doc = json.loads(read(context_path))
    except (OSError, ValueError) as e:
        raise Refused(f"can't read the context cache {context_path} ({e}); run /otel-business-attrs first.")
    attrs = doc.get("businessAttrs") if isinstance(doc, dict) else None
    for a in attrs or []:
        if isinstance(a, dict) and a.get("name") == name:
            if a.get("confirmed") is not True:
                raise Refused(f"`{name}` is in the cache but not confirmed; confirm it in /otel-business-attrs first.")
            if a.get("kind") not in METRIC_KINDS:
                raise Refused(f"`{name}` is a {a.get('kind')!r}, not a counter, histogram or gauge; "
                              f"only those are emitted from code.")
            return a
    raise Refused(f"`{name}` is not a confirmed business attribute in {context_path}; "
                  f"confirm it in /otel-business-attrs first. Nothing written.")


def metric_id(name):
    return METRIC_PREFIX + slug(name)[-(60 - len(METRIC_PREFIX)):].strip("-")


def metric_var(lang, name, taken):
    """A variable name for the instrument, from the metric's last segment (more when taken)."""
    segs = [x for x in re.split(r"[./]+", name) if x]
    for n in range(1, len(segs) + 1):
        words = [w for seg in segs[-n:] for w in re.split(r"[^A-Za-z0-9]+", seg) if w]
        var = ("_otel_" + "_".join(w.lower() for w in words) if lang == "py"
               else "otel" + "".join(w[:1].upper() + w[1:] for w in words))
        if not re.search(rf"(?<![\w$]){re.escape(var)}(?![\w$])", taken):
            return var
    raise Refused(f"can't find a free variable name for `{name}` in this file.")


def js_value_ok(expr):
    depth = 0
    for i, c in js_code(expr):
        if c in "([{":
            depth += 1
        elif c in ")]}":
            depth -= 1
            if depth < 0:
                return False
        elif c == ";" and depth == 0:
            return False
    return depth == 0 and bool(expr.strip())


def check_value(lang, args, kind):
    v = args.value
    if v is None:
        if kind == "counter":
            return "1"
        raise Refused(f"a {kind} needs --value: the expression to record at the call site.")
    if "\n" in v or "\r" in v or len(v) > 200 or "otel-as-code:" in v:
        raise Refused("--value must be one short expression on one line.")
    if lang == "py":
        try:
            ast.parse(v, mode="eval")
        except SyntaxError:
            raise Refused(f"--value {v!r} is not one Python expression.")
    elif lang == "go":
        if not go_value_ok(v):
            raise Refused(f"--value {v!r} is not one Go expression.")
    elif lang == "java":
        if not js_value_ok(v):          # same brackets, strings and comments as JavaScript
            raise Refused(f"--value {v!r} is not one Java expression.")
    elif not js_value_ok(v):
        raise Refused(f"--value {v!r} is not one JavaScript expression.")
    return v.strip()


def record_call(lang, var, kind, value):
    method = {"counter": "add", "histogram": "record", "gauge": "set" if lang == "py" else "record"}[kind]
    return f"{var}.{method}({value})" + ("" if lang == "py" else ";")


def py_metric_site(lines, text, rel, args, blocks):
    """(insertion line index, indent) for the call-site line in a Python function."""
    tree, fn = py_locate(text, rel, args)
    stmts = []

    def walk(node):
        for field in ("body", "orelse", "finalbody"):
            for child in getattr(node, field, []) or []:
                if isinstance(child, ast.stmt):
                    stmts.append(child)
                    if not isinstance(child, (ast.FunctionDef, ast.AsyncFunctionDef, ast.ClassDef)):
                        walk(child)
        for handler in getattr(node, "handlers", []) or []:
            walk(handler)
        for case in getattr(node, "cases", []) or []:
            walk(case)
    walk(fn)
    if args.where == "before":
        hit = [st for st in stmts if st.lineno == args.at]
        if not hit:
            raise Refused(f"line {args.at} does not start a statement inside `{args.function}`.")
        st = hit[0]
        return st.lineno - 1, re.match(r"[ \t]*", lines[st.lineno - 1]).group(0), tree
    hit = [st for st in stmts if st.end_lineno == args.at]
    if not hit:
        raise Refused(f"line {args.at} does not end a statement inside `{args.function}`.")
    st = max(hit, key=lambda x: x.lineno)  # the innermost one: the statement written on that line
    if isinstance(st, (ast.Return, ast.Raise, ast.Break, ast.Continue)):
        raise Refused(f"line {args.at} is a {type(st).__name__.lower()}; a line after it would never run. "
                      f"Use --where before.")
    return st.end_lineno, re.match(r"[ \t]*", lines[st.lineno - 1]).group(0), tree


def js_metric_site(lines, text, rel, args, blocks):
    """(insertion line index, indent) for the call-site line in a JavaScript function."""
    decl, body_open, body_close, _, _ = js_locate(text, rel, args)
    line_of = lambda idx: text.count("\n", 0, idx) + 1
    first, last = line_of(body_open) + 1, line_of(body_close) - 1
    if not first <= args.at <= last:
        raise Refused(f"line {args.at} is not inside the body of `{args.function}` (lines {first} to {last}).")
    if not lines[args.at - 1].strip():
        raise Refused(f"line {args.at} is blank; name the line of the statement to put this next to.")
    stripped = lines[args.at - 1].strip()
    if args.where == "after" and re.match(r"(return|throw|break|continue)\b", stripped):
        raise Refused(f"line {args.at} is a {stripped.split()[0].rstrip(';')}; a line after it would never run. "
                      f"Use --where before.")
    if args.where == "before" and stripped[0] in "})]":
        raise Refused(f"line {args.at} closes a block; name the line of a statement (or use --where after "
                      f"the block's last statement).")
    if args.where == "after" and stripped.endswith("{"):
        raise Refused(f"line {args.at} opens a block; use --where before on the first line inside it, "
                      f"or name a line after the block.")
    idx = args.at - 1 if args.where == "before" else args.at
    offset = sum(len(ln) for ln in lines[:idx])
    # Our own blocks don't count: a span wrap opens a call at the top of the body and closes it at
    # the bottom, which would otherwise make every line of the function look bracketed.
    ours, pos = set(), 0
    in_block = {i for _, b, e in blocks for i in range(b, e + 1)}
    for n, ln in enumerate(lines):
        if n in in_block:
            ours.update(range(pos, pos + len(ln)))
        pos += len(ln)
    code = {i: c for i, c in js_code(text, body_open) if i not in ours}
    depth, prev = 0, ""
    for i in sorted(code):
        if i >= offset:
            break
        c = code[i]
        if c in "([":
            depth += 1
        elif c in ")]":
            depth -= 1
        if not c.isspace():
            prev = c
    nxt = next((code[i] for i in sorted(code) if i >= offset and not code[i].isspace()), "")
    in_code = any(i in code for i in range(offset, min(offset + len(lines[idx]) if idx < len(lines) else offset, len(text)))) \
        or not lines[idx].strip()
    if depth != 0 or not in_code or prev in "=+-*/%&|,.?:([<!~" or nxt in ".?:+*/%&|,=)]":
        raise Refused(f"line {args.at} ({args.where}) is in the middle of a statement, a string or a bracketed "
                      f"expression; name a line where a new statement can go.")
    return idx, re.match(r"[ \t]*", lines[args.at - 1]).group(0), None


def cmd_metric(args):
    full, rel = resolve(args.root, args.file)
    lang = lang_of(full)
    if not METRIC_NAME_RE.fullmatch(args.name):
        raise Refused(f"metric name {args.name!r} is not a valid instrument name.")
    if not SPAN_NAME_RE.fullmatch(args.meter_name):
        raise Refused(f"meter name {args.meter_name!r} must be plain letters, digits, dots, dashes or slashes.")
    context = args.context or os.path.join(args.root, ".claude", "otel-context.json")
    attr = confirmed_metric(context, args.name)
    kind, unit = attr["kind"], attr.get("unit")
    if unit is not None and not (isinstance(unit, str) and UNIT_RE.fullmatch(unit)):
        raise Refused(f"unit {unit!r} of `{args.name}` in the cache is not a plain unit string.")
    mid = metric_id(args.name)
    text = read(full)
    if re.search(r"generated by otel-as-code", text, re.I):
        raise Refused(f"{rel} is a file otel-as-code generated; enrich your own code, not the bootstrap.")
    lines, nl = split_lines(text)
    blocks = blocks_of(lines, rel)
    if any(bid == mid for bid, _, _ in blocks):
        raise Refused(f"{rel} already emits `{args.name}` (id {mid}).")
    user_text = outside_blocks(lines, blocks)
    ours = {"py": ("_otel_meter", "_otel_metrics"), "go": ("otelMetrics", "otelMetric"), "java": ()}.get(
        lang, ("otelMeter", "otelMetrics"))
    clash = [w for w in ours if re.search(rf"(?<![\w$]){re.escape(w)}(?![\w$])", user_text)]
    if clash:
        raise Refused(f"{rel} already uses the name `{clash[0]}`, which this enrichment would add.")
    before = check(lang, text, full, rel, args.root)
    if before:
        raise Refused(f"{rel} does not parse before the edit ({before}); nothing written.")
    value = check_value(lang, args, kind)
    inside = {i for _, b, e in blocks for i in range(b, e + 1)}
    if args.at - 1 in inside:
        raise Refused(f"line {args.at} is inside an existing enrichment block; name a line of your own code.")
    if lang == "go":
        out, seconds = go_metric(lines, nl, text, full, rel, args, blocks, kind, unit, value, mid)
    elif lang == "java":
        out, seconds = java_metric(lines, nl, text, rel, args, blocks, kind, unit, value, mid)
    else:
        out, seconds = other_metric(lines, nl, text, full, rel, args, blocks, kind, unit, value, mid, lang)
    new = "".join(out)
    after = check(lang, new, full, rel, args.root)
    if after:
        raise Refused(f"the edited {rel} would not parse ({after}); nothing written. "
                      f"Line {args.at} is not a place a new statement can go, or --value is not valid there.")
    sys.stdout.writelines(difflib.unified_diff(lines, out, f"a/{rel}", f"b/{rel}"))
    if lang == "java":
        print(f"note: the edit was checked by the Java parser only, not compiled: --value must be a number "
              f"(or a boxed one) in scope at line {args.at}. Build the project to confirm.")
        print("note: the instrument comes from GlobalOpenTelemetry, which the OpenTelemetry Java agent sets "
              "before your code runs; without -javaagent it records nothing.")
    if kind == "histogram" and not seconds:
        print(f"note: no bucket boundaries are set for unit {unit!r}, so the SDK's defaults apply "
              f"(0, 5, 10, 25, 50, 75, 100, 250, 500, 750, 1000, 2500, 5000, 7500, 10000). If the values "
              f"are much smaller or larger than that, the quantiles will be coarse.")
    note = dependency_note(lang, full, args.root, (GO_OTEL, GO_OTEL_METRIC), java_api=True)
    if note:
        print(note)
    what = f"{kind} `{args.name}` in `{args.function}` in {rel} (id {mid})"
    if args.dry_run:
        print(f"dry run: would emit {what}")
        return 1
    write_atomically(full, new)
    print(f"OK: emits {what}")
    return 0


def go_metric(lines, nl, text, full, rel, args, blocks, kind, unit, value, mid):
    """(edited lines, seconds?) for one Go metric: a per-file meter block, one package-level
    instrument, and the call at the site."""
    site, indent, ctx = go_metric_site(lines, text, rel, args, blocks)
    meter = go_meter_var(full)
    package = go_package_text(full)
    if re.search(rf"(?<![\w.]){re.escape(meter)}(?!\w)", package):
        raise Refused(f"another file of this package already uses the name `{meter}`, which this enrichment "
                      f"would add to {rel}.")
    if not any(bid == METER_ID for bid, _, _ in blocks) and \
            re.search(rf"(?<![\w.]){re.escape(meter)}(?!\w)", outside_blocks(lines, blocks)):
        raise Refused(f"{rel} already uses the name `{meter}`, which this enrichment would add.")
    var = metric_var("go", args.name, text + "\n" + package)
    if kind == "counter" and value == "1":
        amount = "1"
    else:
        amount = f"float64({value})"
    method = "Add" if kind == "counter" else "Record"
    call = [f"{indent}// otel-as-code: enrich begin {mid}{nl}",
            f"{indent}{go_fmt_statement(f'{var}.{method}({ctx}, {amount})')}{nl}",
            f"{indent}// otel-as-code: enrich end {mid}{nl}"]
    seconds = kind == "histogram" and unit == "s"
    opts = ([f'otelMetric.WithUnit("{unit}")'] if unit else []) + \
           ([f"otelMetric.WithExplicitBucketBoundaries({SECONDS_BOUNDS})"] if seconds else [])
    creator = {"counter": "Float64Counter", "histogram": "Float64Histogram", "gauge": "Float64Gauge"}[kind]
    make = f'var {var}, _ = {meter}.{creator}("{args.name}"{"".join(", " + o for o in opts)})'
    instrument = [f"// otel-as-code: enrich begin {mid}{nl}", make + nl, nl, f"// otel-as-code: enrich end {mid}{nl}"]
    meter_blocks = [(b, e) for bid, b, e in blocks if bid == METER_ID]
    if meter_blocks:
        top_at = meter_blocks[-1][1] + 1                # after the meter's var block
        if top_at > site:
            raise Refused(f"can't place the instrument above line {args.at} in {rel}.")
        return lines[:top_at] + instrument + lines[top_at:site] + call + lines[site:], seconds
    # Go wants every import before any other declaration, and the tracer block (an import, then a
    # var) may already be here. So the meter is two blocks with one id: its imports go ahead of the
    # tracer block, its var (and the instruments) after it. Removal deletes every block of an id.
    tracer_block = next(((b, e) for bid, b, e in blocks if bid == TRACER_ID), None)
    if tracer_block:
        imp_at, var_at = tracer_block[0], tracer_block[1] + 1
    else:
        imp_at = go_tracer_line(text)
        if imp_at < len(lines) and not lines[imp_at].strip():
            imp_at += 1
        imp_at = var_at = shared_line(imp_at, blocks)
    if var_at > site:
        raise Refused(f"can't place the instrument above line {args.at} in {rel}.")
    imports = [f"// otel-as-code: enrich begin {METER_ID}{nl}",
               f'import otelMetrics "{GO_OTEL}"{nl}',
               f'import otelMetric "{GO_OTEL_METRIC}"{nl}', nl,
               f"// otel-as-code: enrich end {METER_ID}{nl}"]
    # The type names otelMetric, so its import is used even by a counter with no unit.
    var_block = [f"// otel-as-code: enrich begin {METER_ID}{nl}",
                 f'var {meter} otelMetric.Meter = otelMetrics.Meter("{args.meter_name}"){nl}', nl,
                 f"// otel-as-code: enrich end {METER_ID}{nl}"]
    return (lines[:imp_at] + imports + lines[imp_at:var_at] + var_block + instrument + lines[var_at:site]
            + call + lines[site:]), seconds


def java_metric(lines, nl, text, rel, args, blocks, kind, unit, value, mid):
    """(edited lines, seconds?) for one Java metric: a static final instrument field above the
    closing brace of the method's top-level class, and the call at the site. The field names its
    types in full, so the file's imports are untouched; there is no meter block (GlobalOpenTelemetry
    returns the same meter for the same name)."""
    m = java_locate(text, rel, args)
    if not m["body"]:
        raise Refused(f"`{args.function}` has no body to record in.")
    top = m.get("top") or {}
    if top.get("kind") in ("INTERFACE", "ANNOTATION_TYPE"):
        raise Refused(f"`{args.function}` is in a top-level interface, where a private static field can't go; "
                      f"record from a class.")
    if not top.get("closeOwn"):
        raise Refused(f"the closing brace of {rel}'s top-level class (line {top.get('close')}) shares its line "
                      f"with other code; put it on its own line first (an insert-only edit can't split a line).")
    stmts = m.get("stmts") or []
    if args.where == "before":
        hit = [st for st in stmts if st[0] == args.at and st[2]]
    else:
        hit = [st for st in stmts if st[1] == args.at and st[3]]
    if not hit:
        inside = any(st[0] <= args.at <= st[1] for st in stmts)
        raise Refused(f"line {args.at} {'does not start' if args.where == 'before' else 'does not end'} a statement "
                      f"of its own in a block of `{args.function}`"
                      + (" (it is inside one, or shares its line)" if inside else "") +
                      f"; name the first (--where before) or last (--where after) line of a statement in the "
                      f"method's body.")
    st = hit[-1] if args.where == "after" else hit[0]
    if args.where == "after" and st[4] in JAVA_NO_AFTER:
        raise Refused(f"line {args.at} ends a {st[4].lower()} statement; a line after it would never run. "
                      f"Use --where before.")
    if args.where == "before" and st[4] == "CONSTRUCTOR_CALL":
        raise Refused(f"line {args.at} is the constructor's super(...) or this(...) call, which must come first; "
                      f"use --where after.")
    site = st[0] - 1 if args.where == "before" else st[1]
    indent = re.match(r"[ \t]*", lines[st[0] - 1]).group(0)
    var = metric_var("java", args.name, text)
    method = {"counter": "add", "histogram": "record", "gauge": "set"}[kind]
    call = [f"{indent}// otel-as-code: enrich begin {mid}{nl}",
            f"{indent}{var}.{method}({value});{nl}",
            f"{indent}// otel-as-code: enrich end {mid}{nl}"]
    seconds = kind == "histogram" and unit == "s"
    api = "io.opentelemetry.api.metrics."
    if kind == "counter" and value == "1":
        typ, build = "LongCounter", f'counterBuilder("{args.name}")'
    elif kind == "counter":
        typ, build = "DoubleCounter", f'counterBuilder("{args.name}").ofDoubles()'
    elif kind == "histogram":
        typ, build = "DoubleHistogram", f'histogramBuilder("{args.name}")'
    else:
        typ, build = "DoubleGauge", f'gaugeBuilder("{args.name}")'
    if unit:
        build += f'.setUnit("{unit}")'
    if seconds:     # Arrays.asList, not List.of: the agent runs on Java 8; doubles, so it is a List<Double>
        bounds = ", ".join(b if "." in b else b + ".0" for b in SECONDS_BOUNDS.split(", "))
        build += f".setExplicitBucketBoundariesAdvice(java.util.Arrays.asList({bounds}))"
    close = top["close"] - 1
    member = top.get("member") or 0
    if member and member - 1 < close:
        findent = re.match(r"[ \t]*", lines[member - 1]).group(0)
    else:
        findent = re.match(r"[ \t]*", lines[close]).group(0) + "    "
    field = [f"{findent}// otel-as-code: enrich begin {mid}{nl}",
             f"{findent}private static final {api}{typ} {var} ={nl}",
             f'{findent}    io.opentelemetry.api.GlobalOpenTelemetry.getMeter("{args.meter_name}").{build}.build();{nl}',
             f"{findent}// otel-as-code: enrich end {mid}{nl}"]
    if site > close:
        raise Refused(f"line {args.at} is below the top-level class's closing brace.")
    return lines[:site] + call + lines[site:close] + field + lines[close:], seconds


def other_metric(lines, nl, text, full, rel, args, blocks, kind, unit, value, mid, lang):
    """(edited lines, seconds?) for one JavaScript, TypeScript or Python metric."""
    site, indent, tree = (py_metric_site if lang == "py" else js_metric_site)(lines, text, rel, args, blocks)
    var = metric_var(lang, args.name, text)
    c = "#" if lang == "py" else "//"
    call = [f"{indent}{c} otel-as-code: enrich begin {mid}{nl}",
            f"{indent}{record_call(lang, var, kind, value)}{nl}",
            f"{indent}{c} otel-as-code: enrich end {mid}{nl}"]
    creator = {"counter": "counter", "histogram": "histogram", "gauge": "gauge"}[kind]
    seconds = kind == "histogram" and unit == "s"
    if lang == "py":
        opts = (f', unit="{unit}"' if unit else "") + \
               (f", explicit_bucket_boundaries_advisory=[{SECONDS_BOUNDS}]" if seconds else "")
        make = f'{var} = _otel_meter.create_{creator}("{args.name}"{opts})'
    else:
        fields = ([f"unit: '{unit}'"] if unit else []) + \
                 ([f"advice: {{ explicitBucketBoundaries: [{SECONDS_BOUNDS}] }}"] if seconds else [])
        opts = f", {{ {', '.join(fields)} }}" if fields else ""
        make = f"const {var} = otelMeter.create{creator.capitalize()}('{args.name}'{opts});"
    instrument = [f"{c} otel-as-code: enrich begin {mid}{nl}", make + nl, f"{c} otel-as-code: enrich end {mid}{nl}"]
    meter_block = next(((b, e) for bid, b, e in blocks if bid == METER_ID), None)
    if meter_block:
        top_at, top = meter_block[1] + 1, instrument
    else:
        top_at = shared_line(py_top_line(tree) if lang == "py" else js_tracer_line(lines), blocks)
        if lang == "py":
            meter = ["from opentelemetry import metrics as _otel_metrics" + nl,
                     f'_otel_meter = _otel_metrics.get_meter("{args.meter_name}")' + nl]
        elif js_is_esm(text, full):
            meter = ["import { metrics as otelMetrics } from '@opentelemetry/api';" + nl,
                     f"const otelMeter = otelMetrics.getMeter('{args.meter_name}');" + nl]
        else:
            meter = ["const { metrics: otelMetrics } = require('@opentelemetry/api');" + nl,
                     f"const otelMeter = otelMetrics.getMeter('{args.meter_name}');" + nl]
        top = [f"{c} otel-as-code: enrich begin {METER_ID}{nl}"] + meter + [f"{c} otel-as-code: enrich end {METER_ID}{nl}"] + instrument
    if top_at > site:
        raise Refused(f"can't place the instrument above line {args.at} in {rel}.")
    return lines[:top_at] + top + lines[top_at:site] + call + lines[site:], seconds


# --- dependency note ----------------------------------------------------------------------------

def dependency_note(lang, full, root, go_modules=(GO_OTEL,), java_api=False):
    base = os.path.realpath(root)
    d = os.path.dirname(full)
    while True:
        if lang == "js" and os.path.isfile(os.path.join(d, "package.json")):
            try:
                pj = json.loads(read(os.path.join(d, "package.json")))
            except (OSError, ValueError):
                return None
            if "@opentelemetry/api" in (pj.get("dependencies") or {}):
                return None
            return (f"dependency: add \"@opentelemetry/api\" to dependencies in "
                    f"{os.path.relpath(os.path.join(d, 'package.json'), base)} (the code now imports it directly).")
        if lang == "py":
            manifests = [f for f in ("requirements.txt", "pyproject.toml", "setup.py", "Pipfile") if
                         os.path.isfile(os.path.join(d, f))]
            if manifests:
                if any(re.search(r"opentelemetry[-_](?:api|sdk)", read(os.path.join(d, f))) for f in manifests):
                    return None
                return (f"dependency: add \"opentelemetry-api\" to {os.path.relpath(os.path.join(d, manifests[0]), base)} "
                        f"(the code now imports it directly).")
        if lang == "go" and os.path.isfile(os.path.join(d, "go.mod")):
            gomod = read(os.path.join(d, "go.mod"))
            missing = [m for m in go_modules
                       if not re.search(r"(?m)^\s*(?:require\s+)?" + re.escape(m) + r"\s+v\d", gomod)]
            if not missing:
                return None
            rel_dir = os.path.relpath(d, base)
            return (f"dependency: run `go get {' '.join(missing)}` in "
                    f"{'the project root' if rel_dir == '.' else rel_dir} (the code now imports "
                    f"{'it' if len(missing) == 1 else 'them'} directly).")
        if lang == "java":
            if java_api:
                artifact, pattern = JAVA_API, r"opentelemetry-api(?![\w-])"
                version = (f"{JAVA_API_VERSION} or older: the agent bridges the API only up to the version it is "
                           f"built on, {JAVA_API_VERSION} for agent {JAVA_AGENT_VERSION}")
                why = ("compile scope, not provided: the app loads it at run time, and the agent does not supply "
                       "it; the code now uses its metrics API")
            else:
                artifact, pattern = JAVA_ANNOTATIONS, re.escape(JAVA_ANNOTATIONS.split(":")[1])
                version, why = "the same version as your OpenTelemetry Java agent", "the code now uses its @WithSpan annotation"
            manifests = [f for f in ("pom.xml", "build.gradle.kts", "build.gradle") if os.path.isfile(os.path.join(d, f))]
            if manifests:
                if any(re.search(pattern, read(os.path.join(d, f))) for f in manifests):
                    return None
                return (f"dependency: add {artifact} ({version}) to "
                        f"{os.path.relpath(os.path.join(d, manifests[0]), base)} ({why}).")
        if d == base or os.path.dirname(d) == d:
            if lang == "java":
                return (f"dependency: no pom.xml or build.gradle found; put {artifact} ({version}) on the "
                        f"compile classpath ({why}).")
            return None
        d = os.path.dirname(d)


# --- commands -----------------------------------------------------------------------------------

def slug(s):
    return re.sub(r"-+", "-", re.sub(r"[^a-z0-9]+", "-", s.lower())).strip("-")[:60]


def cmd_span(args):
    full, rel = resolve(args.root, args.file)
    lang = lang_of(full)
    if not SPAN_NAME_RE.fullmatch(args.span_name):
        raise Refused(f"span name {args.span_name!r} must be plain letters, digits, dots, dashes or slashes.")
    if not SPAN_NAME_RE.fullmatch(args.tracer_name):
        raise Refused(f"tracer name {args.tracer_name!r} must be plain letters, digits, dots, dashes or slashes.")
    args.id = args.id or slug(args.span_name)
    if not ID_RE.fullmatch(args.id) or args.id in SHARED_IDS or args.id.startswith((METRIC_PREFIX, CLIENT_PREFIX)):
        raise Refused(f"id {args.id!r} must be lowercase letters, digits and dashes, and not one of the reserved "
                      f"ids ({', '.join(SHARED_IDS)}, {METRIC_PREFIX}*, {CLIENT_PREFIX}*); pass --id.")
    args.client_span, client_notes = None, []
    if args.client and lang == "go":
        raise Refused("client spans (--client) are not supported for Go yet; wrap the calling function "
                      "without --client, or use the client's own instrumentation package.")
    if args.client and lang == "java":
        raise Refused("client spans (--client) are not supported for Java; the Java agent already traces "
                      "the database and queue clients it supports. Wrap the calling method without --client.")
    if args.client:
        kind, key, system, client_notes = client_span_options(args, lang)
        args.client_span = (kind, key, system)
    elif args.signal or args.system or args.kind:
        raise Refused("--signal, --system and --kind describe a client span; pass --client <library> with them.")
    text = read(full)
    if GENERATED_RE.search(text):
        raise Refused(f"{rel} is a file otel-as-code generated; enrich your own code, not the bootstrap.")
    lines, nl = split_lines(text)
    blocks = blocks_of(lines, rel)
    if any(bid == args.id for bid, _, _ in blocks):
        raise Refused(f"{rel} already has an enrichment with id `{args.id}`.")
    ours = {"py": PY_OURS, "go": GO_OURS, "java": ()}.get(lang, JS_OURS)
    clash = [w for w in ours if re.search(rf"(?<![\w$]){re.escape(w)}(?![\w$])", outside_blocks(lines, blocks))]
    if clash:
        raise Refused(f"{rel} already uses the name `{clash[0]}`, which this enrichment would add.")
    before = check(lang, text, full, rel, args.root)
    if before:
        raise Refused(f"{rel} does not parse before the edit ({before}); nothing written.")
    out, notes = {"py": py_span, "go": go_span, "java": java_span}.get(lang, js_span)(lines, nl, text, full, rel, args, blocks)
    new = "".join(out)
    after = check(lang, new, full, rel, args.root)
    if after:
        raise Refused(f"the edited {rel} would not parse ({after}); nothing written. "
                      f"This function's shape is not one this command can wrap.")
    sys.stdout.writelines(difflib.unified_diff(lines, out, f"a/{rel}", f"b/{rel}"))
    for note in notes + client_notes + [dependency_note(lang, full, args.root)]:
        if note:
            print(note)
    if args.dry_run:
        print(f"dry run: would add span `{args.span_name}` around `{args.function}` in {rel} (id {args.id})")
        return 1
    write_atomically(full, new)
    print(f"OK: added span `{args.span_name}` around `{args.function}` in {rel} (id {args.id})")
    return 0


def defined_names(block_lines, lang):
    """Names the given enrichment lines define, for the leftover-use check on removal."""
    names = []
    if lang == "java":          # an annotation defines no name; a metric defines its instrument field
        return sorted({n for line in block_lines for n in re.findall(r"\b(otel\w+)\s*=\s*$", line)})
    for line in block_lines:
        if lang == "py":
            names += re.findall(r"^\s*(\w+)\s*=", line) + re.findall(r"\bimport\s+\w+\s+as\s+(\w+)", line)
        elif lang == "go":
            names += re.findall(r"^\s*(?:var|import)\s+(otel\w+)\b", line)
            lhs = line.split(":=", 1)[0] if ":=" in line else ""
            names += re.findall(r"\b(otel\w+)\b", lhs)
        else:
            names += re.findall(r"\bconst\s+(\w+)\s*=", line)
            for group in re.findall(r"\b(?:const|import)\s*\{([^}]*)\}", line):
                names += [re.split(r":|\bas\b", part)[-1].strip() for part in group.split(",") if part.strip()]
            names += re.findall(r"\((otel\w*)\)\s*=>", line) + re.findall(r"catch\s*\((\w+)\)", line)
    return sorted(set(names))


def enriched_files(root, only=None):
    base = os.path.realpath(root)
    if only:
        full, rel = resolve(root, only)
        return [(full, rel)]
    out = []
    for d, dirs, files in os.walk(base):
        dirs[:] = sorted(x for x in dirs if x not in SKIP_DIRS)
        for f in sorted(files):
            if os.path.splitext(f)[1].lower() in JS_EXTS + TS_EXTS + PY_EXTS + GO_EXTS + JAVA_EXTS or f == "requirements.txt":
                full = os.path.join(d, f)
                # A symlink could point outside the project (or at a dependency); writes follow
                # links, so only a real file whose real path is under the root is ever touched.
                real = os.path.realpath(full)
                if os.path.islink(full) or not real.startswith(base + os.sep):
                    continue
                try:
                    if "otel-as-code: enrich begin" in read(full):
                        out.append((full, os.path.relpath(full, base)))
                except (OSError, UnicodeDecodeError):
                    continue
    return out


def cmd_list(args):
    n = 0
    for full, rel in enriched_files(args.root):
        lines, _ = split_lines(read(full))
        seen = set()
        for bid, b, _ in blocks_of(lines, rel):
            if bid not in seen:
                seen.add(bid)
                print(f"{rel}:{b + 1}  {bid}")
                n += bid not in SHARED_IDS
    if not n:
        print("no enrichment found")
    return 0


# A hand-written call: `getMeter(` / `getTracer(` in JavaScript and Java, `get_meter(` / `get_tracer(` in
# Python, as a call (a word boundary before, an opening parenthesis after), with its first
# argument when that is a plain string.
HANDWRITTEN_RE = {
    "js": re.compile(r"""\bget(Meter|Tracer)\s*\(\s*(?:(['"`])([^'"`]*)\2)?"""),
    "py": re.compile(r"""\bget_(meter|tracer)\s*\(\s*(?:(['"])([^'"]*)\2)?"""),
    # Go: otel.Tracer( / otel.Meter( (or a provider's tp.Tracer(), under any import name).
    "go": re.compile(r"""\b[A-Za-z_]\w*\.(Meter|Tracer)\s*\(\s*(?:(["`])([^"`]*)\2)?"""),
    # Java: getMeter( / getTracer( (GlobalOpenTelemetry, an OpenTelemetry instance) and the
    # meterBuilder( / tracerBuilder( form.
    "java": re.compile(r"""\b(?:get(Meter|Tracer)|(meter|tracer)Builder)\s*\(\s*(?:(")([^"]*)\3)?"""),
}


def handwritten_sites(sdir, base):
    """[(rel, line, kind, name or None)] for every hand-written meter or tracer under sdir."""
    out = []
    for lang, files in (("js", js_sources(sdir)), ("py", py_sources(sdir)), ("go", go_sources(sdir)),
                        ("java", java_sources(sdir))):
        for full, text in files:
            if GENERATED_RE.search("".join(text.splitlines(keepends=True)[:3])):
                continue
            rel = os.path.relpath(full, base)
            lines, _ = split_lines(text)
            inside = {i for _, b, e in blocks_of(lines, rel) for i in range(b, e + 1)}
            for i, line in enumerate(lines):
                code = line.lstrip()
                if i in inside or code.startswith(("#",) if lang == "py" else ("//", "/*", "*")):
                    continue
                for m in HANDWRITTEN_RE[lang].finditer(line):
                    if lang == "java":
                        out.append((rel, i + 1, (m.group(1) or m.group(2)).lower(), m.group(4)))
                    else:
                        out.append((rel, i + 1, m.group(1).lower(), m.group(3)))
    return sorted(out, key=lambda site: (site[0], site[1]))


def cmd_handwritten(args):
    base, sdir = service_dir(args)
    sites = handwritten_sites(sdir, base)
    if args.json:
        print(json.dumps([{"file": f, "line": n, "kind": k, "name": name} for f, n, k, name in sites], indent=2))
        return 0
    for f, n, k, name in sites:
        print(f"{f}:{n}  {k}" + (f" {name}" if name is not None else ""))
    if not sites:
        print("no hand-written meter or tracer found")
    return 0


def cmd_remove(args):
    want = set(args.id or [])
    if want & set(SHARED_IDS):
        raise Refused(f"{', '.join(SHARED_IDS)} are removed with a file's last span or metric, not on their own.")
    plan, removed_ids = [], set()
    for full, rel in enriched_files(args.root, args.file):
        text = read(full)
        lines, _ = split_lines(text)
        blocks = blocks_of(lines, rel)
        gone = [b for b in blocks if b[0] not in SHARED_IDS and (not want or b[0] in want)]
        if not gone:
            continue
        kept = [b for b in blocks if b[0] not in SHARED_IDS and b not in gone]
        # The tracer goes with the file's last span, the meter with its last metric.
        if not [b for b in kept if not b[0].startswith(METRIC_PREFIX)]:
            gone += [b for b in blocks if b[0] == TRACER_ID]
        if not [b for b in kept if b[0].startswith(METRIC_PREFIX)]:
            gone += [b for b in blocks if b[0] == METER_ID]
        drop = {i for _, b, e in gone for i in range(b, e + 1)}
        new = "".join(line for i, line in enumerate(lines) if i not in drop)
        if lines and len(lines) - 1 in drop and not lines[-1].endswith(("\n", "\r")):
            # A block appended to a file that had no final newline (see appended()).
            new = re.sub(r"\r?\n\Z", "", new)
        lang = "txt" if full.endswith(".txt") else lang_of(full)
        # A line the user wrote later may use a name a removed block defined (otelSpan, an
        # instrument variable): removing the block would break that line at run time.
        names = [] if lang == "txt" else defined_names([lines[i] for i in sorted(drop)], lang)
        in_block = {i for _, b, e in blocks for i in range(b, e + 1)}
        for n, line in enumerate(lines):
            if n in in_block:
                continue
            used = [w for w in names if re.search(rf"(?<![\w$]){re.escape(w)}(?![\w$])", line)]
            if used:
                raise Refused(f"{rel}:{n + 1} still uses `{used[0]}`, which the enrichment defines; removing it "
                              f"would break that line. Nothing removed: delete or change that line first.")
        bad = check(lang, new, full, rel, args.root)
        if bad:
            raise Refused(f"removing the enrichment from {rel} would leave a file that does not parse ({bad}); "
                          f"nothing removed. The code around a block was changed: remove that block by hand.")
        ids = sorted({b[0] for b in gone if b[0] not in SHARED_IDS})
        removed_ids.update(ids)
        plan.append((full, rel, new, ids))
    missing = want - removed_ids
    if missing:
        raise Refused(f"no enrichment with id {', '.join(sorted(missing))} found; nothing removed.")
    if not plan:
        print("OK: no enrichment found; nothing to remove")
        return 0
    for _, rel, _, ids in plan:
        print(f"{'would remove' if args.dry_run else 'removed'}: {', '.join(ids)} from {rel}")
    if args.dry_run:
        return 1
    for full, _, new, _ in plan:
        write_atomically(full, new)
    print(f"OK: removed {sum(len(p[3]) for p in plan)} enrichment(s) from {len(plan)} file(s)")
    return 0


# --- database and queue clients: who covers what --------------------------------------------------
# Exactly one client span per call is the rule. So: a client an instrumentation package covers is
# never wrapped by hand (two spans per query); a driver under an ORM that is instrumented is left
# alone for the same reason; and a client the table does not know is "not checked", never "no
# package exists".

def load_coverage():
    with open(COVERAGE_FILE, encoding="utf-8") as f:
        return json.load(f)


def norm(name):
    return re.sub(r"[-_.]+", "-", name).lower()


def service_dir(args):
    base = os.path.realpath(args.root)
    full = os.path.realpath(os.path.join(base, args.service_root or "."))
    if not (full == base or full.startswith(base + os.sep)) or not os.path.isdir(full):
        raise Refused(f"--service-root {args.service_root} is not a directory under {base}.")
    return base, full


REQ_LINE_RE = re.compile(r"^\s*([A-Za-z0-9][A-Za-z0-9._-]*)\s*(?:\[[^\]]*\])?\s*([^;#]*)")


def py_requirements(sdir):
    """({normalised name: version spec}, [manifest file names read]) from requirements.txt and
    pyproject.toml in the service directory. A poetry dependency's spec is None: its constraint
    syntax (^, ~) is not read, so its version is not compared."""
    found, read_from = {}, []

    def take(spec_line):
        m = REQ_LINE_RE.match(spec_line)
        if m and not spec_line.lstrip().startswith(("-", "#")) and "://" not in spec_line:
            found.setdefault(norm(m.group(1)), m.group(2).strip())
    req = os.path.join(sdir, "requirements.txt")
    if os.path.isfile(req):
        read_from.append("requirements.txt")
        for line in read(req).splitlines():
            take(line)
    pp = os.path.join(sdir, "pyproject.toml")
    if os.path.isfile(pp):
        read_from.append("pyproject.toml")
        text = read(pp)
        try:
            import tomllib
            data = tomllib.loads(text)
            for dep in (data.get("project") or {}).get("dependencies") or []:
                take(dep)
            for name in ((data.get("tool") or {}).get("poetry") or {}).get("dependencies") or {}:
                found.setdefault(norm(name), None)
        except ImportError:      # Python < 3.11: the quoted requirement strings, and poetry's keys
            for block in re.findall(r"(?ms)^\s*dependencies\s*=\s*\[(.*?)\]", text):
                for dep in re.findall(r"""["']([^"']+)["']""", block):
                    take(dep)
            for block in re.findall(r"(?ms)^\[tool\.poetry\.dependencies\]\s*$(.*?)(?=^\[|\Z)", text):
                for name in re.findall(r"(?m)^\s*([A-Za-z0-9][A-Za-z0-9._-]*)\s*=", block):
                    found.setdefault(norm(name), None)
        except ValueError as e:
            raise Refused(f"pyproject.toml does not parse ({e}); nothing checked.")
    return found, read_from


def source_files(sdir, exts):
    for d, dirs, files in os.walk(sdir):
        dirs[:] = sorted(x for x in dirs if x not in SKIP_DIRS)
        for f in sorted(files):
            if f.endswith(exts) and not os.path.islink(os.path.join(d, f)):
                try:
                    yield os.path.join(d, f), read(os.path.join(d, f))
                except (OSError, UnicodeDecodeError):
                    continue


def py_sources(sdir):
    return source_files(sdir, PY_EXTS)


def js_sources(sdir):
    return source_files(sdir, JS_EXTS + TS_EXTS)


def go_sources(sdir):
    """Go files, not tests: a _test.go file's tracer is the test's, not the service's."""
    return ((f, t) for f, t in source_files(sdir, GO_EXTS) if not f.endswith("_test.go"))


def java_sources(sdir):
    """Java files, not tests: one under a src/test directory is the build's test code (the Maven and
    Gradle layout), as a _test.go file is for Go."""
    return ((f, t) for f, t in source_files(sdir, JAVA_EXTS)
            if f"{os.sep}src{os.sep}test{os.sep}" not in os.sep + os.path.relpath(f, sdir))


def release(version):
    """The release numbers of a version, `2.1.0rc1` -> (2, 1, 0); None if it has none."""
    m = re.match(r"\s*(\d+(?:\.\d+)*)", version)
    return tuple(int(x) for x in m.group(1).split(".")) if m else None


def padded(a, b):
    n = max(len(a), len(b))
    return a + (0,) * (n - len(a)), b + (0,) * (n - len(b))


def upper_bound(spec):
    """The highest versions a specifier allows, as (release, allows_it_itself), or None when
    nothing caps it. Only the clauses that cap from above count (<, <=, ==, ~=)."""
    best = None
    for clause in filter(None, (c.strip() for c in spec.split(","))):
        m = re.match(r"(<=|<|===|==|~=)\s*(\S+)$", clause)
        if not m or not release(m.group(2)):
            continue
        op, ver = m.groups()
        rel = release(ver)
        if op == "~=":       # ~=2.0.3 is <2.1, ~=3.25 is <4
            cap = (rel[:-2] + (rel[-2] + 1,), False) if len(rel) > 1 else None
        elif op in ("==", "===") and ver.endswith(".*"):
            cap = (rel[:-1] + (rel[-1] + 1,), False)
        else:
            cap = (rel, op != "<")
        if cap is None:
            continue
        if best is None:
            best = cap
            continue
        new, old = padded(cap[0], best[0])
        if new < old or (new == old and not cap[1]):
            best = cap
    return best


def allows_past(app_spec, supported):
    """The supported range's upper bound as text when the app's requirement allows a version above
    it (the instrumentor does nothing there), else None. Lower bounds are not compared."""
    top = upper_bound(supported)
    if top is None:
        return None
    mine = upper_bound(app_spec)
    if mine is not None:
        a, s = padded(mine[0], top[0])
        if a < s or (a == s and not (mine[1] and not top[1])):
            return None
    return ".".join(map(str, top[0]))


def py_clients(sdir):
    cov = load_coverage()["python"]
    reqs, read_from = py_requirements(sdir)
    if not read_from:
        raise Refused(f"no requirements.txt or pyproject.toml in {sdir}, so its clients can't be read.")
    sources = list(py_sources(sdir))
    rows = []
    for row in cov["packages"]:
        if row.get("stdlib"):
            pat = re.compile(rf"(?m)^[ \t]*(?:import|from)[ \t]+{re.escape(row['stdlib'])}\b")
            used = any(pat.search(t) for _, t in sources if not GENERATED_RE.search(t))
        else:
            used = any(norm(c) in reqs for c in row["clients"])
        if not used:
            continue
        installed = norm(row["package"]) in reqs
        where = [os.path.relpath(p, sdir) for p, t in sources if re.search(rf"\b{row['class']}\b", t)]
        rows.append(dict(row, installed=installed, where=where))
    present = {r["label"] for r in rows}
    out = []
    for r in rows:
        layer = next((top for top, under in cov["layers"].items() if top in present and r["label"] in under), None)
        if r["installed"] and r["where"]:
            status, detail = "enabled", f"{r['package']} is installed and turned on in {r['where'][0]}"
        elif layer:
            status, detail = "layered", (f"queries go through {layer}, which is the one to instrument; "
                                         f"turning on both would give two spans per query")
        elif r["installed"]:
            status, detail = "turn-on", f"{r['package']} is installed but nothing turns it on"
        elif r["where"]:
            status, detail = "install", f"{r['where'][0]} turns {r['package']} on, but it is not a declared dependency"
        else:
            status, detail = "install", f"{r['package']} exists and is not installed"
        # A version the package does not instrument: it logs a warning and makes no spans, so
        # "enabled" would be false. Read from the requirement only; a lock file is not checked.
        base = status
        past = next(((c, reqs[c], top) for c in map(norm, r["clients"]) if reqs.get(c) is not None
                     for top in [allows_past(reqs[c], r["instruments"].get(c, ""))] if top), None)
        if past and status != "layered":
            c, spec, top = past
            have = {"enabled": "it is turned on", "install": "it is not installed yet",
                    "turn-on": "it is installed but nothing turns it on"}[status]
            status, detail = "pin", (f"{r['package']} instruments {c} {r['instruments'][c]} only, and the "
                                     f"requirement `{c}{spec}` allows {top} and later, where it makes no "
                                     f"spans: pin `{c}<{top}` ({have})")
        out.append({"client": r["label"], "signal": r["signal"], "status": status, "detail": detail,
                    "package": r["package"], "turned_on": bool(r["where"]), "base": base})
    return out, read_from + ["imports"]


def node_installed(sdir, base, pkg):
    """The version of pkg found in a node_modules at or above the service directory (or nested
    under the bundle), or None."""
    d = sdir
    while True:
        for sub in (("node_modules",), ("node_modules", "@opentelemetry", "auto-instrumentations-node", "node_modules")):
            pj = os.path.join(d, *sub, *pkg.split("/"), "package.json")
            if os.path.isfile(pj):
                try:
                    return json.loads(read(pj)).get("version") or "?"
                except (OSError, ValueError):
                    return "?"
        if d == base or os.path.dirname(d) == d:
            return None
        d = os.path.dirname(d)


def node_clients(sdir, base, bootstrap_text):
    cov = load_coverage()["nodejs"]
    pj = os.path.join(sdir, "package.json")
    if not os.path.isfile(pj):
        raise Refused(f"no package.json in {sdir}, so its clients can't be read.")
    try:
        deps = json.loads(read(pj)).get("dependencies") or {}
    except ValueError as e:
        raise Refused(f"package.json does not parse ({e}); nothing checked.")
    loads_bundle = bool(bootstrap_text) and "getNodeAutoInstrumentations" in bootstrap_text
    out = []
    for name in sorted(deps):
        if name in cov["bundle"]:
            pkg = cov["bundle"][name]
            version = node_installed(sdir, base, pkg)
            off = bool(bootstrap_text) and re.search(
                rf"""['"]{re.escape(pkg)}['"]\s*:\s*\{{[^}}]*enabled\s*:\s*false""", bootstrap_text)
            if off:
                status, detail = "disabled", f"{pkg} covers it, but the bootstrap turns that package off"
            elif not loads_bundle:
                status, detail = "not-checked", (f"{pkg} covers it when the bootstrap loads {cov['bundlePackage']}; "
                                                 f"no bootstrap that does was given")
            elif version:
                status, detail = "covered", f"{pkg} {version} is installed and loaded by the bootstrap"
            else:
                status, detail = "not-checked", (f"{pkg} covers it, but it is not in node_modules here "
                                                 f"(run the install, then check again)")
            out.append({"client": name, "signal": "", "status": status, "detail": detail, "package": pkg})
        elif name in cov["manual"]:
            pkg = cov["manual"][name]
            out.append({"client": name, "signal": "", "status": "manual", "package": pkg,
                        "detail": f"{pkg} instruments it; this command does not set that up yet, "
                                  f"and must not wrap it by hand"})
    # A client with no package: a dependency, or a Node built-in the code imports.
    sources = None
    for name, spec in sorted(cov["none"].items()):
        if spec.get("builtin"):
            if sources is None:
                sources = [t for _, t in js_sources(sdir) if not GENERATED_RE.search(t)]
            used = any(re.search(rf"""['"]{re.escape(name)}['"]""", t) for t in sources)
        else:
            used = name in deps
        if used:
            out.append({"client": name, "signal": spec["signal"], "status": "wrap", "package": "",
                        "detail": "no instrumentation package covers it; a client span around the "
                                  "function of yours that makes the call does"})
    return out, ["package.json dependencies", "imports of Node built-ins"]


def service_language(args, sdir):
    if args.language:
        return args.language
    has = lambda *names: any(os.path.isfile(os.path.join(sdir, f)) for f in names)
    if has("requirements.txt", "pyproject.toml"):
        return "python"
    if has("package.json"):
        return "nodejs"
    raise Refused(f"no package.json, requirements.txt or pyproject.toml in {sdir}, so its clients can't be read.")


def clients_of(args):
    base, sdir = service_dir(args)
    boot = None
    if args.bootstrap:
        boot = read(resolve(args.root, args.bootstrap)[0])
    if service_language(args, sdir) == "nodejs":
        return "nodejs", node_clients(sdir, base, boot)
    return "python", py_clients(sdir)


def cmd_clients(args):
    lang, (rows, read_from) = clients_of(args)
    if args.json:
        print(json.dumps({"language": lang, "read": read_from, "clients": rows}, indent=2))
        return 0
    print(f"database and queue clients ({lang}; read: {', '.join(read_from)}):")
    for r in rows:
        print(f"  {r['client']:<24} {r['status']:<12} {r['detail']}")
    if not rows:
        print("  none of the clients in the coverage table are used here")
    print("Only the clients in scripts/client-coverage.json are recognised. Any other database or queue "
          "client is not checked.")
    return 0


def appended(lines, block, nl):
    """lines + block at the end of a file. A file with no final newline gets one to end its last
    line, and the block then ends without one: that is how removal knows to take it back out."""
    if lines and not lines[-1].endswith(("\n", "\r")):
        return lines[:-1] + [lines[-1] + nl] + block[:-1] + [block[-1].rstrip("\r\n")]
    return lines + block


def cmd_client(args):
    """Turn on one Python instrumentation package: a block at the end of the generated bootstrap,
    and the requirement in requirements.txt (or a `dependency:` line for another manifest)."""
    base, sdir = service_dir(args)
    if service_language(args, sdir) != "python":
        raise Refused("turning a package on is for Python services; in Node.js the bootstrap's bundle "
                      "already loads every package it has. Run `enrich.py clients` to see what is covered.")
    rows, _ = py_clients(sdir)
    row = next((r for r in rows if r["client"] == norm(args.name)), None)
    if row is None:
        raise Refused(f"`{args.name}` is not a client this service uses that the coverage table knows; "
                      f"run `enrich.py clients` for the list.")
    if row["base"] not in ("install", "turn-on") or row["status"] == "layered":
        raise Refused(f"`{row['client']}`: {row['detail']}. Nothing to add.")
    spec = next(r for r in load_coverage()["python"]["packages"] if r["label"] == row["client"])
    bid = CLIENT_PREFIX + slug(row["client"])
    full, rel = resolve(args.root, args.bootstrap)
    if lang_of(full) != "py":
        raise Refused(f"{rel} is not a Python file.")
    text = read(full)
    lines, nl = split_lines(text)
    enable = [f"from {spec['module']} import {spec['class']}", f"{spec['class']}().instrument()"]
    if not GENERATED_RE.search(text):
        raise Refused(f"{rel} is not a bootstrap otel-as-code generated, so it is not edited. To turn "
                      f"{spec['package']} on yourself, add after the providers are set: {'; '.join(enable)}")
    blocks_of(lines, rel)
    before = check_python(text, rel)
    if before:
        raise Refused(f"{rel} does not parse before the edit ({before}); nothing written.")
    block = [f"# otel-as-code: enrich begin {bid}{nl}",
             f"try:{nl}",
             f"    {enable[0]}{nl}",
             f"    {enable[1]}{nl}",
             f"except ImportError:  # {spec['package']} is not installed: the service still starts{nl}",
             f"    import logging{nl}",
             f'    logging.getLogger("otel-as-code").warning("{spec["package"]} is not installed: no {row["client"]} spans"){nl}',
             f"# otel-as-code: enrich end {bid}{nl}"]
    out = appended(lines, block, nl)
    new = "".join(out)
    after = check_python(new, rel)
    if after:
        raise Refused(f"the edited {rel} would not parse ({after}); nothing written.")
    # "install" with the instrumentor already turned on: only the requirement is missing.
    edits = [] if row["turned_on"] else [(full, rel, lines, out, new)]
    notes = []
    if row["status"] == "pin":
        notes.append(f"pin: {row['detail'].rsplit(' (', 1)[0]}.")
    if row["base"] == "install":
        reqs, _ = py_requirements(sdir)
        pin = next((v for k, v in sorted(reqs.items()) if k.startswith("opentelemetry-instrumentation") and v), "")
        requirement = spec["package"] + pin
        req = os.path.join(sdir, "requirements.txt")
        if os.path.isfile(req) and not os.path.islink(req):
            rrel = os.path.relpath(req, base)
            rlines, rnl = split_lines(read(req))
            blocks_of(rlines, rrel)
            rblock = [f"# otel-as-code: enrich begin {bid}{rnl}", requirement + rnl,
                      f"# otel-as-code: enrich end {bid}{rnl}"]
            redited = appended(rlines, rblock, rnl)
            edits.insert(0, (req, rrel, rlines, redited, "".join(redited)))
            if not pin:
                notes.append(f"note: no other opentelemetry-instrumentation package is pinned in {rrel}, so "
                             f"{spec['package']} is added without a version; pin it to the same release as "
                             f"opentelemetry-instrumentation.")
        else:
            manifest = os.path.join(sdir, "requirements.txt" if os.path.isfile(req) else "pyproject.toml")
            notes.append(f'dependency: add "{requirement}" to the dependencies in '
                         f"{os.path.relpath(manifest, base)} (the bootstrap now imports it).")
    for _, erel, old, edited, _ in edits:
        sys.stdout.writelines(difflib.unified_diff(old, edited, f"a/{erel}", f"b/{erel}"))
    for note in notes:
        print(note)
    what = f"{spec['package']} for `{row['client']}` in {rel} (id {bid})"
    if args.dry_run:
        print(f"dry run: would turn on {what}")
        return 1
    for efull, _, _, _, enew in edits:
        write_atomically(efull, enew)
    print(f"OK: turned on {what}")
    return 0


SPAN_KINDS = {"client": 2, "producer": 3, "consumer": 4}     # the API's SpanKind values
SYSTEM_RE = re.compile(r"^[a-z0-9][a-z0-9_.]{0,39}$")


def client_span_options(args, lang):
    """(kind, attribute key, system, notes) for `span --client`, or Refused when a package covers
    the client: a hand-made span on top of the package's own would be the second one per call."""
    cov = load_coverage()["nodejs" if lang == "js" else "python"]
    name = args.client if lang == "js" else norm(args.client)
    if lang == "js":
        covered = cov["bundle"].get(name) or cov["manual"].get(name)
    else:
        covered = next((r["package"] for r in cov["packages"] if name == r["label"] or name in r["clients"]), None)
    if covered:
        raise Refused(f"`{args.client}` is covered by {covered}; a span around the call as well would make two "
                      f"client spans per call. Run `enrich.py clients` to see how to turn the package on.")
    known = cov["none"].get(name)
    signal, system, notes = args.signal, args.system, []
    if known:
        signal, system = signal or known["signal"], system or known["system"]
    else:
        if not (signal and system):
            raise Refused(f"`{args.client}` is not in the coverage table, so whether a package covers it is not "
                          f"checked. If you have checked that none does, pass --signal db|messaging and --system "
                          f"<the system's name, e.g. sqlite>.")
        notes.append(f"note: `{args.client}` is not in the coverage table; that no instrumentation package covers "
                     f"it was not checked here.")
    if not SYSTEM_RE.fullmatch(system):
        raise Refused(f"--system {system!r} must be a lowercase system name such as sqlite or rabbitmq.")
    if signal == "db":
        if args.kind not in (None, "client"):
            raise Refused("a database call is a client span; drop --kind.")
        return "client", "db.system.name", system, notes
    if args.kind not in ("producer", "consumer"):
        raise Refused("for a queue, pass --kind producer (the function sends) or --kind consumer (it "
                      "handles a message).")
    return args.kind, "messaging.system", system, notes


def main(argv=None):
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = p.add_subparsers(dest="cmd", required=True)
    s = sub.add_parser("span")
    s.add_argument("--file", required=True)
    s.add_argument("--function", required=True)
    s.add_argument("--span-name", required=True)
    s.add_argument("--tracer-name", required=True)
    s.add_argument("--line", type=int)
    s.add_argument("--id")
    s.add_argument("--dry-run", action="store_true")
    s.add_argument("--client")
    s.add_argument("--signal", choices=["db", "messaging"])
    s.add_argument("--system")
    s.add_argument("--kind", choices=sorted(SPAN_KINDS))
    cs = sub.add_parser("clients")
    cs.add_argument("--json", action="store_true")
    c = sub.add_parser("client")
    c.add_argument("--name", required=True)
    c.add_argument("--dry-run", action="store_true")
    for x in (cs, c):
        x.add_argument("--service-root", default=".")
        x.add_argument("--language", choices=["nodejs", "python"])
    cs.add_argument("--bootstrap")
    c.add_argument("--bootstrap", required=True)
    m = sub.add_parser("metric")
    m.add_argument("--file", required=True)
    m.add_argument("--function", required=True)
    m.add_argument("--line", type=int)
    m.add_argument("--at", type=int, required=True)
    m.add_argument("--where", choices=["before", "after"], required=True)
    m.add_argument("--name", required=True)
    m.add_argument("--value")
    m.add_argument("--meter-name", required=True)
    m.add_argument("--context")
    m.add_argument("--dry-run", action="store_true")
    r = sub.add_parser("remove")
    r.add_argument("--id", action="append")
    r.add_argument("--file")
    r.add_argument("--dry-run", action="store_true")
    ls = sub.add_parser("list")
    hw = sub.add_parser("handwritten")
    hw.add_argument("--service-root", default=".")
    hw.add_argument("--json", action="store_true")
    for x in (s, m, r, ls, cs, c, hw):
        x.add_argument("--root", default=".")
    args = p.parse_args(argv)
    try:
        return {"span": cmd_span, "metric": cmd_metric, "remove": cmd_remove, "list": cmd_list,
                "clients": cmd_clients, "client": cmd_client, "handwritten": cmd_handwritten}[args.cmd](args)
    except Refused as e:
        print(f"REFUSED: {e}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main())
