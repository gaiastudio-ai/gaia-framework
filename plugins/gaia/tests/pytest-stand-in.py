"""A small stand-in for pytest, for tests on hosts without it.

Written after the public source of pytest 8.4 (findpaths.py, config, main.py, terminal.py):
start folder, settings file and root, border of the conftest.py files, addopts, testpaths,
--ignore, --deselect, -k, collect_ignore, python_files, the import of two files under one
name, --collect-only, -m, --doctest-modules, the end after a usage error, and the hooks that
the plugin of qa-test-runner.sh uses. It imports and runs the tests. Of pytest-cov it has
only the options and the report it leaves behind, of pytest-xdist 3.6 the hooks of one
worker and its first process (-n) and the groups in names (--dist), and with --lint an item
for each file, as plugins of linters make one. Each test has the reports of its setup, its
call and its teardown: without a call after a setup that did not pass, and none after
pytest.exit.
STAND_IN_ROOT=7 takes the root as pytest 7.4 does.
"""
import ast, configparser, doctest, fnmatch, glob, importlib.util, inspect, os, re, shlex, sys, traceback, unittest
from pathlib import Path
from types import SimpleNamespace as Space


class Function(Space):
    """An item of a test function."""


class Skipped(BaseException):
    pass


class XFailed(BaseException):
    pass


class Exit(BaseException):
    pass


def skip(reason="", allow_module_level=False):
    raise Skipped(reason)


def xfail(reason=""):
    raise XFailed(reason)


def exit(reason="", returncode=None):
    raise Exit(2 if returncode is None else returncode)


class Mark:
    def __init__(self, name, args=(), kwargs=None):
        self.name, self.args, self.kwargs = name, args, kwargs or {}

    def __call__(self, *args, **kwargs):
        if len(args) == 1 and not kwargs and (inspect.isfunction(args[0]) or inspect.isclass(args[0])):
            args[0].pytestmark = list(vars(args[0]).get("pytestmark", [])) + [self]
            return args[0]
        return Mark(self.name, args, kwargs)


class Marks:
    def __getattr__(self, name):
        return Mark(name)


mark = Marks()


def fixture(function):
    function.is_fixture = True
    return function


def hookimpl(hookwrapper=False, tryfirst=False, trylast=False, optionalhook=False):
    def set_options(function):
        function.hookwrapper = hookwrapper
        return function
    return set_options


NAMES = ["pytest.ini", ".pytest.ini", "pyproject.toml", "tox.ini", "setup.cfg"]


def settings(path):
    if path.suffix == ".toml":
        # Only texts and lists of texts; tomllib came with Python 3.11.
        section = re.search(r"^\[tool\.pytest\.ini_options\]\n(.*?)(?=^\[|\Z)", path.read_text(), re.M | re.S)
        values = re.findall(r'^(\w+) = (""".*?"""|\[.*?\]|".*?")$', section.group(1), re.M | re.S) if section else []
        return {name: ast.literal_eval(value) for name, value in values} if section else None
    parser = configparser.ConfigParser(interpolation=None, strict=False)
    parser.read(path)
    section = "tool:pytest" if path.name == "setup.cfg" else "pytest"
    if section in parser:
        return dict(parser[section])
    return {} if path.name in ("pytest.ini", ".pytest.ini") else None


def locate(folders):
    first = None
    for folder in folders:
        for base in (folder, *folder.parents):
            for name in NAMES:
                path = base / name
                if path.is_file():
                    if name == "pyproject.toml" and first is None:
                        first = path
                    found = settings(path)
                    if found is not None:
                        return base, path, found
    if first and os.environ.get("STAND_IN_ROOT") != "7":
        return first.parent, first, {}
    return None, None, {}


def common(paths):
    return Path(os.path.commonpath([str(path) for path in paths]))


def words(value):
    return value if isinstance(value, list) else shlex.split(value or "", comments=False)


class Stop(Exception):
    pass


