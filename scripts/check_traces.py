#!/usr/bin/env python3
"""Record the repository's behaviour runs and check every recording.

    python3 scripts/check_traces.py
    zig build test-traces

Each case below runs one app under the host's harness with recording on, at
debug detail, and then checks the recording against every machine that applies
to it: the two host machines in `tests/trace_models` for any app, and the
app's own suite where it has one. A few cases are run with no harness at all,
so that the same machines also see a run its user drove.

The machines are roc-star suites. Their sources name roc-star as a checkout
beside this one, `../roc-star`. This script is the one place that decides
where roc-star really is: `--roc-star`, else `ROC_RAY_ROC_STAR`, else that
sibling. It builds the suites from staged copies that point there, so the
tracked sources never change.

The host libraries must be built first (`zig build hosts`); `zig build
test-traces` does that. Exit status: 0 when every recording was read and
every verdict is the one its case expects, 1 when any recording was rejected,
unreadable or wrong about itself, 2 when the checks could not be run.
"""

from __future__ import annotations

import argparse
import os
import re
import shutil
import sqlite3
import subprocess
import sys
import time
from dataclasses import dataclass, field
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
IS_WINDOWS = sys.platform == "win32"
IS_LINUX = sys.platform.startswith("linux")
EXE = ".exe" if IS_WINDOWS else ""

ACCEPTED, REJECTED, UNREADABLE = "accepted", "rejected", "unreadable"
VERDICT_OF_EXIT = {0: ACCEPTED, 1: REJECTED, 2: UNREADABLE}


@dataclass(frozen=True)
class Suite:
    """One roc-star suite: a machine, and the query that selects its rows."""

    name: str
    source: str
    query: str
    # Files the suite's source imports, staged beside it.
    beside: tuple[str, ...] = ()


HOST_TEARDOWN = Suite("host teardown", "tests/trace_models/host_teardown.roc", "tests/trace_models/queries/host_teardown.sql", ("recordings",))
TASK_LIFECYCLE = Suite("task lifecycle", "tests/trace_models/task_lifecycle.roc", "tests/trace_models/queries/task_lifecycle.sql", ("recordings",))
SNAKE = Suite("snake", "examples/snake/trace_model.roc", "examples/snake/queries/ticks.sql", ("recordings", "Board.roc", "Game.roc", "Snake.roc"))

# The machines that apply to a recording of any app at debug detail.
HOST_SUITES = (HOST_TEARDOWN, TASK_LIFECYCLE)
SUITES = (HOST_TEARDOWN, TASK_LIFECYCLE, SNAKE)

HEADLESS = "--host-headless"


@dataclass(frozen=True)
class Case:
    """One run to record, and what its recording must say."""

    name: str
    app: str
    args: tuple[str, ...] = ()
    # `spec` when the harness drives the run, `live` when nothing does.
    driver: str = "spec"
    # The process exit status, or None when the operating system chooses it.
    exit_code: int | None = 0
    # The `ending` and `reason` of `run.end`, or None when the run is killed
    # and never writes one.
    ending: str | None = "exit"
    reason: str | None = None
    # The `step` of each `spec.step` record, in order, with repeats folded.
    steps: tuple[str, ...] | None = None
    suites: tuple[Suite, ...] = HOST_SUITES
    # The verdict every suite must give. A killed run is rejected: it has no
    # end, and no machine may accept it.
    verdict: str = ACCEPTED
    # Opens a real window, hidden. Skipped where there is no display.
    windowed: bool = False
    # Something this script does to the running app from outside: `kill` the
    # process, or post the window a `close` or an `exit_key` message as the
    # window system would. The last two need Windows.
    act: str | None = None
    # Examples read their assets from their own directory. Probes write
    # files, so they run in a scratch directory.
    in_source_dir: bool = False


def headless(frames: int, *more: str) -> tuple[str, ...]:
    return (HEADLESS, f"--host-headless-frames={frames}", *more)


