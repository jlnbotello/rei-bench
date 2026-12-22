"""Score one SWE-bench task the way SWE-bench does: in a fresh container, by each listed test.

Runs INSIDE the task's image (Python 3.6+), after the agent has finished:

    python swe_eval.py <task.json> <patch file> <output.json>

The harness used to run the FAIL_TO_PASS node ids alone, with -x, and read only the exit code. Four
of the 50 Verified Mini tasks were unwinnable that way, even with the upstream fix applied:
  - a test that passes inside its file but fails alone (sphinx-9229: another test sets sys.path);
  - a Django FAIL_TO_PASS named by its docstring, with no "(module.Class)" to derive the module
    from, so the WHOLE suite ran and its locale failures sank the task (django-12209);
  - a node id cut at a space when the task data was built (sphinx-8265: "test_unparse[(1,");
  - a linkcheck test that needs the internet, which the agent's offline container lacks (7985).
So: apply the patch and the test patch, run the test FILES the test patch touches, and decide from
the status of every FAIL_TO_PASS and PASS_TO_PASS test. This container may be online: the agent is
done, so nothing it could look up changes the result.
"""
import io
import json
import os
import re
import subprocess
import sys

PY = "/opt/miniconda3/envs/testbed/bin/python"
TEST_DIRS = ("tests/", "test/", "testing/")


def split_patch(patch):
    """One chunk per file, keyed by its path."""
    # Python 3.6 (the Django images) cannot re.split on a zero-width match, so slice by offsets.
    text = patch or ""
    starts = [m.start() for m in re.finditer(r"(?m)^diff --git ", text)]
    out = []
    for i, start in enumerate(starts):
        chunk = text[start:starts[i + 1] if i + 1 < len(starts) else len(text)]
        m = re.match(r"diff --git a/(\S+) b/", chunk)
        if m:
            out.append((m.group(1), chunk))
    return out


# The images default to an ASCII locale, under which Django's unicode tests fail whatever the patch
# says. SWE-bench's own Django evaluation exports a UTF-8 locale for the same reason.
ENV = dict(os.environ, LANG="C.UTF-8", LC_ALL="C.UTF-8", PYTHONIOENCODING="utf-8")


def run(cmd, stdin=None):
    p = subprocess.run(cmd, input=stdin.encode("utf-8") if stdin is not None else None,
                       stdout=subprocess.PIPE, stderr=subprocess.STDOUT, cwd="/testbed", env=ENV)
    return p.returncode, p.stdout.decode("utf-8", "replace")


def read(path):
    with io.open(path, encoding="utf-8") as f:
        return f.read()


def apply_patch(patch):
    """Apply each file on its own: one unappliable chunk must not discard the rest.

    The agent's diff carries files it never meant as the fix (build output, pickles) and changes the
    image had already made to setup.py/tox.ini, which are in the working tree and so do not apply
    again. Its edits under the test directories are dropped, as the harness always did, so the
    official test patch lands on clean files."""
    report = {"applied": [], "already": [], "skipped": [], "failed": []}
    for path, chunk in split_patch(patch):
        if path.startswith(TEST_DIRS) or "GIT binary patch" in chunk or "\nBinary files " in chunk:
            report["skipped"].append(path)
            continue
        if run(["git", "apply", "--whitespace=nowarn", "-"], chunk)[0] == 0:
            report["applied"].append(path)
        elif run(["git", "apply", "--reverse", "--check", "-"], chunk)[0] == 0:
            report["already"].append(path)
        else:
            report["failed"].append(path)
    return report


def django_labels(test_patch):
    labels = []
    for path, _ in split_patch(test_patch):
        if path.startswith("tests/") and path.endswith(".py"):
            label = path[len("tests/"):-len(".py")].replace("/", ".")
            if label.endswith(".__init__"):
                label = label[: -len(".__init__")]
            if label not in labels:
                labels.append(label)
    return labels


