"""Tests for scripts/headless_run.sh and scripts/check_access.sh (stdlib unittest only).

The agent CLI is replaced by a recorded stand-in, and Hugging Face by a local HTTP
server, so the tests need bash, jq and curl but no network, Docker or login.
"""
import http.server
import json
import os
import shutil
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from pathlib import Path

SKILLS = Path(__file__).resolve().parents[1]
RUNNER = SKILLS / "scripts" / "headless_run.sh"
CHECKER = SKILLS / "scripts" / "check_access.sh"
HAVE_TOOLS = all(shutil.which(t) for t in ("bash", "jq", "curl"))

# Stand-in for `claude` / `codex`. Behaviour per call is chosen by FAKE_SCENARIO and
# the number of agent runs so far; every call is appended to CALL_LOG.
FAKE_AGENT = r'''
import json, os, pathlib, sys
args = sys.argv[1:]
log = pathlib.Path(os.environ["CALL_LOG"])
with log.open("a") as f:
    f.write(json.dumps({"argv": args, "stop_after": os.environ.get("REIMPLEMENT_STOP_AFTER"),
                        "headless": os.environ.get("PAPER_REPRODUCER_HEADLESS")}) + "\n")
scenario = os.environ.get("FAKE_SCENARIO", "finish")
prompt = args[args.index("-p") + 1] if "-p" in args else ""
if prompt == "Reply with OK.":
    if scenario == "auth":
        print(json.dumps({"type": "result", "is_error": True, "result": "OAuth token has expired. Please run /login"}))
        sys.exit(1)
    print(json.dumps({"type": "result", "is_error": False, "result": "OK"}))
    sys.exit(0)
runs = sum(1 for line in log.read_text().splitlines()
           if "Reply with OK." not in line and not json.loads(line)["argv"][:1] == ["login"])
def emit(obj):
    print(json.dumps(obj), flush=True)
def finish():
    reports = pathlib.Path("reports"); reports.mkdir(exist_ok=True)
    (reports / "report.json").write_text(json.dumps({"status": "success"}))
    (reports / "report.html").write_text("<html>done</html>")
emit({"type": "system", "subtype": "init", "session_id": "S1"})
if scenario == "finish":
    finish()
elif scenario in ("stop_then_finish", "hf401"):
    if runs >= 2:
        finish()
    elif scenario == "hf401":
        emit({"type": "result", "is_error": False, "result": "Weights returned 401 Unauthorized from Hugging Face; will retry."})
elif scenario == "auth_midrun":
    emit({"type": "result", "is_error": True, "result": "Invalid API key. Please run /login"})
    sys.exit(1)
elif scenario == "limit":
    if runs >= 2:
        finish()
    else:
        emit({"type": "rate_limit_event", "rate_limit_info": {"status": "rejected"}})
        emit({"type": "result", "is_error": True, "result": "Claude AI usage limit reached"})
        sys.exit(1)
elif scenario == "phase1":
    if os.environ.get("REIMPLEMENT_STOP_AFTER") == "phase1":
        reports = pathlib.Path("reports"); reports.mkdir(exist_ok=True)
        (reports / "analysis.json").write_text(os.environ.get("FAKE_ANALYSIS", "{}"))
    else:
        finish()
elif scenario == "never":
    emit({"type": "result", "is_error": False, "result": "I will wait for training."})
emit({"type": "result", "is_error": False, "result": "turn ended"})
'''


class FakeHub(http.server.BaseHTTPRequestHandler):
    """Minimal Hugging Face: o/public is open, o/gated opens once `granted` exists."""

    granted_flag: Path

    def _send(self, code, body=b""):
        self.send_response(code)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)

    def do_GET(self):
        if self.path in ("/api/models/o/public", "/api/models/o/gated", "/api/datasets/o/data"):
            self._send(200, json.dumps({"siblings": [{"rfilename": ".gitattributes"},
                                                     {"rfilename": "config.json"}]}).encode())
        else:
            self._send(401)

    def do_HEAD(self):
        if self.path.startswith("/o/public/resolve/") or self.path.startswith("/datasets/o/data/resolve/"):
            self._send(302)
        elif self.path.startswith("/o/gated/resolve/"):
            self._send(302 if self.granted_flag.exists() else 403)
        else:
            self._send(404)

    def log_message(self, *args):
        pass