def hidden(frames: int, *more: str) -> tuple[str, ...]:
    return ("--host-hidden", f"--host-frames={frames}", *more)


# A run its user drives keeps no values and drops on a full buffer. These
# ask for what a harness run has by default, so the two differ only in what
# drove them.
CHECKABLE = ("--host-stats-payloads=full", "--host-stats-full-buffer=wait")

APPS = {
    "task_sleep": "examples/task_sleep/main.roc",
    "async_read": "examples/async_read/main.roc",
    "snake": "examples/snake/main.roc",
    "task_delivery": "tests/task_delivery/main.roc",
    "task_cap": "tests/task_cap/main.roc",
    "close_request": "tests/close_request/main.roc",
    "cmd": "tests/cmd/main.roc",
    "file_write": "tests/file_write/main.roc",
    "sqlite": "tests/sqlite/main.roc",
    "tcp": "tests/tcp/main.roc",
    "udp": "tests/udp/main.roc",
    "trace_endings": "tests/trace_endings/main.roc",
}

SNAKE_KEYS = "--host-keys=20:DOWN,40:LEFT,60:UP,150:SPACE,170:DOWN"

CASES = (
    # A task sleeps for 1.2 seconds. The run ends after, during and around it.
    Case("sleep.message_delivered", "task_sleep", headless(100), reason="frame_limit", steps=("headless", "frame_limit"), in_source_dir=True),
    Case("sleep.frame_limit_mid_sleep", "task_sleep", headless(20), reason="frame_limit", steps=("headless", "frame_limit"), in_source_dir=True),
    Case("sleep.close_during_task", "task_sleep", headless(100, "--host-close=5"), reason="close_request", steps=("headless", "close"), in_source_dir=True),
    Case("sleep.exit_key_during_task", "task_sleep", headless(100, "--host-keys=6:ESCAPE"), reason="exit_key", steps=("headless", "keys", "exit_key"), in_source_dir=True),
    # Tasks finish and their messages are delivered, or are staged in the
    # very cycle a scripted exit key arrives and never reach `update!`.
    Case("delivery.every_message", "task_delivery", headless(200), reason="update_exit", steps=("headless",)),
    Case("delivery.exit_key_drops_staged", "task_delivery", headless(200, "--host-keys=1:ESCAPE"), reason="exit_key", steps=("headless", "keys", "exit_key")),
    # A hundred tasks for 32 slots, run to the end and stopped at once.
    Case("cap.every_task_answers", "task_cap", headless(400), reason="update_exit", steps=("headless",)),
    Case("cap.frame_limit_with_tasks_queued", "task_cap", headless(2), reason="frame_limit", steps=("headless", "frame_limit")),
    # Waiting effects other than a sleep, each run to the end, and the
    # subprocess probe stopped while a task waits on a child.
    Case("files.read", "async_read", headless(60), reason="frame_limit", in_source_dir=True),
    Case("files.write", "file_write", headless(200), reason="update_exit"),
    Case("sqlite.queries", "sqlite", headless(200), reason="update_exit"),
    Case("udp.datagrams", "udp", headless(300), reason="update_exit"),
    Case("tcp.streams", "tcp", headless(300), reason="update_exit"),
    Case("tcp.frame_limit_mid_stream", "tcp", headless(4), reason="frame_limit"),
    Case("cmd.commands", "cmd", headless(400), reason="update_exit"),
    Case("cmd.frame_limit_mid_command", "cmd", headless(6), reason="frame_limit"),
    # The close button under each policy, and the exit key under `Deliver`.
    Case("close.exit_policy", "close_request", headless(200, "--host-close=3", "--mode=exit"), reason="close_request", steps=("headless", "close")),
    Case("close.deliver_policy", "close_request", headless(200, "--host-close=3,5", "--mode=deliver", "--host-keys=1:S", "--host-text=2:abc"), reason="update_exit", steps=("headless", "keys", "text", "close")),
    Case("close.exit_key_under_deliver", "close_request", headless(200, "--mode=deliver", "--host-keys=2:ESCAPE~"), reason="exit_key", steps=("headless", "keys", "exit_key")),
    # Snake against its own rules as well.
    Case("snake.headless", "snake", headless(300, SNAKE_KEYS), reason="frame_limit", suites=SUITES, steps=("headless", "keys", "frame_limit"), in_source_dir=True),
    # The same harness with a real window, which has the stages a headless
    # host lacks: capture, audio and the window itself.
    Case("window.snake", "snake", hidden(120, "--host-keys=20:DOWN,40:LEFT"), reason="frame_limit", suites=SUITES, steps=("keys", "frame_limit"), windowed=True, in_source_dir=True),
    Case("window.close_during_task", "task_sleep", hidden(200, "--host-close=30"), reason="close_request", steps=("close",), windowed=True, in_source_dir=True),
    Case("window.frame_limit_mid_sleep", "task_sleep", hidden(30), reason="frame_limit", steps=("frame_limit",), windowed=True, in_source_dir=True),
    Case("window.exit_key_drops_staged", "task_delivery", hidden(200, "--host-keys=1:ESCAPE"), reason="exit_key", steps=("keys", "exit_key"), windowed=True),
    # Runs nothing drove. The first ends itself and keeps a user's settings.
    # The other two are ended as a user would end them.
    Case("live.ends_itself", "task_delivery", ("--host-hidden",), driver="live", reason="update_exit", steps=(), windowed=True),
    Case("live.close_button_during_task", "task_sleep", ("--host-hidden", *CHECKABLE), driver="live", reason="close_request", steps=(), windowed=True, act="close", in_source_dir=True),
    Case("live.exit_key_during_task", "task_sleep", ("--host-hidden", *CHECKABLE), driver="live", reason="exit_key", steps=(), windowed=True, act="exit_key", in_source_dir=True),
    # Runs with no teardown: a Roc crash, an effect the host gives up on, and
    # a process killed while it records.
    Case("ending.crash", "trace_endings", headless(50, "--ending=crash"), exit_code=1, ending="crash", reason="roc_crashed", steps=("headless",)),
    Case("ending.error", "trace_endings", headless(50, "--ending=error"), exit_code=None, ending="error", reason="phase_violation", steps=("headless",)),
    Case("ending.killed", "trace_endings", headless(1_000_000_000), exit_code=None, ending=None, steps=("headless",), verdict=REJECTED, act="kill"),
)


