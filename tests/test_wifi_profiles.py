from importlib.machinery import SourceFileLoader
from importlib.util import module_from_spec, spec_from_loader
from pathlib import Path
import subprocess
import sys
import types
import unittest
from unittest.mock import Mock, patch


loader = SourceFileLoader("wifi_helper", str(Path(__file__).resolve().parents[1] / "anyone-portal-helper"))
helper = module_from_spec(spec_from_loader(loader.name, loader))
loader.exec_module(helper)


def profile_settings(uuid, *, ssid=b"Library:West", key_mgmt="wpa-psk", timestamp=0):
    return {
        "connection": {"type": helper.WIRELESS, "id": "Custom name", "uuid": uuid,
                       "timestamp": timestamp},
        helper.WIRELESS: {"ssid": ssid},
        helper.SECURITY: {"key-mgmt": key_mgmt},
        "ipv4": {"method": "manual", "dns": [1234]},
    }


class WifiProfileTests(unittest.TestCase):
    def setUp(self):
        self.manager = Mock()
        self.manager.CheckpointCreate.return_value = "/checkpoint"
        self.profile = Mock()
        self.settings = profile_settings("original-uuid")
        self.profile.GetSecrets.return_value = {helper.SECURITY: {"psk": "old key", "psk-flags": 0}}
        dbus_module = types.SimpleNamespace(UInt32=int)
        self.enterContext(patch.dict(sys.modules, {"dbus": dbus_module}))

    def test_selects_current_personal_profile_by_ssid_bytes(self):
        device, active = Mock(), Mock()
        device.Get.side_effect = lambda _, key: "/active" if key == "ActiveConnection" else list(profiles)
        active.Get.return_value = "current"
        profiles = {key: Mock() for key in ("current", "newer", "enterprise", "different")}
        profiles["current"].GetSettings.return_value = profile_settings("current", key_mgmt="sae")
        profiles["newer"].GetSettings.return_value = profile_settings("newer", timestamp=10)
        profiles["enterprise"].GetSettings.return_value = profile_settings("enterprise", key_mgmt="wpa-eap")
        profiles["different"].GetSettings.return_value = profile_settings("different", ssid=b"Other")
        bus = Mock()
        bus.get_object.side_effect = lambda _name, path: {"/device": device, "/active": active, **profiles}[path]
        dbus = types.SimpleNamespace(Interface=lambda obj, _name: obj)
        match, settings = helper.saved_profile(bus, dbus, "/device", "Library:West")
        self.assertIs(match, profiles["current"])
        self.assertEqual(settings[helper.SECURITY]["key-mgmt"], "sae")
        self.assertIsNone(helper.saved_profile(bus, dbus, "/device", "Custom name"))

    def test_success_commits_only_after_verified_activation(self):
        steps = []
        self.profile.UpdateUnsaved.side_effect = lambda _settings: steps.append("trial")
        self.profile.Save.side_effect = lambda: steps.append("save")
        with patch.object(helper.subprocess, "run", side_effect=lambda *a, **k: steps.append("activate")) as run:
            helper.try_saved_password(self.manager, "/device", self.profile, self.settings, " new key! ")
        trial = self.profile.UpdateUnsaved.call_args.args[0]
        self.assertEqual(trial[helper.SECURITY]["psk"], " new key! ")
        self.assertEqual(trial["ipv4"], self.settings["ipv4"])
        self.assertEqual(steps, ["trial", "activate", "save"])
        self.assertIn("original-uuid", run.call_args.args[0])
        self.assertNotIn(" new key! ", run.call_args.args[0])
        self.manager.CheckpointDestroy.assert_called_once_with("/checkpoint")

    def test_bad_password_restores_secrets_and_previous_connection(self):
        with patch.object(helper.subprocess, "run", side_effect=subprocess.CalledProcessError(4, "nmcli")):
            with self.assertRaises(subprocess.CalledProcessError):
                helper.try_saved_password(self.manager, "/device", self.profile, self.settings, "wrong pass")
        trial, restored = (item.args[0] for item in self.profile.UpdateUnsaved.call_args_list)
        self.assertEqual(trial[helper.SECURITY]["psk"], "wrong pass")
        self.assertEqual(restored[helper.SECURITY]["psk"], "old key")
        self.assertEqual(restored["ipv4"], self.settings["ipv4"])
        self.profile.Save.assert_not_called()
        self.manager.CheckpointRollback.assert_called_once_with("/checkpoint")

    def test_empty_password_leaves_stored_key_to_networkmanager(self):
        with patch.object(helper, "connect_saved_wifi") as replace, patch.object(helper.subprocess, "run") as run:
            helper.wifi_connect({"ssid": "Library:West", "password": ""})
        replace.assert_not_called()
        self.assertEqual(run.call_args.kwargs["input"], "\n")


if __name__ == "__main__":
    unittest.main()