@unittest.skipUnless(HAVE_TOOLS, "needs bash, jq and curl")
class HeadlessTestCase(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.repo = self.tmp / "work" / "demo"
        self.repo.mkdir(parents=True)
        self.bin = self.tmp / "bin"
        self.bin.mkdir()
        for name in ("claude", "codex"):
            script = self.bin / name
            script.write_text(f"#!{sys.executable}\n{FAKE_AGENT}")
            script.chmod(0o755)
        self.run_dir = self.tmp / "runs" / "demo"
        self.granted = self.tmp / "granted"
        handler = type("Hub", (FakeHub,), {"granted_flag": self.granted})
        self.server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), handler)
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        self.addCleanup(self.server.server_close)
        self.addCleanup(self.server.shutdown)
        self.env = {
            "PATH": f"{self.bin}:{os.environ['PATH']}",
            "HOME": str(self.tmp),
            "CALL_LOG": str(self.tmp / "calls.jsonl"),
            "PAPER_REPRODUCER_RUN_DIR": str(self.run_dir),
            "PAPER_REPRODUCER_SKILLS_DIR": str(SKILLS),
            "PAPER_REPRODUCER_LIMIT_WAIT_S": "0",
            "HF_ENDPOINT": f"http://127.0.0.1:{self.server.server_address[1]}",
            "MANUAL_ASSETS_ROOT": str(self.tmp / "assets"),
        }

    def runner(self, *args, **env):
        return subprocess.run(["bash", str(RUNNER), *args], cwd=self.repo,
                              env={**self.env, **env}, text=True, capture_output=True, timeout=60)

    def calls(self):
        path = Path(self.env["CALL_LOG"])
        return [json.loads(l) for l in path.read_text().splitlines()] if path.exists() else []

    def agent_calls(self):
        # the login checks (claude -p "Reply with OK.", codex login status) are not agent runs
        return [c for c in self.calls() if "Reply with OK." not in c["argv"] and c["argv"][:1] != ["login"]]

    def state(self):
        return json.loads((self.run_dir / "status.json").read_text())