def has_display() -> bool:
    """X11 or Wayland can be absent. macOS and Windows always have a window server."""
    return not IS_LINUX or bool(os.environ.get("DISPLAY") or os.environ.get("WAYLAND_DISPLAY"))


class Unrunnable(Exception):
    """The checks could not be run at all: a missing input or a failed build."""


def run(command: list[str], cwd: Path, timeout: float) -> subprocess.CompletedProcess:
    return subprocess.run(command, cwd=cwd, capture_output=True, text=True, errors="replace", timeout=timeout, check=False)


def build(command: list[str], cwd: Path, what: str, timeout: float) -> None:
    try:
        result = run(command, cwd, timeout)
    except (OSError, subprocess.TimeoutExpired) as problem:
        raise Unrunnable(f"could not build {what}: {problem}") from problem
    if result.returncode != 0:
        raise Unrunnable(f"could not build {what} ({' '.join(command)}):\n{result.stdout}{result.stderr}")


HEADER_PATH = re.compile(r'"(\.\.?/[^"]+\.roc)"')


def stage_suite(suite: Suite, roc_star: Path, stage: Path) -> Path:
    """Copy a suite beside what it imports, with its header pointing at real paths.

    Roc takes only relative paths in a header, so each staged path is the
    real file's location relative to the staged copy.
    """
    source = REPO / suite.source
    target_dir = stage / source.parent.relative_to(REPO)
    target_dir.mkdir(parents=True, exist_ok=True)
    for name in suite.beside:
        found = source.parent / name
        if found.is_dir():
            shutil.copytree(found, target_dir / name, dirs_exist_ok=True)
        else:
            shutil.copy2(found, target_dir / name)

    def repoint(match: re.Match) -> str:
        named = match.group(1)
        real = roc_star / "platform" / "main.roc" if named.endswith("roc-star/platform/main.roc") else (source.parent / named).resolve()
        try:
            return '"' + Path(os.path.relpath(real, target_dir)).as_posix() + '"'
        except ValueError as problem:
            raise Unrunnable(f"{real} and the work directory {target_dir} are on different drives; pass --work on the same drive as roc-star") from problem

    text = source.read_text(encoding="utf-8")
    head, brace, rest = text.partition("}")
    target = target_dir / source.name
    target.write_text(HEADER_PATH.sub(repoint, head) + brace + rest, encoding="utf-8", newline="\n")
    return target


