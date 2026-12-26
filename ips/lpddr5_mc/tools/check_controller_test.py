"""Exercise the controller runner's public result contract using real subprocesses."""

import json
import os
import signal
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

import check_controller


class PublicMakeSelectionTests(unittest.TestCase):
    def test_host_deadline_covers_the_serial_child_plan(self) -> None:
        with tempfile.TemporaryDirectory() as scratch:
            host = check_controller.plan(Path(scratch), "test", "owning")[0]
            self.assertEqual(host["name"], "host-foundation")
            child = json.loads(
                subprocess.check_output(
                    [*host["argv"], "--dry-run"],
                    cwd=check_controller.REPO,
                    env=dict(os.environ, DHENARA_AGENT_TOOL_STORAGE_ROOT=scratch),
                )
            )
            self.assertGreater(host["timeout_seconds"], sum(p["timeout_seconds"] for p in child["phases"]))

    def test_check_inventory_matches_native_connected_plan_and_channel_testbenches(self) -> None:
        with tempfile.TemporaryDirectory() as scratch:
            output = Path(scratch) / "inventory file.json"
            command = ["make", "--no-print-directory", "list-checks"]
            subprocess.run([*command, f"INVENTORY={output}"], cwd=check_controller.REPO, check=True)
            inventory = json.loads(output.read_bytes())
            lists = inventory["test_lists"]
            plan = check_controller.plan(Path(scratch), "test", "connected")
            self.assertEqual(lists["connected"], [step["name"] for step in plan])
            for step in plan:
                self.assertEqual(
                    inventory["test_inputs"][step["name"]]["timeout_seconds"], step["timeout_seconds"] + 300
                )
            for family in lists["channel"]:
                self.assertTrue((check_controller.IP / "dv/channel" / f"lpddr5_mc_{family}_tb.sv").is_file())
            for suite in ("connected", "channel"):
                self.assertTrue(set(lists[f"{suite}-smoke"]) < set(lists[suite]))
                scoped = json.loads(subprocess.check_output([*command, f"SUITE={suite}"], cwd=check_controller.REPO))
                self.assertEqual(scoped["test_lists"], {k: lists[k] for k in (suite, f"{suite}-smoke")})
                self.assertEqual(scoped["test_inputs"], inventory["test_inputs"] if suite == "connected" else {})
            result = subprocess.run(
                [*command, "INVENTORY=relative.json"], cwd=check_controller.REPO, capture_output=True
            )
            self.assertNotEqual(result.returncode, 0)
            self.assertIn(b"absolute inventory path", result.stderr)

    def test_explicit_selection_reaches_the_manifest_and_unselected_steps_stay_local(self) -> None:
        with tempfile.TemporaryDirectory() as scratch:
            output = Path(scratch) / "test output"
            run = subprocess.run(
                [
                    "make",
                    "--no-print-directory",
                    "regress",
                    "TEST=notification",
                    "HW_REGRESS=/bin/echo",
                    f"ARTIFACT_DIR={output}",
                    "SEED=7",
                ],
                cwd=check_controller.REPO,
                capture_output=True,
                text=True,
                check=True,
            )
            self.assertIn(f"--output-dir {output} --seed 7 run-test notification", run.stdout)
            fallback = subprocess.run(
                [
                    "make",
                    "--no-print-directory",
                    "regress",
                    "SUITE=connected",
                    "STEPS=notification",
                    "CHECK_ARGS=--dry-run",
                    f"ARTIFACT_DIR={output}",
                ],
                cwd=check_controller.REPO,
                capture_output=True,
                text=True,
                check=True,
            )
            self.assertEqual(
                json.loads(fallback.stdout[fallback.stdout.index("{") :])["selected_steps"], ["notification"]
            )
            conflict = subprocess.run(
                ["make", "--no-print-directory", "regress", "TEST=notification", "TEST_LIST=control-smoke"],
                cwd=check_controller.REPO,
                capture_output=True,
                text=True,
            )
            self.assertNotEqual(conflict.returncode, 0)
            self.assertIn("Select either TEST or TEST_LIST", conflict.stderr)