class TestHeadlessRunner(HeadlessTestCase):
    def test_finishes_in_one_run(self):
        result = self.runner("--model", "m", "--effort", "high", FAKE_SCENARIO="finish")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        state = self.state()
        self.assertEqual(state["state"], "done")
        self.assertEqual(state["report_status"], "success")
        self.assertEqual(state["session_id"], "S1")
        (call,) = self.agent_calls()
        argv = call["argv"]
        self.assertEqual(argv[argv.index("-p") + 1], "/paper-reproduce:reimplement")
        self.assertIn("--dangerously-skip-permissions", argv)
        self.assertEqual(argv[argv.index("--plugin-dir") + 1], str(SKILLS))
        self.assertEqual(argv[argv.index("--model") + 1], "m")
        self.assertEqual(call["headless"], "1")

    def test_resumes_the_same_session_after_an_early_stop(self):
        result = self.runner(FAKE_SCENARIO="stop_then_finish")
        self.assertEqual(result.returncode, 0, result.stdout)
        first, second = self.agent_calls()
        self.assertNotIn("--resume", first["argv"])
        self.assertEqual(second["argv"][second["argv"].index("--resume") + 1], "S1")
        self.assertIn("Continue", second["argv"][second["argv"].index("-p") + 1])
        self.assertEqual(self.state()["resumes"], 1)

    def test_hf_401_in_a_normal_turn_is_not_a_login_problem(self):
        result = self.runner(FAKE_SCENARIO="hf401")
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertEqual(self.state()["state"], "done")

    def test_logged_out_cli_stops_before_any_run(self):
        result = self.runner(FAKE_SCENARIO="auth")
        self.assertEqual(result.returncode, 20, result.stdout)
        self.assertEqual(self.state()["state"], "needs_login")
        self.assertEqual(self.agent_calls(), [])

    def test_login_lost_mid_run_stops_with_needs_login(self):
        result = self.runner(FAKE_SCENARIO="auth_midrun")
        self.assertEqual(result.returncode, 20, result.stdout)
        self.assertEqual(self.state()["state"], "needs_login")
        self.assertEqual(len(self.agent_calls()), 1)

    def test_usage_limit_waits_then_resumes(self):
        result = self.runner(FAKE_SCENARIO="limit")
        self.assertEqual(result.returncode, 0, result.stdout)
        state = self.state()
        self.assertEqual((state["state"], state["limit_waits"], state["resumes"]), ("done", 1, 0))

    def test_resumes_are_bounded(self):
        result = self.runner(FAKE_SCENARIO="never", PAPER_REPRODUCER_MAX_RESUMES="2")
        self.assertEqual(result.returncode, 21, result.stdout)
        self.assertEqual(self.state()["state"], "failed")
        self.assertEqual(len(self.agent_calls()), 3)

    def test_restart_keeps_earlier_agent_logs(self):
        self.run_dir.mkdir(parents=True)
        (self.run_dir / "agent-1.jsonl").write_text("earlier run\n")
        result = self.runner(FAKE_SCENARIO="finish")
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertEqual((self.run_dir / "agent-1.jsonl").read_text(), "earlier run\n")
        self.assertTrue((self.run_dir / "agent-2.jsonl").exists())

    def test_existing_report_is_not_redone(self):
        (self.repo / "reports").mkdir()
        (self.repo / "reports" / "report.json").write_text('{"status": "partial"}')
        (self.repo / "reports" / "report.html").write_text("<html></html>")
        result = self.runner(FAKE_SCENARIO="finish")
        self.assertEqual(result.returncode, 0)
        self.assertEqual(self.agent_calls(), [])

    def test_codex_uses_exec_and_resume(self):
        result = self.runner(FAKE_SCENARIO="stop_then_finish", PAPER_REPRODUCER_AGENT="codex")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        first, second = self.agent_calls()
        self.assertEqual(first["argv"][0], "exec")
        self.assertEqual(first["argv"][-1], "$paper-reproduce:reimplement")
        self.assertIn("--dangerously-bypass-approvals-and-sandbox", first["argv"])
        self.assertEqual(second["argv"][:2], ["exec", "resume"])

    def test_check_access_stops_after_phase1(self):
        analysis = {"access_requirements": [
            {"name": "Gated weights", "kind": "hf_gated", "hf_repo": "o/gated", "needed_for": "inference"}]}
        result = self.runner(FAKE_SCENARIO="phase1", HEADLESS_MODE="check-access",
                             FAKE_ANALYSIS=json.dumps(analysis))
        self.assertEqual(result.returncode, 10, result.stdout)
        (call,) = self.agent_calls()
        self.assertEqual(call["stop_after"], "phase1")
        state = self.state()
        self.assertEqual(state["state"], "access_checked")
        self.assertEqual(state["blocking"], ["Gated weights"])
        self.assertIn("Gated weights", (self.repo / "reports" / "access.md").read_text())
        self.assertFalse((self.repo / "reports" / "report.json").exists())

    def test_wait_access_waits_for_the_grant_then_continues(self):
        analysis = {"access_requirements": [
            {"name": "Gated weights", "kind": "hf_gated", "hf_repo": "o/gated", "needed_for": "inference"}]}
        threading.Timer(2.0, self.granted.touch).start()
        result = self.runner(FAKE_SCENARIO="phase1", WAIT_ACCESS="1", ACCESS_POLL_S="1",
                             FAKE_ANALYSIS=json.dumps(analysis))
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        first, second = self.agent_calls()
        self.assertEqual(first["stop_after"], "phase1")
        self.assertIsNone(second["stop_after"])
        prompt = second["argv"][second["argv"].index("-p") + 1]
        self.assertIn("now granted", prompt)
        self.assertEqual(second["argv"][second["argv"].index("--resume") + 1], "S1")
        self.assertEqual(self.state()["state"], "done")

    def test_wait_access_gives_up_after_the_limit(self):
        analysis = {"access_requirements": [
            {"name": "Gated weights", "kind": "hf_gated", "hf_repo": "o/gated", "needed_for": "inference"}]}
        result = self.runner(FAKE_SCENARIO="phase1", WAIT_ACCESS="1", ACCESS_POLL_S="1",
                             ACCESS_WAIT_MAX_S="2", FAKE_ANALYSIS=json.dumps(analysis))
        self.assertEqual(result.returncode, 23, result.stdout)
        self.assertEqual(self.state()["state"], "failed")
        self.assertEqual(len(self.agent_calls()), 1)