def read_capture(path: Path) -> dict:
    """What a recording says about itself, read from a copy so the original is untouched."""
    db = sqlite3.connect(path)
    try:
        records, lost, ended = db.execute("SELECT records, lost, ended FROM trace_integrity").fetchone()
        meta = dict(db.execute("SELECT key, value FROM trace_meta"))
        end = db.execute("SELECT payload ->> 'ending', payload ->> 'reason' FROM trace WHERE name = 'run.end'").fetchone()
        steps = [row[0] for row in db.execute("SELECT payload ->> 'step' FROM trace WHERE name = 'spec.step' ORDER BY seq")]
        stored = {row[0] for row in db.execute("SELECT DISTINCT typeof(payload) FROM trace WHERE payload IS NOT NULL")}
    finally:
        db.close()
    folded = [step for index, step in enumerate(steps) if index == 0 or steps[index - 1] != step]
    return {"records": records, "lost": lost, "ended": ended, "meta": meta, "end": end, "steps": tuple(folded), "stored": stored}


def copy_capture(capture: Path, target: Path) -> None:
    """Copy a capture with the write-ahead log an unfinished one still depends on."""
    for suffix in ("", "-wal", "-shm"):
        found = Path(str(capture) + suffix)
        if found.exists():
            shutil.copy2(found, Path(str(target) + suffix))


def app_window(pid: int, timeout: float) -> int:
    """The app's own window, hidden or not, once it exists. Windows only."""
    import ctypes
    from ctypes import wintypes

    user32 = ctypes.WinDLL("user32")
    callback = ctypes.WINFUNCTYPE(wintypes.BOOL, wintypes.HWND, wintypes.LPARAM)
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        found: list[int] = []

        def each(hwnd: int, _: int) -> bool:
            owner = wintypes.DWORD()
            user32.GetWindowThreadProcessId(hwnd, ctypes.byref(owner))
            name = ctypes.create_unicode_buffer(64)
            user32.GetClassNameW(hwnd, name, 64)
            # GLFW's window class. Its helper window has another.
            if owner.value == pid and name.value == "GLFW30":
                found.append(hwnd)
            return True

        user32.EnumWindows(callback(each), 0)
        if found:
            return found[0]
        time.sleep(0.02)
    raise TimeoutError("the app opened no window")


def post_to_window(pid: int, act: str, timeout: float) -> None:
    """Send the app's window what the window system sends for a close click or Escape."""
    import ctypes
    from ctypes import wintypes

    window = app_window(pid, timeout)
    # Let the app reach its frame loop, with its task parked in its sleep.
    time.sleep(0.4)
    post = ctypes.WinDLL("user32").PostMessageW
    post.argtypes = [wintypes.HWND, wintypes.UINT, wintypes.WPARAM, wintypes.LPARAM]
    if act == "close":
        post(window, 0x0010, 0, 0)  # WM_CLOSE
    else:
        post(window, 0x0100, 0x1B, 0x00010001)  # WM_KEYDOWN, VK_ESCAPE, scancode 1
        post(window, 0x0101, 0x1B, 0xC0010001)  # WM_KEYUP


