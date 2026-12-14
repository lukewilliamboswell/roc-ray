"""Keep the trace check from reading a verdict `validate` did not give."""

import json
from pathlib import Path
import tempfile
import unittest

import check_traces
from check_traces import ACCEPTED, INCOMPLETE, NOT_CHECKED, REJECTED, UNREADABLE


def printed(verdict: str, note: str, counts: str, extra: str = "") -> str:
    """What `validate` prints for one recording, as roc-star printed it for these runs."""
    return (
        f"{verdict}\trun\t13 rows\t1104 bytes\t.roc-star/reports/1-2/recordings/0001-run.recording\t{note}\n"
        f"{extra}"
        f"validate: 1 recording from run.rrstats: {counts}; reached 1 of 3 goals\n"
        "Report: .roc-star/reports/1-2/report.json\n"
    )


ACCEPTED_RUN = printed(ACCEPTED, "reached 1 of 3 goals", "1 accepted, 0 rejected, 0 incomplete, 0 unreadable", "  reached: a headless host is fully torn down\n")
REJECTED_RUN = printed(REJECTED, "target verdict", "0 accepted, 1 rejected, 0 incomplete, 0 unreadable", "  recording rejected: Violated(...)\n")
INCOMPLETE_RUN = printed(INCOMPLETE, "target verdict", "0 accepted, 0 rejected, 1 incomplete, 0 unreadable", "  recording incomplete: the run did not end\n")
UNREADABLE_RUN = printed(UNREADABLE, "target verdict", "0 accepted, 0 rejected, 0 incomplete, 1 unreadable", '  recording unreadable: the recording\'s detail is "standard", and this machine needs "debug"\n')
SAVED = ".roc-star/reports/1-2/recordings/0001-run.recording"


class ReadVerdictTests(unittest.TestCase):
    def test_each_verdict_is_read_with_its_exit_status(self):
        for verdict, exit_code, output in [
            (ACCEPTED, 0, ACCEPTED_RUN),
            (REJECTED, 1, REJECTED_RUN),
            (INCOMPLETE, 1, INCOMPLETE_RUN),
            (UNREADABLE, 1, UNREADABLE_RUN),
        ]:
            with self.subTest(verdict=verdict):
                self.assertEqual((verdict, SAVED, ""), check_traces.read_verdict(exit_code, output))

    def test_an_exit_status_that_disagrees_is_no_verdict(self):
        for exit_code, output in [(1, ACCEPTED_RUN), (2, ACCEPTED_RUN), (0, REJECTED_RUN), (0, INCOMPLETE_RUN), (2, UNREADABLE_RUN)]:
            with self.subTest(exit_code=exit_code, output=output.split("\t")[0]):
                verdict, _, problem = check_traces.read_verdict(exit_code, output)
                self.assertEqual(NOT_CHECKED, verdict)
                self.assertIn(f"exited {exit_code}", problem)

    def test_a_summary_that_disagrees_is_no_verdict(self):
        disagreeing = ACCEPTED_RUN.replace("1 accepted, 0 rejected", "0 accepted, 1 rejected")
        verdict, _, problem = check_traces.read_verdict(0, disagreeing)
        self.assertEqual(NOT_CHECKED, verdict)
        self.assertIn("the summary line does not", problem)

    def test_output_without_exactly_one_recording_is_no_verdict(self):
        no_work = "validate: the query selected no rows\n"
        two = ACCEPTED_RUN + ACCEPTED_RUN
        without_summary = ACCEPTED_RUN.split("validate:")[0]
        for exit_code, output in [(2, no_work), (0, ""), (0, two), (0, without_summary)]:
            with self.subTest(output=output[:30]):
                self.assertEqual(NOT_CHECKED, check_traces.read_verdict(exit_code, output)[0])

    def test_a_verdict_word_elsewhere_on_a_line_is_not_a_verdict(self):
        output = "  recording accepted: reached 1 of 3 goals\n" + REJECTED_RUN
        self.assertEqual(REJECTED, check_traces.read_verdict(1, output)[0])


class ReadHeaderTests(unittest.TestCase):
    def test_the_header_is_the_first_line(self):
        header = {"version": 1, "records": 26, "lost": 0, "ended": 1, "rows": 1, "meta": {"detail": "debug"}}
        with tempfile.TemporaryDirectory() as directory:
            saved = Path(directory) / "0001-run.recording"
            saved.write_text(json.dumps({"recording": header}) + "\n" + json.dumps({"seq": 26, "name": "run.end"}) + "\n", encoding="utf-8")
            self.assertEqual(header, check_traces.read_header(saved))

    def test_a_file_of_rows_alone_has_no_header(self):
        with tempfile.TemporaryDirectory() as directory:
            saved = Path(directory) / "0001-run.recording"
            saved.write_text(json.dumps({"seq": 26, "name": "run.end"}) + "\n", encoding="utf-8")
            with self.assertRaises(KeyError):
                check_traces.read_header(saved)


class CaseTests(unittest.TestCase):
    def test_every_case_has_a_name_of_its_own(self):
        names = [case.name for case in check_traces.CASES]
        self.assertEqual(len(names), len(set(names)))

    def test_a_case_names_only_suites_it_runs(self):
        for case in check_traces.CASES:
            with self.subTest(case=case.name):
                self.assertLessEqual({name for name, _ in case.but}, {suite.name for suite in case.suites})

    def test_the_verdict_of_one_suite_can_differ(self):
        case = next(case for case in check_traces.CASES if case.name == "needs.hashed_payloads")
        expected = {suite.name: case.expects(suite) for suite in case.suites}
        self.assertEqual({"host teardown": ACCEPTED, "task lifecycle": ACCEPTED, "snake": UNREADABLE}, expected)

    def test_a_killed_run_is_incomplete_for_every_suite(self):
        case = next(case for case in check_traces.CASES if case.name == "ending.killed")
        self.assertEqual({INCOMPLETE}, {case.expects(suite) for suite in case.suites})


if __name__ == "__main__":
    unittest.main()