class Run:
    def __init__(self, arguments):
        self.start = Path.cwd()
        self.option = Space(collectonly=False, cov_source=None, quiet=0, ignore=[], deselect=[], keyword="", mark="", workers="", dist="", doctest=False, lint=False, ini={}, config="", root="", border="", plugins=[], files=[])
        self.parse(arguments)
        self.find_root()
        extra = words(self.settings.get("addopts"))
        self.option.files, given = [], self.option.files
        self.parse(extra)
        self.option.files += given
        self.border = self.start / self.option.border if self.option.border else (self.ini.parent if self.ini else self.root)
        self.border = self.border.resolve()
        self.conftests, self.modules, self.reports = {}, {}, []
        self.known_args_namespace, self.rootpath = self.option, self.root
        self.hook = Space(pytest_deselected=lambda items: None)
        self.plugins = [importlib.import_module(name) for name in self.option.plugins]

    def parse(self, arguments):
        option, rest = self.option, list(arguments)
        while rest:
            word = rest.pop(0)
            name, equal, value = word.partition("=")
            if name in ("-c", "-o", "-k", "-m", "-n", "--dist", "-p", "--ignore", "--deselect", "--confcutdir", "--rootdir", "--tb", "--maxfail") and not equal:
                value = rest.pop(0)
            if name == "-c": option.config = value
            elif name == "-o": option.ini.update([value.split("=", 1)])
            elif name == "-k": option.keyword = value
            elif name == "-m": option.mark = value
            elif name == "-n": option.workers = value
            elif name == "--dist": option.dist = value
            elif name == "--doctest-modules": option.doctest = True
            elif name == "--lint": option.lint = True
            elif name == "-p": option.plugins.append(value)
            elif name == "--ignore": option.ignore.append((self.start / value).resolve())
            elif name == "--ignore-glob": option.ignore.append(str(self.start / value))
            elif name == "--deselect": option.deselect.append(value)
            elif name == "--confcutdir": option.border = value
            elif name == "--rootdir": option.root = value
            elif name == "--cov": option.cov_source = [value or True]
            elif name == "--collect-only": option.collectonly = True
            elif name in ("-q", "--quiet"): option.quiet += 1
            elif word.startswith("-"):
                if name not in ("--tb", "--maxfail", "--import-mode", "--strict-markers", "--strict-config", "-ra", "-s", "-v") and not name.startswith("--cov-"):
                    raise Stop("unrecognized arguments: " + word)
                option.ini.setdefault(name, value)
            else: option.files.append(word)

    def find_root(self):
        folders = []
        for word in self.option.files:
            path = (self.start / word.split("::")[0]).resolve()
            if path.exists():
                folders.append(path if path.is_dir() else path.parent)
        if self.option.config:
            self.ini = (self.start / self.option.config).resolve()
            self.root, self.settings = self.ini.parent, settings(self.ini) or {}
        else:
            top = common(folders) if folders else self.start
            self.root, self.ini, self.settings = locate([top])
            if self.root is None:
                self.root = next((base for base in (top, *top.parents) if (base / "setup.py").is_file()), None)
                if self.root is None and folders and folders != [top]:
                    self.root, self.ini, self.settings = locate(folders)
                self.root = self.root or common([self.start, top])
        if self.option.root:
            self.root = (self.start / self.option.root).resolve()

    def load(self, path):
        folder, parts = path.parent, [path.stem]
        while (folder / "__init__.py").is_file():
            parts.insert(0, folder.name)
            folder = folder.parent
        name = ".".join(parts)
        if self.option.ini.get("--import-mode") == "importlib":
            name = str(path)
        elif "." in path.stem and path.name != "conftest.py":
            raise ImportError("No module named %r" % path.stem.split(".")[0])
        elif str(folder) not in sys.path:
            sys.path.insert(0, str(folder))
        if self.modules.setdefault(name, path) != path and path.name != "conftest.py":
            raise ImportError("import file mismatch: %s and %s" % (self.modules[name], path))
        spec = importlib.util.spec_from_file_location(name, path)
        module = sys.modules[name] = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        return module

    def conftests_of(self, folder):
        found = []
        for base in reversed((folder, *folder.parents)):
            path = base / "conftest.py"
            if base not in self.border.parents and path.is_file():
                if path not in self.conftests:
                    self.conftests[path] = self.load(path)
                found.append(self.conftests[path])
        return found

    def ignored(self, path):
        for rule in self.option.ignore:
            if rule == path or isinstance(rule, str) and fnmatch.fnmatch(str(path), rule):
                return True
        for module in self.conftests_of(path.parent):
            base = Path(module.__file__).parent
            if path in [(base / name).resolve() for name in getattr(module, "collect_ignore", [])]:
                return True
            if any(fnmatch.fnmatch(str(path), str(base / name)) for name in getattr(module, "collect_ignore_glob", [])):
                return True
        return False

    def is_test(self, path):
        patterns = words(self.settings.get("python_files")) or ["test_*.py", "*_test.py"]
        return any(fnmatch.fnmatch(path.name, pattern) for pattern in patterns)

    def walk(self, folder):
        for path in sorted(folder.iterdir()):
            if path.name.startswith(".") or path.name in ("node_modules", "venv", "build", "dist", "__pycache__") or self.ignored(path):
                continue
            if path.is_dir():
                yield from self.walk(path)
            elif path.suffix == ".py" and (self.option.doctest or self.option.lint or self.is_test(path)):
                yield path

    def node(self, path):
        return os.path.relpath(str(path), str(self.root)).replace(os.sep, "/")

    def collect(self):
        arguments = self.option.files
        if not arguments and self.start == self.root:
            for pattern in words(self.settings.get("testpaths")):
                arguments += sorted(glob.glob(pattern, recursive=True))
        paths = [(self.start / word).resolve() for word in arguments or ["."]]
        for path in paths:
            if not path.exists():
                raise Stop("file or directory not found: %s" % path)
            self.conftests_of(path if path.is_dir() else path.parent)
        files = []
        for path in paths:
            files += list(self.walk(path)) if path.is_dir() else [path]
        for path in dict.fromkeys(files):
            other = dict(path=path, marks=[], function=None)
            if self.option.lint:
                yield Space(nodeid=self.node(path) + "::lint", **other)
            if not (self.option.doctest or path in paths or self.is_test(path)):
                continue
            try:
                module = self.load(path)
            except Skipped as reason:
                yield Space(nodeid=self.node(path), failed=False, skipped=True, passed=False, longrepr=("x.py", 3, "Skipped: %s" % reason))
                continue
            except Exception:
                traceback.print_exc()
                yield Space(nodeid=self.node(path), failed=True, skipped=False, passed=False)
                continue
            for one in doctest.DocTestFinder().find(module) if self.option.doctest else []:
                if one.examples:
                    yield Space(nodeid=self.node(path) + "::" + one.name, **dict(other, function=one))
            if path not in paths and not self.is_test(path):
                continue
            marks = getattr(module, "pytestmark", [])
            yield from self.tests(path, module, self.node(path), marks if isinstance(marks, list) else [marks], None)

    def tests(self, path, holder, prefix, marks, owner):
        for name, thing in list(vars(holder).items()):
            thing = getattr(thing, "__func__", thing)
            own = marks + vars(thing).get("pytestmark", []) if hasattr(thing, "__dict__") else marks
            if inspect.isclass(thing) and name.startswith("Test"):
                yield from self.tests(path, thing, prefix + "::" + name, own, thing)
            elif inspect.isfunction(thing) and name.startswith("test"):
                values = next((one.args[1] for one in own if one.name == "parametrize"), None)
                for value in [None] if values is None else values:
                    known = {} if values is None else {next(one.args[0] for one in own if one.name == "parametrize"): value}
                    yield Function(nodeid="%s::%s%s" % (prefix, name, "" if values is None else "[%s]" % value), path=path, function=thing, marks=own, owner=owner, known=known, static=isinstance(vars(holder).get(name), staticmethod))

    def call(self, hook, inner=lambda: None, **named):
        waiting = []
        for plugin in self.plugins:
            function = getattr(plugin, hook, None)
            if not function:
                continue
            # As pluggy: a hook gets the arguments that it names.
            result = function(**{name: named[name] for name in inspect.signature(function).parameters})
            if getattr(function, "hookwrapper", False):
                waiting.append(result)
                next(result)
        inner()
        for generator in reversed(waiting):
            next(generator, None)

    def phases(self, item):
        """The reports of one item, phase by phase."""
        state = Space(known=None, arguments={}, open=[])
        passed = True
        for when, step in (("setup", self.set_up), ("call", self.run_test), ("teardown", self.tear_down)):
            if when == "call" and not passed:
                continue
            said = dict(passed=False, failed=False, skipped=False)
            said.update(self.outcome(step, item, state))
            passed = passed and said["passed"]
            yield Space(nodeid=item.nodeid, when=when, **said)

    def set_up(self, item, state):
        if not isinstance(item, Function):
            return
        for one in item.marks:
            conditions = [value for value in one.args if not isinstance(value, str)] + ([one.kwargs["condition"]] if "condition" in one.kwargs else [])
            reason = one.kwargs.get("reason") or next((value for value in one.args if isinstance(value, str)), "")
            if one.name == "skip" or one.name == "skipif" and any(conditions):
                raise Skipped(reason or "unconditional skip")
            if one.name == "xfail" and (not conditions or any(conditions)):
                state.known = reason
        if getattr(item.owner, "__unittest_skip__", False) and issubclass(item.owner, unittest.TestCase):
            raise Skipped(item.owner.__unittest_skip_why__)
        named = {}
        for scope in self.conftests_of(item.path.parent) + [sys.modules[item.function.__module__]]:
            named.update({name: thing for name, thing in vars(scope).items() if getattr(thing, "is_fixture", False)})
        for name in inspect.signature(item.function).parameters:
            if name in item.known:
                state.arguments[name] = item.known[name]
            elif name != "self":
                value = named[name]()
                if inspect.isgenerator(value):
                    state.open.append(value)
                    value = next(value)
                state.arguments[name] = value

    def run_test(self, item, state):
        if not isinstance(item, Function):
            if item.function and doctest.DocTestRunner().run(item.function).failed:
                raise AssertionError("doctest")
        elif item.owner and not item.static:
            item.function(item.owner(), **state.arguments)
        else:
            item.function(**state.arguments)

    def tear_down(self, item, state):
        for generator in reversed(state.open):
            next(generator, None)

    def outcome(self, step, item, state):
        try:
            step(item, state)
        except (Skipped, unittest.SkipTest) as reason:
            return dict(skipped=True, longrepr=("x.py", 3, "Skipped: %s" % reason))
        except XFailed as reason:
            return dict(skipped=True, longrepr="", wasxfail="reason: %s" % reason)
        except Exception:
            traceback.print_exc()
            return dict(failed=True) if state.known is None else dict(skipped=True, longrepr="", wasxfail=state.known)
        return dict(passed=True)

    def report(self, hook, report):
        """What a worker of pytest-xdist sees, the first process sees too."""
        self.call(hook, report=report)
        if self.first:
            worker, self.plugins = self.plugins, self.first
            self.call(hook, report=report)
            self.plugins = worker

    def finish(self, status):
        if self.first:
            self.workerinput, self.workeroutput = {}, {}
            self.call("pytest_sessionfinish", session=Space(config=self), exitstatus=status)
            del self.workerinput
            self.plugins = self.first
            self.call("pytest_testnodedown", node=Space(workeroutput=self.workeroutput), error=None)
        self.call("pytest_sessionfinish", session=Space(config=self), exitstatus=status)

    def main(self):
        cache = Path(self.option.ini.get("cache_dir", str(self.root / ".pytest_cache")))
        cache.mkdir(parents=True, exist_ok=True)
        (cache / "x").write_text("x")
        self.call("pytest_load_initial_conftests", early_config=self)
        self.first = None
        if self.option.workers and not self.option.collectonly:
            self.first, self.plugins = self.plugins, []
            for name in self.option.plugins:
                kept = sys.modules.pop(name)
                self.plugins.append(importlib.import_module(name))
                sys.modules[name] = kept
            self.call("pytest_load_initial_conftests", early_config=self)
        try:
            return self.session()
        except Stop:
            # A usage error after the start, such as a folder that is not there.
            self.finish(4)
            raise

    def session(self):
        items, broken = [], False
        for one in self.collect():
            if hasattr(one, "marks"):
                items.append(one)
            else:
                broken = broken or one.failed
                self.report("pytest_collectreport", one)

        def choose():
            items[:] = [item for item in items if self.option.keyword in item.nodeid and not any(item.nodeid.startswith(prefix) for prefix in self.option.deselect)
                        and not (self.option.mark.startswith("not ") and self.option.mark[4:] in [one.name for one in item.marks])]
            for item in items if self.first and self.option.dist == "loadgroup" else []:
                item.nodeid += "".join("@" + one.args[0] for one in item.marks if one.name == "xdist_group")
        self.call("pytest_collection_modifyitems", config=self, items=items, inner=choose)
        status = 2 if broken else 0 if items else 5
        if self.option.collectonly:
            for item in items:
                print(item.nodeid)
        elif not broken:
            try:
                for item in items:
                    for report in self.phases(item):
                        status = 1 if report.failed else status
                        self.report("pytest_runtest_logreport", report)
            except Exit as reason:
                status = reason.args[0]
        if self.option.cov_source:
            Path("coverage.xml").write_text("report")
            status = 1
        self.finish(status)
        # As in terminal.py: no header with -q.
        if not self.option.quiet:
            print("rootdir: %s\nconfigfile: %s" % (self.root, self.ini))
        return status


def main(arguments):
    try:
        return Run(arguments).main()
    except Stop as reason:
        print("ERROR: %s" % reason, file=sys.stderr)
    except Exception:
        # A conftest.py that cannot be loaded ends pytest before it collects.
        traceback.print_exc()
    return 4


if __name__ == "__main__":
    sys.modules["pytest"] = sys.modules["__main__"]
    sys.exit(main(sys.argv[1:]))