def wait_for_committed_records(capture: Path, timeout: float) -> None:
    """Wait until the writer has committed something a reader can see."""
    log = Path(str(capture) + "-wal")
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if log.exists() and log.stat().st_size > 0:
            # A few more commits, so the killed run has more than its first.
            time.sleep(0.5)
            return
        time.sleep(0.02)
    raise TimeoutError("the app committed no records")


@dataclass
class Outcome:
    case: Case
    skipped: str | None = None
    problems: list[str] = field(default_factory=list)
    verdicts: dict[str, str] = field(default_factory=dict)
    details: list[str] = field(default_factory=list)
    # What a suite said when it rejected a recording that is meant to be rejected.
    expected: list[str] = field(default_factory=list)
    facts: dict | None = None


def record(case: Case, executable: Path, work: Path, timeout: float) -> tuple[Path, list[str]]:
    """Run one case with recording on. Returns the capture and what went wrong."""
    capture = work / "recordings" / f"{case.name}.rrstats"
    cwd = (REPO / APPS[case.app]).parent if case.in_source_dir else work / "run" / case.name
    cwd.mkdir(parents=True, exist_ok=True)
    command = [str(executable), *case.args, f"--host-stats-output={capture}", "--host-stats-detail=debug"]
    problems: list[str] = []
    printed = work / "recordings" / f"{case.name}.out"
    # Output goes to a file, not a pipe: a child the app leaves running would
    # hold a pipe open after the app itself has ended.
    with printed.open("wb") as sink:
        process = subprocess.Popen(command, cwd=cwd, stdin=subprocess.DEVNULL, stdout=sink, stderr=subprocess.STDOUT)
        try:
            if case.act == "kill":
                wait_for_committed_records(capture, timeout)
                process.kill()
            elif case.act is not None:
                post_to_window(process.pid, case.act, timeout)
            process.wait(timeout=timeout)
        except (TimeoutError, subprocess.TimeoutExpired) as problem:
            process.kill()
            process.wait()
            problems.append(f"the run did not end: {problem}")
    if case.exit_code is not None and process.returncode != case.exit_code and not problems:
        output = printed.read_text(encoding="utf-8", errors="replace")
        problems.append(f"the app exited {process.returncode}, and {case.exit_code} was expected:\n{output[-1500:]}")
    return capture, problems


def check_facts(case: Case, facts: dict) -> list[str]:
    """What a recording must say about itself before any machine reads it."""
    problems = []
    meta = facts["meta"]
    expected = {"driver": case.driver, "detail": "debug", "payload_encoding": "json"}
    if not any(arg.startswith("--host-stats-payloads=") for arg in case.args):
        expected["payloads"] = "full" if case.driver == "spec" else "none"
    if not any(arg.startswith("--host-stats-full-buffer=") for arg in case.args):
        expected["full_buffer"] = "wait" if case.driver == "spec" else "drop"
    for key, value in expected.items():
        if meta.get(key) != value:
            problems.append(f"trace_meta.{key} is {meta.get(key)!r}, and {value!r} was expected")
    for key in ("trace_version", "app", "app_build", "host_build", "host_os"):
        if not meta.get(key):
            problems.append(f"trace_meta has no {key}")
    # `payload_encoding` says JSON, which SQLite holds as text.
    for kind in sorted(facts["stored"] - {"text"}):
        problems.append(f"a record stores its payload as {kind}")
    if facts["lost"] != 0:
        problems.append(f"{facts['lost']} record(s) were lost")
    if case.ending is None:
        if facts["ended"] != 0:
            problems.append("the killed run has a run.end")
    else:
        if facts["ended"] != 1:
            problems.append("the recording has no run.end")
        ending, reason = facts["end"] or (None, None)
        if ending != case.ending or (case.reason is not None and reason != case.reason):
            problems.append(f"run.end says {ending}/{reason}, and {case.ending}/{case.reason} was expected")
    if case.steps is not None and facts["steps"] != case.steps:
        problems.append(f"the spec.step records are {list(facts['steps'])}, and {list(case.steps)} was expected")
    return problems


