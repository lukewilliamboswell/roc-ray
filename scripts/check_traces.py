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

roc-star's `validate` decides whether a recording is whole: it reads the
capture's `trace_integrity` and `trace_meta` before any machine runs, and a
run that lost records or never ended is `incomplete`. This script still reads
both itself, for what `validate` does not ask: that a run says what drove it,
ended the way its case expects, and recorded each step of its script. It also
requires that the recording `validate` saved states the same integrity and
settings as the capture.

The host libraries must be built first (`zig build hosts`); `zig build
test-traces` does that. Exit status: 0 when every recording was read and
every verdict is the one its case expects, 1 when any recording was rejected,
incomplete, unreadable or wrong about itself, 2 when the checks could not be
run.
"""

from __future__ import annotations

import argparse
import json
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

# The four verdicts `validate` gives one recording. NOT_CHECKED is this
# script's own: `validate` did not give exactly one verdict it stands by.
ACCEPTED, REJECTED, INCOMPLETE, UNREADABLE = "accepted", "rejected", "incomplete", "unreadable"
VERDICTS = (ACCEPTED, REJECTED, INCOMPLETE, UNREADABLE)
NOT_CHECKED = "not checked"

# `VERDICT<tab>NAME<tab>N rows<tab>N bytes<tab>SAVED FILE<tab>NOTE`, one line
# for each recording, and the line that ends the run.
RECORDING_LINE = re.compile(r"^(accepted|rejected|incomplete|unreadable)\t([^\t]*)\t\d+ rows\t\d+ bytes\t([^\t]*)\t")
SUMMARY_LINE = re.compile(r"^validate: (\d+) recordings? from .*: (\d+) accepted, (\d+) rejected, (\d+) incomplete, (\d+) unreadable")


def read_verdict(exit_code: int, printed: str) -> tuple[str, str, str]:
    """The verdict `validate` gave its one recording, the file it saved, and why not if it gave none.

    Three things must agree before a verdict counts: the recording's own
    line, the counts on the summary line, and the exit status (0 only when
    the recording is accepted, 1 for the other three verdicts). Anything
    else, such as an exit status of 2, is NOT_CHECKED.
    """
    lines = printed.splitlines()
    recordings = [match for match in map(RECORDING_LINE.match, lines) if match]
    summaries = [match for match in map(SUMMARY_LINE.match, lines) if match]
    if len(recordings) != 1 or len(summaries) != 1:
        return NOT_CHECKED, "", f"validate printed {len(recordings)} recording line(s) and {len(summaries)} summary line(s), and exited {exit_code}"
    verdict, saved = recordings[0].group(1), recordings[0].group(3)
    total, *counts = (int(number) for number in summaries[0].groups())
    expected_counts = [1 if verdict == name else 0 for name in VERDICTS]
    if total != 1 or counts != expected_counts:
        return NOT_CHECKED, saved, f"the recording's line says {verdict}, and the summary line does not: {summaries[0].group(0)}"
    if exit_code != (0 if verdict == ACCEPTED else 1):
        return NOT_CHECKED, saved, f"the recording's line says {verdict}, and validate exited {exit_code}"
    return verdict, saved, ""


def read_header(saved: Path) -> dict:
    """What a saved recording states ahead of its rows."""
    with saved.open(encoding="utf-8") as lines:
        return json.loads(lines.readline())["recording"]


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
    # The verdict every suite must give. A killed run is incomplete: it has
    # no end, and no machine is asked about it.
    verdict: str = ACCEPTED
    # The suites, by name, that must give another verdict than `verdict`.
    but: tuple[tuple[str, str], ...] = ()
    # The detail level to record at. Both host machines need `debug`.
    detail: str = "debug"
    # Opens a real window, hidden. Skipped where there is no display.
    windowed: bool = False
    # Something this script does to the running app from outside: `kill` the
    # process, or post the window a `close` or an `exit_key` message as the
    # window system would. The last two need Windows.
    act: str | None = None
    # Examples read their assets from their own directory. Probes write
    # files, so they run in a scratch directory.
    in_source_dir: bool = False

    def expects(self, suite: Suite) -> str:
        """The verdict this case expects of one suite."""
        return dict(self.but).get(suite.name, self.verdict)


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
    Case("ending.killed", "trace_endings", headless(1_000_000_000), exit_code=None, ending=None, steps=("headless",), verdict=INCOMPLETE, act="kill"),
    # Whole recordings made at a setting a machine cannot use. Each machine
    # lists what it needs, and refuses these before it reads a row: the host
    # machines a run without the host's internal steps, and Snake's a run
    # whose values were stored as hashes.
    Case("needs.standard_detail", "task_sleep", headless(100), reason="frame_limit", steps=("headless", "frame_limit"), verdict=UNREADABLE, detail="standard", in_source_dir=True),
    Case("needs.hashed_payloads", "snake", headless(60, "--host-stats-payloads=hashed"), reason="frame_limit", suites=SUITES, steps=("headless", "frame_limit"), but=(("snake", UNREADABLE),), in_source_dir=True),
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


def clear(directory: Path, patience: float = 45.0) -> None:
    """Empty one work directory, so that nothing of an earlier run can be read as this one's.

    A program an app of the last run left running (`tests/cmd` starts one
    that lasts 30 seconds) holds that app's output file open until it ends.
    """
    deadline = time.monotonic() + patience
    waiting = False
    while True:
        shutil.rmtree(directory, ignore_errors=True)
        if not directory.exists():
            break
        if time.monotonic() > deadline:
            raise Unrunnable(f"could not clear {directory}: another program holds a file in it")
        if not waiting:
            print(f"check_traces: waiting for a program of an earlier run to let go of {directory}", flush=True)
            waiting = True
        time.sleep(0.5)
    directory.mkdir(parents=True)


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
    # What a suite said of a recording that is meant not to be accepted.
    expected: list[str] = field(default_factory=list)
    facts: dict | None = None


def record(case: Case, executable: Path, work: Path, timeout: float) -> tuple[Path, list[str]]:
    """Run one case with recording on. Returns the capture and what went wrong."""
    capture = work / "recordings" / f"{case.name}.rrstats"
    cwd = (REPO / APPS[case.app]).parent if case.in_source_dir else work / "run" / case.name
    cwd.mkdir(parents=True, exist_ok=True)
    command = [str(executable), *case.args, f"--host-stats-output={capture}", f"--host-stats-detail={case.detail}"]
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
    expected = {"driver": case.driver, "detail": case.detail, "payload_encoding": "json"}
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


def validate(suite: Suite, executable: Path, capture: Path, name: str, work: Path, timeout: float, facts: dict) -> tuple[str, str, list[str]]:
    """One suite's verdict on a copy of one capture, what it printed, and what is wrong with it."""
    directory = work / "validate" / suite.name.replace(" ", "_")
    directory.mkdir(parents=True, exist_ok=True)
    copy = directory / f"{name}.rrstats"
    copy_capture(capture, copy)
    try:
        result = run([str(executable), "validate", copy.name, f"--query-file={REPO / suite.query}"], directory, timeout)
    except subprocess.TimeoutExpired:
        return NOT_CHECKED, "", ["validate did not finish"]
    printed = (result.stdout + result.stderr).strip()
    verdict, saved, problem = read_verdict(result.returncode, result.stdout)
    if problem:
        return verdict, printed, [problem]
    # The saved recording is what the machine was given. It must state what
    # the capture itself says.
    try:
        header = read_header(directory / saved)
    except (OSError, ValueError, KeyError) as unread:
        return verdict, printed, [f"the saved recording {saved} has no header this script can read: {unread}"]
    problems = [
        f"the saved recording states {key} {header.get(key)!r}, and the capture says {facts[key]!r}"
        for key in ("records", "lost", "ended")
        if header.get(key) != facts[key]
    ]
    if header.get("meta") != facts["meta"]:
        problems.append(f"the saved recording's meta is {header.get('meta')!r}, and the capture's trace_meta is {facts['meta']!r}")
    return verdict, printed, problems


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
            clear(work / part)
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
            verdict, printed, problems = validate(suite, checkers[suite.name], capture, case.name, work, args.timeout, outcome.facts)
            outcome.verdicts[suite.name] = verdict
            outcome.problems.extend(f"{suite.name}: {problem}" for problem in problems)
            if verdict == case.expects(suite) and verdict != ACCEPTED and not problems:
                outcome.expected.append(f"{suite.name}: " + "\n".join(printed.splitlines()[:2]))
            if verdict != case.expects(suite):
                outcome.problems.append(f"{suite.name}: {verdict}, and {case.expects(suite)} was expected")
            if verdict != case.expects(suite) or problems:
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
        unusual = sorted({case.expects(suite) for suite in case.suites} - {ACCEPTED})
        mark = "  FAILED" if outcome.problems else (f"  ({', '.join(unusual)} expected)" if unusual else "")
        print(f"{case.name:{width}}  {facts['meta'].get('driver', '?'):6}  {facts['records']!s:>7}  {ending:21}  {columns}{mark}")
        for said in outcome.expected:
            print(f"{'':{width}}    " + said.replace("\n", f"\n{'':{width}}    "))

    failed = [outcome for outcome in outcomes if outcome.problems]
    for outcome in failed:
        print(f"\nFAILED {outcome.case.name}")
        for problem in outcome.problems + outcome.details:
            print("  " + problem.replace("\n", "\n  "))

    ran = [outcome for outcome in outcomes if not outcome.skipped]
    verdicts = [verdict for outcome in ran for verdict in outcome.verdicts.values()]
    as_expected = sum(1 for outcome in ran for suite in outcome.case.suites if outcome.verdicts.get(suite.name) == outcome.case.expects(suite))
    print()
    print(
        f"check_traces: {len(ran)} recording(s), {len(verdicts)} check(s): "
        + ", ".join(f"{verdicts.count(name)} {name}" for name in (*VERDICTS, NOT_CHECKED))
        + f"; {as_expected} as expected; {len(outcomes) - len(ran)} recording(s) skipped; {len(failed)} failed"
    )
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