class StepEvidenceTests(unittest.TestCase):
    def test_all_selected_steps_are_accounted_for_after_a_failure(self) -> None:
        cases = [
            ("failed", "import json,sys; json.dump({'status':'failed'}, open(sys.argv[1],'w')); sys.exit(1)", 5),
            ("timed_out", "import time; time.sleep(10)", 0.2),
            ("infrastructure_error", "print('no result produced')", 5),
        ]
        for expected, script, limit in cases:
            with self.subTest(expected=expected), tempfile.TemporaryDirectory() as scratch:
                evidence = Path(scratch) / "attempt"
                child_report = evidence / "original.json"
                steps = [
                    {
                        "name": name,
                        "argv": [sys.executable, "-c", script, str(child_report)],
                        "report": str(child_report),
                        "timeout_seconds": limit,
                    }
                    for name in ("first", "second")
                ]
                with (
                    mock.patch.object(check_controller, "plan", return_value=steps),
                    mock.patch.object(check_controller, "source", return_value={"dirty": False}),
                    mock.patch.dict("os.environ", DHENARA_AGENT_TOOL_STORAGE_ROOT=scratch),
                    mock.patch.object(
                        sys, "argv", ["check_controller", "--evidence", str(evidence), "--build-name", "t"]
                    ),
                    self.assertRaises(SystemExit) as error,
                ):
                    check_controller.main()
                self.assertNotEqual(error.exception.code, 0)
                aggregate = json.loads((evidence / "report.json").read_text())
                self.assertEqual(aggregate["status"], "failed")
                self.assertEqual([r["status"] for r in aggregate["steps"]], [expected, "not_run"])
                for record in aggregate["steps"]:
                    path = evidence / record["name"] / "step.json"
                    self.assertEqual(json.loads(path.read_text()), record)
                self.assertFalse((evidence / "second.log").exists())

    def test_source_change_invalidates_the_step_and_preserves_the_original_report(self) -> None:
        with tempfile.TemporaryDirectory() as scratch:
            evidence = Path(scratch) / "attempt"
            child = evidence / "child.json"
            steps = [
                {
                    "name": "one",
                    "argv": [
                        sys.executable,
                        "-c",
                        'from pathlib import Path; import sys; Path(sys.argv[1]).write_text(\'{"status":"passed"}\')',
                        str(child),
                    ],
                    "report": str(child),
                    "timeout_seconds": 5,
                }
            ]
            with (
                mock.patch.object(check_controller, "plan", return_value=steps),
                mock.patch.object(check_controller, "source", side_effect=[{"dirty": False}, {"dirty": True}]),
                mock.patch.dict("os.environ", DHENARA_AGENT_TOOL_STORAGE_ROOT=scratch),
                mock.patch.object(sys, "argv", ["check_controller", "--evidence", str(evidence), "--build-name", "t"]),
                self.assertRaises(SystemExit) as error,
            ):
                check_controller.main()
            self.assertNotEqual(error.exception.code, 0)
            aggregate = json.loads((evidence / "report.json").read_text())
            self.assertFalse(aggregate["source_unchanged"])
            self.assertEqual(aggregate["steps"][0]["status"], "infrastructure_error")
            self.assertEqual(json.loads((evidence / "one/step.json").read_text()), aggregate["steps"][0])
            self.assertEqual(json.loads(child.read_text())["status"], "passed")

    def test_sigterm_stops_simulator_descendants_and_publishes_the_step_outcome(self) -> None:
        # The child launcher exits on TERM. Its simulator ignores TERM and would
        # outlive both the launcher and the aggregate unless the group is stopped.
        launcher = """
import json, os, signal, subprocess, sys
from pathlib import Path
child = subprocess.Popen(
    [sys.executable, '-c', 'import os,signal,time;signal.signal(signal.SIGTERM,signal.SIG_IGN);'
     'print(os.getpid(),flush=True);time.sleep(20)'],
    stdout=subprocess.PIPE, text=True,
)
assert child.stdout is not None
Path(sys.argv[1]).write_text(json.dumps([os.getpid(), int(child.stdout.readline())]))
os.kill(os.getppid(), signal.SIGTERM)
child.wait()
"""
        driver = """
import json,sys
from pathlib import Path
from unittest import mock
sys.path.insert(0, sys.argv[1])
import check_controller
evidence, pid_file, launcher = sys.argv[2:]
steps = [
    dict(name=name, argv=[sys.executable, '-c', launcher, pid_file], report=evidence+'/child.json', timeout_seconds=10)
    for name in ['active', 'next']
]
sys.argv = ['check_controller', '--evidence', evidence, '--build-name', 'signal']
with (
    mock.patch.object(check_controller, 'plan', return_value=steps),
    mock.patch.object(check_controller, 'source', return_value={'dirty': False}),
):
    check_controller.main()
"""
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            evidence, pids = root / "attempt", root / "processes.json"
            try:
                parent = subprocess.run(
                    [
                        sys.executable,
                        "-c",
                        driver,
                        str(Path(check_controller.__file__).parent),
                        str(evidence),
                        str(pids),
                        launcher,
                    ],
                    env={**os.environ, "DHENARA_AGENT_TOOL_STORAGE_ROOT": temp},
                    timeout=12,
                    check=False,
                )
                self.assertEqual(parent.returncode, 128 + signal.SIGTERM)
                report = json.loads((evidence / "report.json").read_text())
                self.assertEqual(report["status"], "failed")
                self.assertIn("SIGTERM", report["error"])
                step = json.loads((evidence / "active/step.json").read_text())
                self.assertEqual(step["status"], "infrastructure_error")
                self.assertEqual(step["exit_code"], 128 + signal.SIGTERM)
                self.assertEqual(json.loads((evidence / "next/step.json").read_text())["status"], "not_run")
                for pid in json.loads(pids.read_text()):
                    path = Path(f"/proc/{pid}/stat")
                    if path.exists():
                        self.assertIn(path.read_text().split()[2], ("Z", "X"), f"Process {pid} survived SIGTERM")
            finally:
                if pids.is_file():
                    group, _ = json.loads(pids.read_text())
                    try:
                        os.killpg(group, signal.SIGKILL)
                    except ProcessLookupError:
                        pass
