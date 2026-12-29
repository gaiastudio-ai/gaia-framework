"""Plugin for pytest, loaded by qa-test-runner.sh with -p.

The project's own pytest call runs as it is written, so that pytest itself decides about
its folder, settings, conftest.py files and which tests it collects. Of these tests only
those of the files in GAIA_PYTEST_FILES (one path per line) are run.

GAIA_PYTEST_RESULT gets one line per test, "ok N NAME", "ok N NAME # skip REASON" or
"not ok N NAME", before them "note TEXT" for what the reader should know, and "end" as the
last line. With --collect-only it gets "holds PATH" for each file with a test.
"""
import os
import re

import pytest

FILES = os.environ["GAIA_PYTEST_FILES"].split("\n")
RESULT = os.environ["GAIA_PYTEST_RESULT"]
WANTED = {os.path.realpath(path): path for path in FILES}
notes = []
kept = []
root = []
left_early = []
results = {}


def one_line(text):
    return re.sub(r"[\x00-\x1f\x7f]", " ", str(text)).replace("#", "(#)")


def wanted(item):
    return WANTED.get(os.path.realpath(str(getattr(item, "path", None) or item.fspath)))


def name_of(nodeid):
    """tests/test_a.py::TestA::test_b[x::y] as TestA.test_b[x::y]"""
    name, bracket, parameters = nodeid.split("::", 1)[-1].partition("[")
    return name.replace("::", ".") + bracket + parameters


@pytest.hookimpl(hookwrapper=True, tryfirst=True)
def pytest_load_initial_conftests(early_config):
    # A coverage report would change the checkout, and a limit for the whole project does
    # not fit one file. pytest-cov starts only when this option is set.
    root[:] = [str(getattr(early_config, "rootpath", None) or early_config.rootdir)]
    options = early_config.known_args_namespace
    if getattr(options, "cov_source", None):
        options.cov_source = None
        notes.append("coverage is turned off for this run")
    yield


@pytest.hookimpl(hookwrapper=True, tryfirst=True)
def pytest_collection_modifyitems(config, items):
    before = [item.nodeid for item in items if wanted(item)]
    yield
    kept[:] = [item for item in items if wanted(item)]
    left = {item.nodeid for item in kept}
    out = [name_of(nodeid) for nodeid in before if nodeid not in left]
    if out:
        notes.append("the project's own settings leave out " + ", ".join(out))
    others = [item for item in items if not wanted(item)]
    if others:
        config.hook.pytest_deselected(items=others)
    items[:] = kept


def reason_of(report):
    text = report.longrepr[2] if isinstance(report.longrepr, tuple) else report.longrepr
    return re.sub("^Skipped: ", "", str(text))


def pytest_collectreport(report):
    if report.failed:
        results[report.nodeid] = ("bad", "%s could not be loaded, and the project's own call stops there" % report.nodeid, "")
        return
    path = WANTED.get(os.path.realpath(os.path.join(root[0], report.nodeid)))
    if report.skipped and path:
        left_early.append(path)
        results[report.nodeid] = ("skip", "the whole file", reason_of(report))


def pytest_runtest_logreport(report):
    state, why = "", ""
    if report.failed:
        state = "bad"
    elif report.skipped and hasattr(report, "wasxfail"):
        state, why = "skip", "known to fail: " + re.sub("^reason: ", "", str(report.wasxfail))
    elif report.skipped:
        state, why = "skip", reason_of(report)
    elif report.when == "call" and report.passed:
        state = "ok"
    rank = ["", "ok", "skip", "bad"]
    if rank.index(state) > rank.index(results.get(report.nodeid, ("",))[0]):
        results[report.nodeid] = (state, name_of(report.nodeid), why)


@pytest.hookimpl(trylast=True)
def pytest_sessionfinish(session):
    # A helper process of pytest-xdist; the first process has the results of all.
    if hasattr(session.config, "workerinput"):
        return
    lines = ["note " + one_line(note) for note in notes]
    if session.config.option.collectonly:
        # After an error nobody can say what the other files hold.
        if any(state == "bad" for state, name, why in results.values()):
            return
        lines += sorted({"holds " + path for path in [wanted(item) for item in kept] + left_early})
    else:
        for item in kept:
            results.setdefault(item.nodeid, ("bad", name_of(item.nodeid) + " did not run to its end", ""))
        for number, (state, name, why) in enumerate(results.values(), 1):
            line = "%s %d %s" % ("not ok" if state == "bad" else "ok", number, one_line(name))
            lines.append(line + " # skip " + (one_line(why) or "(no text)") if state == "skip" else line)
    with open(RESULT, "w", encoding="utf-8", errors="replace") as handle:
        handle.write("\n".join(lines + ["end"]) + "\n")
