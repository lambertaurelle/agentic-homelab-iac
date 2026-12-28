#!/usr/bin/env python3
"""Unit tests for scripts/promote-agy-conversation.sh."""

from http.server import BaseHTTPRequestHandler, HTTPServer
import json
import os
from pathlib import Path
import subprocess
import tempfile
import threading
import unittest


REPO_ROOT = Path(__file__).resolve().parents[1]
SCRIPT_PATH = REPO_ROOT / "scripts" / "promote-agy-conversation.sh"


class PromoteAgyConversationTests(unittest.TestCase):
    def setUp(self):
        self.tmpdir = tempfile.TemporaryDirectory()
        self.app_dir = Path(self.tmpdir.name)
        (self.app_dir / "daemon").mkdir(parents=True, exist_ok=True)
        (self.app_dir / "annotations").mkdir(parents=True, exist_ok=True)

    def tearDown(self):
        self.tmpdir.cleanup()

    def _run_script(self, args, extra_env=None):
        env = os.environ.copy()
        env["AGY_APP_DIR"] = str(self.app_dir)
        env["AGY_DAEMON_JSON"] = str(self.app_dir / "daemon" / "cli-server.json")
        env["AGY_ANNOTATIONS_DIR"] = str(self.app_dir / "annotations")
        env["AGY_SKIP_SYSTEMCTL"] = "true"
        if extra_env:
            env.update(extra_env)
        return subprocess.run(
            [str(SCRIPT_PATH), *args],
            env=env,
            capture_output=True,
            text=True,
            check=False,
        )

    def test_rejects_invalid_uuid(self):
        for bad_id in ("session-pending", "", "not-a-uuid", "12345678-1234-1234-1234-12345678901"):
            proc = self._run_script([bad_id, "Valid Title"])
            self.assertEqual(proc.returncode, 2, f"Expected exit 2 for {bad_id!r}, got {proc.returncode}")

        proc_empty_title = self._run_script(["11111111-1111-4111-8111-111111111111", ""])
        self.assertEqual(proc_empty_title.returncode, 2)

    def test_dry_run_no_side_effects(self):
        conv_id = "11111111-1111-4111-8111-111111111111"
        requests_seen = []

        class RecordingHandler(BaseHTTPRequestHandler):
            def do_POST(self):
                requests_seen.append(self.path)
                self.send_response(200)
                self.end_headers()

            def log_message(self, fmt, *args):
                pass

        server = HTTPServer(("127.0.0.1", 0), RecordingHandler)
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            daemon_json = self.app_dir / "daemon" / "cli-server.json"
            daemon_json.write_text(
                json.dumps({"pid": os.getpid(), "port": server.server_port, "csrfToken": "tok-dry"}),
                encoding="utf-8",
            )
            proc = self._run_script(["--dry-run", conv_id, "Dry Run Plan"])
        finally:
            server.shutdown()
            server.server_close()

        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertIn("[DRY-RUN]", proc.stdout)
        self.assertEqual(requests_seen, [])
        self.assertFalse((self.app_dir / "annotations" / f"{conv_id}.pbtxt").exists())

    def _run_against_mock_server(self, conv_id, title, expected_header, get_annotations, on_update=None):
        captured_calls = []

        class MockLanguageServer(BaseHTTPRequestHandler):
            def do_POST(self):
                length = int(self.headers.get("Content-Length", "0"))
                raw_body = self.rfile.read(length).decode("utf-8")
                captured_calls.append(
                    {
                        "path": self.path,
                        "connect_version": self.headers.get("Connect-Protocol-Version"),
                        "csrf": self.headers.get("x-antigravity-csrf-token"),
                        "body": json.loads(raw_body),
                    }
                )
                if self.path == "/exa.language_server_pb.LanguageServerService/UpdateConversationAnnotations":
                    if on_update is not None:
                        on_update()
                    resp = {}
                elif self.path == "/product.v1.ConversationService/GetConversation":
                    resp = {"conversationId": conv_id, "annotations": get_annotations}
                else:
                    self.send_response(404)
                    self.end_headers()
                    return

                payload = json.dumps(resp).encode("utf-8")
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(payload)))
                self.end_headers()
                self.wfile.write(payload)

            def log_message(self, fmt, *args):
                pass

        server = HTTPServer(("127.0.0.1", 0), MockLanguageServer)
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            daemon_json = self.app_dir / "daemon" / "cli-server.json"
            daemon_json.write_text(
                json.dumps({"pid": os.getpid(), "port": server.server_port, "csrfToken": expected_header}),
                encoding="utf-8",
            )
            proc = self._run_script([conv_id, title])
        finally:
            server.shutdown()
            server.server_close()

        return proc, captured_calls

    def test_rpc_promotion_happy_path(self):
        conv_id = "11111111-1111-4111-8111-111111111111"
        title = "Weekly Audit Plan (2026-01-14)"
        expected_header = "mock-header-val"
        ann_path = self.app_dir / "annotations" / f"{conv_id}.pbtxt"

        def write_pbtxt():
            # Live agy 1.6.4 GetConversation only returns {"title": ...};
            # interactively_resumed:true is persisted in the .pbtxt file on disk.
            ann_path.write_text(
                f'title:"{title}"  plan_execute:true  interactively_resumed:true\n',
                encoding="utf-8",
            )

        proc, captured_calls = self._run_against_mock_server(
            conv_id=conv_id,
            title=title,
            expected_header=expected_header,
            get_annotations={"title": title},
            on_update=write_pbtxt,
        )

        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertIn("via Connect RPC", proc.stdout)
        self.assertNotIn(expected_header, proc.stdout)
        self.assertNotIn(expected_header, proc.stderr)
        self.assertEqual(len(captured_calls), 2)

        update_call, get_call = captured_calls
        self.assertEqual(
            update_call["path"],
            "/exa.language_server_pb.LanguageServerService/UpdateConversationAnnotations",
        )
        self.assertEqual(update_call["connect_version"], "1")
        self.assertEqual(update_call["csrf"], expected_header)
        self.assertEqual(
            update_call["body"],
            {
                "cascadeId": conv_id,
                "annotations": {"title": title, "interactivelyResumed": True},
                "mergeAnnotations": True,
            },
        )

        self.assertEqual(get_call["path"], "/product.v1.ConversationService/GetConversation")
        self.assertEqual(get_call["connect_version"], "1")
        self.assertEqual(get_call["csrf"], expected_header)
        self.assertEqual(get_call["body"], {"conversationId": conv_id})

    def test_rpc_verification_detects_missing_pbtxt_flag_and_repairs(self):
        conv_id = "33333333-3333-4333-8333-333333333333"
        title = "Morning SRE Remediation Plan (2026-01-15)"
        ann_path = self.app_dir / "annotations" / f"{conv_id}.pbtxt"
        ann_path.write_text("plan_execute:true\n", encoding="utf-8")

        proc, captured_calls = self._run_against_mock_server(
            conv_id=conv_id,
            title=title,
            expected_header="mock-header-detect",
            get_annotations={"title": title},
        )

        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertEqual(len(captured_calls), 2)
        self.assertIn("missing interactively_resumed:true", proc.stderr)
        self.assertIn("Falling back to atomic .pbtxt promotion", proc.stderr)
        self.assertIn(".pbtxt fallback", proc.stdout)

        content = ann_path.read_text(encoding="utf-8")
        self.assertIn("plan_execute:true", content)
        self.assertIn("interactively_resumed:true", content)
        self.assertIn(f'title:"{title}"', content)

    def test_rpc_verification_detects_false_interactively_resumed_and_repairs(self):
        conv_id = "44444444-4444-4444-8444-444444444444"
        title = "Morning SRE Remediation Plan (2026-01-15)"
        ann_path = self.app_dir / "annotations" / f"{conv_id}.pbtxt"
        ann_path.write_text("plan_execute:true\n", encoding="utf-8")

        proc, _ = self._run_against_mock_server(
            conv_id=conv_id,
            title=title,
            expected_header="mock-header-false",
            get_annotations={"title": title, "interactivelyResumed": False},
        )

        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertIn("interactivelyResumed is not true", proc.stderr)
        self.assertIn(".pbtxt fallback", proc.stdout)
        content = ann_path.read_text(encoding="utf-8")
        self.assertIn("interactively_resumed:true", content)

    def test_pbtxt_fallback_preserves_plan_execute(self):
        conv_id = "22222222-2222-4222-8222-222222222222"
        ann_path = self.app_dir / "annotations" / f"{conv_id}.pbtxt"
        ann_path.write_text(
            'last_user_view_time:{seconds:1768464000  nanos:895000000}  plan_execute:true',
            encoding="utf-8",
        )

        # Bind then close an ephemeral port so connection is guaranteed refused
        class DummyHandler(BaseHTTPRequestHandler):
            pass

        server = HTTPServer(("127.0.0.1", 0), DummyHandler)
        closed_port = server.server_port
        server.server_close()

        daemon_json = self.app_dir / "daemon" / "cli-server.json"
        daemon_json.write_text(
            json.dumps({"pid": os.getpid(), "port": closed_port, "csrfToken": "tok-fallback"}),
            encoding="utf-8",
        )

        title = 'Morning "SRE" Remediation \\ Plan (2026-01-15)'
        proc = self._run_script([conv_id, title])
        self.assertEqual(proc.returncode, 0, proc.stderr)

        content = ann_path.read_text(encoding="utf-8")
        self.assertIn("plan_execute:true", content)
        self.assertIn("last_user_view_time:{seconds:1768464000  nanos:895000000}", content)
        self.assertIn("interactively_resumed:true", content)
        self.assertIn('title:"Morning \\"SRE\\" Remediation \\\\ Plan (2026-01-15)"', content)


if __name__ == "__main__":
    unittest.main()