class TestCheckAccess(HeadlessTestCase):
    def check(self, analysis, **env):
        reports = self.repo / "reports"
        reports.mkdir(exist_ok=True)
        (reports / "analysis.json").write_text(json.dumps(analysis))
        result = subprocess.run(["bash", str(CHECKER), "--quiet"], cwd=self.repo,
                                env={**self.env, **env}, text=True, capture_output=True, timeout=60)
        return result, json.loads((reports / "access.json").read_text())

    def statuses(self, access):
        return {item["name"]: item["status"] for item in access["items"]}

    def test_statuses_and_blocking_rules(self):
        (self.tmp / "assets" / "smpl").mkdir(parents=True)
        (self.tmp / "assets" / "smpl" / "SMPL_NEUTRAL.pkl").write_text("x")
        analysis = {
            "access_requirements": [
                {"name": "open", "kind": "hf_gated", "hf_repo": "o/public", "needed_for": "inference"},
                {"name": "gated", "kind": "hf_gated", "hf_repo": "o/gated", "needed_for": "inference"},
                {"name": "gated-claims", "kind": "hf_gated", "hf_repo": "o/gated", "needed_for": "claims"},
                {"name": "dataset", "kind": "hf_gated", "hf_repo": "o/data", "hf_repo_type": "dataset", "needed_for": "custom"},
                {"name": "typo", "kind": "hf_gated", "hf_repo": "o/typo", "needed_for": "inference"},
                {"name": "form", "kind": "registration", "url": "https://example.test/form", "needed_for": "claims"},
            ],
            "manual_assets": [
                {"display_name": "SMPL", "repo_expected_path": "a", "registry_candidate": "smpl/SMPL_NEUTRAL.pkl", "required_for_claims": []},
                {"display_name": "MANO", "repo_expected_path": "b", "registry_candidate": "mano/MANO_RIGHT.pkl", "required_for_claims": []},
            ],
        }
        result, access = self.check(analysis)
        self.assertEqual(result.returncode, 10, result.stderr)
        self.assertEqual(self.statuses(access), {
            "open": "granted", "gated": "not_granted", "gated-claims": "not_granted",
            "dataset": "granted", "typo": "not_found", "form": "manual_check",
            "SMPL": "present", "MANO": "missing",
        })
        # claims-only items do not hold up an inference-level run; a missing manual
        # asset never does (the container cannot see a newly placed file anyway)
        self.assertEqual(access["blocking"], ["gated"])
        _, full = self.check(analysis, REPRODUCE_LEVEL="full")
        self.assertEqual(full["blocking"], ["gated", "gated-claims"])

    def test_granted_access_unblocks(self):
        self.granted.touch()
        result, access = self.check({"access_requirements": [
            {"name": "gated", "kind": "hf_gated", "hf_repo": "o/gated", "needed_for": "inference"}]})
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(access["blocking"], [])

    def test_weights_in_the_hf_cache_unblock_a_gated_repo(self):
        item = {"name": "gated", "kind": "hf_gated", "hf_repo": "o/gated", "needed_for": "inference"}
        snapshot = self.tmp / "hf" / "hub" / "models--o--gated" / "snapshots" / "abc"
        snapshot.mkdir(parents=True)
        (snapshot / "config.json").write_text("{}")
        result, access = self.check({"access_requirements": [item]}, HF_HOME=str(self.tmp / "hf"))
        self.assertEqual((result.returncode, access["blocking"]), (10, ["gated"]))  # a config alone is not the model
        (snapshot / "sub").mkdir()
        (snapshot / "sub" / "model.ckpt").write_text("x")
        result, access = self.check({"access_requirements": [item]}, HF_HOME=str(self.tmp / "hf"))
        self.assertEqual((result.returncode, access["blocking"]), (0, []), result.stderr)
        self.assertEqual((access["items"][0]["status"], access["items"][0]["local_path"]), ("present", str(snapshot)))
        self.assertIn(str(snapshot), (self.repo / "reports" / "access.md").read_text())

    def test_nothing_to_request(self):
        result, access = self.check({"repo_name": "x"})
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(access["items"], [])
        self.assertIn("ありません", (self.repo / "reports" / "access.md").read_text())

    def test_unreadable_analysis_is_an_error(self):
        (self.repo / "reports").mkdir()
        (self.repo / "reports" / "analysis.json").write_text("{not json")
        result = subprocess.run(["bash", str(CHECKER)], cwd=self.repo, env=self.env,
                                text=True, capture_output=True, timeout=30)
        self.assertEqual(result.returncode, 2)


if __name__ == "__main__":
    unittest.main()
