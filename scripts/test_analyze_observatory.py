#!/usr/bin/env python3
"""Tests for the read-only Observatory analyzer."""

import os
import sqlite3
import subprocess
import tempfile
import unittest
from pathlib import Path

if __package__:
    from .observatory_test_fixture import capture_fixture
else:
    from observatory_test_fixture import capture_fixture


class AnalyzerTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        temporary = tempfile.TemporaryDirectory(prefix="rr-observatory-report-test-")
        cls.addClassCleanup(temporary.cleanup)
        cls.analyzer = Path(temporary.name) / ("analyze-observatory.exe" if os.name == "nt" else "analyze-observatory")
        source = Path(__file__).resolve().with_name("analyze_observatory.roc")
        subprocess.run(
            ["roc-stable", "build", str(source), "--opt=dev", f"--output={cls.analyzer}"],
            check=True,
        )

    def analyze(self, capture, *arguments, error=None):
        result = subprocess.run(
            [str(self.analyzer), str(capture), *map(str, arguments)],
            capture_output=True,
            text=True,
        )
        if error is None:
            self.assertEqual(0, result.returncode, result.stderr)
            self.assertEqual("", result.stderr)
        else:
            self.assertEqual(1, result.returncode, result.stderr)
            self.assertEqual("", result.stdout)
            self.assertIn(error, result.stderr)
        return result.stdout

    def test_report_has_percentiles_and_available_families(self):
        temporary, path = capture_fixture()
        self.addCleanup(temporary.cleanup)
        before = path.read_bytes()
        report = self.analyze(path, "--slowest", 2)
        self.assertIn("median=2.000ms p95=2.900ms p99=2.980ms", report)
        self.assertIn("Slowest cycles (top 2):", report)
        self.assertIn("Zones: 1 completed zone(s)", report)
        self.assertIn("Recorder health:", report)
        self.assertIn("writer_active_wall=1.500ms", report)
        self.assertIn("writer_cpu=unavailable", report)
        self.assertIn("Unavailable sources: gpu_timing,writer_thread_cpu_time", report)
        self.assertIn("Presentation budget: 1 cycle(s) over 2.000ms", report)
        self.assertIn("render_callback: count=1 total=0.400ms", report)
        self.assertIn("end_drawing_including_presentation_and_pacing: count=1 total=0.800ms", report)
        self.assertIn("File.read: count=2 copied=128B p95=1.700ms max=1.750ms", report)
        self.assertIn("Marks around slow cycles: cycle=1 loaded@0.500ms", report)
        self.assertIn("Worker/external intervals: count=1 worker_total=0.200ms external_total=0.500ms", report)
        self.assertIn("Allocation lifetimes: completed=1 median=2.000ms realloc_moves=1", report)
        self.assertIn("Allocation-heavy cycles: cycle=0 events=2 allocated_or_resized=192B", report)
        self.assertIn("Task intervals: active_median=0.350ms parked_median=1.000ms delivery_median=0.500ms", report)
        self.assertIn("Longest task turn: 0.500ms", report)
        self.assertIn("Queue pressure: saturations=1 oldest_age_max=4.000ms", report)
        self.assertIn("Resource destruction: count=1 delay_max=6.000ms", report)
        self.assertIn("Resources retained at shutdown: 1", report)
        self.assertIn("Input-to-presentation: count=2 median=6.000ms p95=6.900ms", report)
        self.assertIn("Rendering pressure: events=1 primary_count=12 secondary_count=2 total=0.300ms", report)
        self.assertEqual(before, path.read_bytes())

    def test_rejects_unclean_capture(self):
        temporary, path = capture_fixture(clean="0", final="failed")
        self.addCleanup(temporary.cleanup)
        self.analyze(path, error="clean shutdown")

    def test_rejects_unknown_schema(self):
        temporary, path = capture_fixture()
        self.addCleanup(temporary.cleanup)
        db = sqlite3.connect(path)
        db.execute("UPDATE metadata SET value='99' WHERE key='schema_version'")
        db.commit()
        db.close()
        self.analyze(path, error="unsupported schema")

    def test_compares_two_captures(self):
        first_temp, first = capture_fixture()
        second_temp, second = capture_fixture()
        self.addCleanup(first_temp.cleanup)
        self.addCleanup(second_temp.cleanup)
        db = sqlite3.connect(second)
        db.execute("UPDATE cycles SET duration_ns=duration_ns+1000000")
        db.commit()
        db.close()
        report = self.analyze(first, "--compare", second)
        self.assertIn("median=2.000->3.000ms delta=+1.000ms", report)
        self.assertIn("p95=2.900->3.900ms delta=+1.000ms", report)

    def test_refuses_cross_environment_comparison(self):
        first_temp, first = capture_fixture()
        second_temp, second = capture_fixture()
        self.addCleanup(first_temp.cleanup)
        self.addCleanup(second_temp.cleanup)
        db = sqlite3.connect(second)
        db.execute("UPDATE metadata SET value='headless_stub' WHERE key='backend'")
        db.commit()
        db.close()
        self.analyze(first, "--compare", second, error="different target/backend/host")

    def test_reports_end_drawing_as_upper_bound_not_presentation(self):
        temporary, path = capture_fixture()
        self.addCleanup(temporary.cleanup)
        db = sqlite3.connect(path)
        db.execute("UPDATE structural_latency SET name='input_to_end_drawing_including_pacing'")
        db.commit()
        db.close()
        report = self.analyze(path)
        self.assertIn("Input-to-presentation: unavailable", report)
        self.assertIn("upper_bound_p95=6.900ms", report)

    def test_uncaptured_summary_detail_is_never_reported_as_zero(self):
        temporary, path = capture_fixture()
        self.addCleanup(temporary.cleanup)
        db = sqlite3.connect(path)
        db.execute("UPDATE metadata SET value='summary' WHERE key='effective_detail'")
        for measurement in ("hosted_effects", "task_lifecycle", "allocation_lifecycle", "resource_lifecycle", "queue_pressure", "structural_latency"):
            db.execute("UPDATE measurement_status SET status='not_recorded',reason='selected detail level does not record this measurement',rows_recorded=0 WHERE name=?", (measurement,))
        db.commit()
        db.close()
        report = self.analyze(path)
        self.assertIn("Allocation lifetimes: unavailable (evidence=not_recorded", report)
        self.assertIn("Task intervals: unavailable (evidence=not_recorded", report)
        self.assertIn("Queue pressure: unavailable (evidence=not_recorded", report)
        self.assertNotIn("Resources retained at shutdown: 0", report)

    def test_refuses_partial_cycle_distribution(self):
        temporary, path = capture_fixture()
        self.addCleanup(temporary.cleanup)
        db = sqlite3.connect(path)
        db.execute("UPDATE measurement_status SET status='partial',reason='recorder omitted events',omitted_events=1 WHERE name='cycle_summary'")
        db.commit()
        db.close()
        self.analyze(path, error="cycle summary evidence is partial")


if __name__ == "__main__":
    unittest.main()