def validate(suite: Suite, executable: Path, capture: Path, name: str, work: Path, timeout: float) -> tuple[str, str]:
    """One suite's verdict on a copy of one capture, and what it printed."""
    directory = work / "validate" / suite.name.replace(" ", "_")
    directory.mkdir(parents=True, exist_ok=True)
    copy = directory / f"{name}.rrstats"
    copy_capture(capture, copy)
    try:
        result = run([str(executable), "validate", copy.name, f"--query-file={REPO / suite.query}"], directory, timeout)
    except subprocess.TimeoutExpired:
        return UNREADABLE, "validate did not finish"
    printed = (result.stdout + result.stderr).strip()
    return VERDICT_OF_EXIT.get(result.returncode, UNREADABLE), printed


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0], formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--roc-star", type=Path, default=None, help="the roc-star checkout to build the suites against (default: $ROC_RAY_ROC_STAR, else ../roc-star beside this checkout)")
    parser.add_argument("--roc", default="roc", help="the Roc compiler (default: roc)")
    parser.add_argument("--work", type=Path, default=REPO / ".zig-cache" / "trace-check", help="where builds, recordings and reports go (default: .zig-cache/trace-check)")
    parser.add_argument("--only", action="append", default=[], metavar="TEXT", help="run only the cases whose name contains TEXT; may be repeated")
    parser.add_argument("--windowed", choices=("auto", "always", "never"), default="auto", help="run the cases that open a hidden window: where there is a display (auto), always, or never")
    parser.add_argument("--timeout", type=float, default=120.0, help="seconds one run or one check may take (default: 120)")
    parser.add_argument("--list", action="store_true", help="list the cases and exit")
    args = parser.parse_args()

    cases = [case for case in CASES if not args.only or any(text in case.name for text in args.only)]
    if args.list:
        for case in cases:
            print(f"{case.name:36} {case.app:14} {' '.join(case.args)}")
        return 0
    if not cases:
        print(f"check_traces: no case matches {args.only}", file=sys.stderr)
        return 2

    roc_star = (args.roc_star or Path(os.environ.get("ROC_RAY_ROC_STAR") or REPO.parent / "roc-star")).resolve()
    work = args.work.resolve()
    try:
        if not (roc_star / "platform" / "main.roc").is_file():
            raise Unrunnable(f"no roc-star platform at {roc_star / 'platform' / 'main.roc'}; pass --roc-star or set ROC_RAY_ROC_STAR")
        for part in ("bin", "stage", "recordings", "run", "validate"):
            shutil.rmtree(work / part, ignore_errors=True)
            (work / part).mkdir(parents=True)
        print(f"check_traces: roc-star at {roc_star}")
        print(f"check_traces: work in {work}")

        apps = sorted({case.app for case in cases})
        suites = [suite for suite in SUITES if any(suite in case.suites for case in cases)]
        executables: dict[str, Path] = {}
        checkers: dict[str, Path] = {}
        for app in apps:
            executables[app] = work / "bin" / f"{app}{EXE}"
            build([args.roc, "build", str(REPO / APPS[app]), f"--output={executables[app]}"], REPO, f"the app {app}", args.timeout * 5)
        for suite in suites:
            staged = stage_suite(suite, roc_star, work / "stage")
            checkers[suite.name] = work / "bin" / f"suite_{suite.name.replace(' ', '_')}{EXE}"
            build([args.roc, "build", "--fuzz", staged.name, f"--output={checkers[suite.name]}"], staged.parent, f"the suite {suite.name}", args.timeout * 5)
        print(f"check_traces: built {len(apps)} app(s) and {len(suites)} suite(s)")
    except Unrunnable as problem:
        print(f"check_traces: {problem}", file=sys.stderr)
        return 2

    windows_wanted = args.windowed == "always" or (args.windowed == "auto" and has_display())
    outcomes: list[Outcome] = []
    for case in cases:
        outcome = Outcome(case)
        outcomes.append(outcome)
        if case.windowed and not windows_wanted:
            outcome.skipped = "needs a display"
            continue
        if case.act in ("close", "exit_key") and not IS_WINDOWS:
            outcome.skipped = "needs Windows to post the window a message"
            continue
        capture, outcome.problems = record(case, executables[case.app], work, args.timeout)
        if outcome.problems:
            continue
        try:
            facts_copy = work / "validate" / "facts" / f"{case.name}.rrstats"
            facts_copy.parent.mkdir(parents=True, exist_ok=True)
            copy_capture(capture, facts_copy)
            outcome.facts = read_capture(facts_copy)
        except (OSError, sqlite3.Error, TypeError) as problem:
            outcome.problems.append(f"the recording cannot be read: {problem}")
            continue
        outcome.problems = check_facts(case, outcome.facts)
        for suite in case.suites:
            verdict, printed = validate(suite, checkers[suite.name], capture, case.name, work, args.timeout)
            outcome.verdicts[suite.name] = verdict
            if verdict == case.verdict and verdict != ACCEPTED:
                outcome.expected.append(f"{suite.name}: {printed.splitlines()[0] if printed else verdict}")
            if verdict != case.verdict:
                outcome.problems.append(f"{suite.name}: {verdict}, and {case.verdict} was expected")
                outcome.details.append(f"{suite.name} printed:\n{printed}")

    width = max(len(case.name) for case in cases)
    print()
    print(f"{'recording':{width}}  driver  records  {'ending':21}  " + "  ".join(f"{suite.name:14}" for suite in SUITES))
    for outcome in outcomes:
        case = outcome.case
        if outcome.skipped:
            print(f"{case.name:{width}}  skipped: {outcome.skipped}")
            continue
        facts = outcome.facts or {"meta": {}, "records": "?", "end": None, "ended": "?"}
        ending = "/".join(part for part in (facts["end"] or ("not ended",)) if part)
        columns = "  ".join(f"{outcome.verdicts.get(suite.name, '-' if suite not in case.suites else 'not checked'):14}" for suite in SUITES)
        mark = "  FAILED" if outcome.problems else ("  (rejection expected)" if case.verdict == REJECTED else "")
        print(f"{case.name:{width}}  {facts['meta'].get('driver', '?'):6}  {facts['records']!s:>7}  {ending:21}  {columns}{mark}")
        for said in outcome.expected:
            print(f"{'':{width}}    {said}")

    failed = [outcome for outcome in outcomes if outcome.problems]
    for outcome in failed:
        print(f"\nFAILED {outcome.case.name}")
        for problem in outcome.problems + outcome.details:
            print("  " + problem.replace("\n", "\n  "))

    ran = [outcome for outcome in outcomes if not outcome.skipped]
    verdicts = [verdict for outcome in ran for verdict in outcome.verdicts.values()]
    expected_rejections = sum(len(outcome.verdicts) for outcome in ran if outcome.case.verdict == REJECTED and not outcome.problems)
    print()
    print(
        f"check_traces: {len(ran)} recording(s), {len(verdicts)} check(s): "
        f"{verdicts.count(ACCEPTED)} accepted, {verdicts.count(REJECTED)} rejected ({expected_rejections} expected), "
        f"{verdicts.count(UNREADABLE)} unreadable; {len(outcomes) - len(ran)} recording(s) skipped; {len(failed)} failed"
    )
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