DJANGO_LINE = re.compile(r"^(.+?) \.\.\. (ok|FAIL|ERROR|skipped.*|expected failure|unexpected success)\s*$")
DJANGO_BLOCK = re.compile(r"^(FAIL|ERROR): (.+?)(?: \[.*)?$")


def django_statuses(log):
    """Status per test, keyed as SWE-bench names them: "name (module.Class)", or the first line of the
    docstring when the test has one (verbosity 2 prints that instead)."""
    st = {}
    for line in log.splitlines():
        m = DJANGO_LINE.match(line)
        if m:
            s = m.group(2)
            st[m.group(1)] = "PASSED" if s == "ok" else "SKIPPED" if s.startswith("skipped") else (
                "PASSED" if s == "expected failure" else "FAILED")
    # A subTest failure is reported in the summary, and the progress line may still say "ok".
    for line in log.splitlines():
        m = DJANGO_BLOCK.match(line)
        if m and m.group(2) in st:
            st[m.group(2)] = "FAILED"
    return st


PYTEST_LINE = re.compile(r"^(PASSED|FAILED|ERROR|SKIPPED|XFAIL|XPASS) (.+?)(?: - .*)?$")


def pytest_statuses(log):
    st = {}
    for line in log.splitlines():
        m = PYTEST_LINE.match(line)
        if m and "::" in m.group(2):
            s = m.group(1)
            st[m.group(2).strip()] = "PASSED" if s in ("PASSED", "XFAIL") else "SKIPPED" if s == "SKIPPED" else "FAILED"
    return st


def status_of(name, st):
    if name in st:
        return st[name]
    # An id cut at a space in the task data ("test_unparse[(1,") stands for every case it prefixes.
    if name.count("[") > name.count("]"):
        hits = [v for k, v in st.items() if k.startswith(name)]
        if hits:
            return "PASSED" if all(v == "PASSED" for v in hits) else "FAILED"
    return "MISSING"


def main():
    task = json.loads(read(sys.argv[1]))
    patch = read(sys.argv[2])
    out_path = sys.argv[3]
    run(["git", "checkout", "-q", "HEAD", "--"] + [d for d in TEST_DIRS if run(["test", "-d", d])[0] == 0])
    applied = apply_patch(patch)
    tp = run(["git", "apply", "--whitespace=nowarn", "-"], task["testPatch"])
    if task["repo"] == "django/django":
        labels = django_labels(task["testPatch"])
        code, log = run([PY, "tests/runtests.py", "--verbosity", "2", "--parallel", "1"] + labels)
        st = django_statuses(log)
    else:
        files = [p for p, _ in split_patch(task["testPatch"]) if p.startswith("tests/") and p.endswith(".py")
                 and p.split("/")[-1].startswith("test_")]
        code, log = run([PY, "-m", "pytest", "-rA", "-p", "no:cacheprovider", "-o", "addopts="] + files)
        st = pytest_statuses(log)
    f2p = {t: status_of(t, st) for t in task["failToPass"]}
    p2p = {t: status_of(t, st) for t in task.get("passToPass", [])}
    f2p_ok = bool(f2p) and all(v == "PASSED" for v in f2p.values())
    p2p_bad = {k: v for k, v in p2p.items() if v not in ("PASSED", "SKIPPED")}
    result = {
        "resolved": f2p_ok and not p2p_bad and tp[0] == 0,
        "failToPassOk": f2p_ok,
        "failToPass": f2p,
        "passToPassFailed": p2p_bad,
        "passToPassTotal": len(p2p),
        "testPatchApplied": tp[0] == 0,
        "patch": applied,
        "testsRunExit": code,
        "logTail": log[-6000:],
    }
    with io.open(out_path, "w", encoding="utf-8") as f:
        f.write(json.dumps(result, indent=1, ensure_ascii=False))
    print("RESOLVED" if result["resolved"] else "NOT RESOLVED",
          "f2p=%d/%d" % (sum(v == "PASSED" for v in f2p.values()), len(f2p)),
          "p2p_failed=%d/%d" % (len(p2p_bad), len(p2p)))


if __name__ == "__main__":
    main()
