import importlib.machinery
import importlib.util
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import app as portal


loader = importlib.machinery.SourceFileLoader(
    "portal_helper", str(Path(__file__).resolve().parents[1] / "anyone-portal-helper")
)
helper = importlib.util.module_from_spec(importlib.util.spec_from_loader(loader.name, loader))
loader.exec_module(helper)


class PortalTest(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        password = self.root / "password"
        password.write_text("test-only-password")
        for key, path in (("PASSWORD_FILE", password), ("STATE_DIR", self.root),
                          ("VERIFIED", self.root / "verified")):
            changer = patch.object(portal, key, path)
            changer.start()
            self.addCleanup(changer.stop)
        self.client = portal.app.test_client()
        self.auth = {"Authorization": "Basic YWRtaW46dGVzdC1vbmx5LXBhc3N3b3Jk"}
        session = self.client.get("/api/session", headers=self.auth)
        self.assertEqual(session.status_code, 200)
        self.post_headers = {**self.auth, "X-CSRF-Token": session.json["csrf_token"]}
        portal._proof_cache.clear()
        self.addCleanup(portal._proof_cache.clear)

    def test_authentication_and_write_protection(self):
        self.assertEqual(self.client.get("/api/mode").status_code, 401)
        with patch.object(portal, "_run_helper") as run:
            response = self.client.post("/wifi/connect", headers=self.auth, json={"ssid": "Office"})
            self.assertEqual(response.status_code, 403)
            run.assert_not_called()
        portal.PASSWORD_FILE.unlink()
        self.assertEqual(self.client.get("/api/mode", headers=self.auth).status_code, 503)

    def test_dashboard_and_mode_report_unavailable_tunnel(self):
        (self.root / "desired_mode").write_text("privacy")
        with patch.object(portal, "_cm_status_cached", return_value={"ok": False}):
            response = self.client.get("/", headers=self.auth)
            self.assertEqual(response.status_code, 200)
            self.assertIn(b"Traffic blocked", response.data)
            self.assertIn(b"Retry Privacy", response.data)
            self.assertIn(b'name="csrf_token"', response.data)
            state = self.client.get("/api/status", headers=self.auth)
            self.assertEqual(state.json["connection_state"], "blocked")

    def test_mode_and_kill_state(self):
        desired = self.root / "desired_mode"
        desired.write_text("privacy")
        portal.VERIFIED.touch()
        self.assertEqual(self.client.get("/api/mode", headers=self.auth).json["routing"], "ANYONE")
        (self.root / "killswitch_active").touch()
        self.assertEqual(self.client.get("/api/mode", headers=self.auth).json["routing"], "BLOCKED")
        desired.write_text("normal")
        (self.root / "killswitch_active").unlink()
        self.assertEqual(self.client.get("/api/mode", headers=self.auth).json["routing"], "DIRECT")

    def test_official_verdict_and_unavailable_check(self):
        (self.root / "desired_mode").write_text("privacy")
        portal.VERIFIED.touch()
        for data, expected in (({"IsAnon": False, "IP": "192.0.2.1"}, "disconnected"),
                               ({"IsAnon": True, "IP": "192.0.2.1"}, "connected"),
                               ({"IP": "192.0.2.1"}, "unverified"),
                               ({"IsAnon": "false", "IP": "192.0.2.1"}, "unverified")):
            with self.subTest(data=data), patch.object(portal.subprocess, "run") as run, \
                    patch.object(portal, "_cm_status_cached", return_value={"ok": True, "ready": True, "circuitsCached": 1}):
                portal._proof_cache.clear()
                run.return_value.stdout = json.dumps(data)
                result = self.client.get("/api/status", headers=self.auth).json
                self.assertEqual(result["connection_state"], expected)
                self.assertEqual(result["display_connected"], expected == "connected")

    def test_wifi_keeps_literal_values_and_secrets_off_command_line(self):
        credentials = {"ssid": "Library:West", "password": "two words with spaces "}
        with patch.object(portal, "_run_helper") as run:
            res = self.client.post("/wifi/connect", headers=self.post_headers, json=credentials)
            self.assertEqual(res.status_code, 200)
            run.assert_called_once_with("wifi-connect", data=credentials)
        with patch.object(helper, "connect_saved_wifi", return_value=False), patch.object(helper.subprocess, "run") as run:
            helper.wifi_connect(credentials)
            argv = run.call_args.args[0]
            self.assertIn(credentials["ssid"], argv)
            self.assertNotIn(credentials["password"], argv)
            self.assertEqual(run.call_args.kwargs["input"], credentials["password"] + "\n")

    def test_wifi_scan_preserves_escaped_ssids(self):
        results = helper.networks("no:Library\\:West\nyes:Library\\:West\nno:Back\\\\Room\n")
        self.assertEqual(results, [{"ssid": "Library:West", "connected": True},
                                   {"ssid": "Back\\Room", "connected": False}])

    def test_invalid_killswitch_input_does_not_change_state(self):
        with patch.object(portal, "_run_helper") as run:
            response = self.client.post("/api/killswitch/set", headers=self.post_headers, json={"enabled": "false"})
            self.assertEqual(response.status_code, 400)
            run.assert_not_called()


if __name__ == "__main__":
    unittest.main()
