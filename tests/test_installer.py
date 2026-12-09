"""Regression checks for effective Pi Zero 2 W boot settings."""
from pathlib import Path
import shutil
import subprocess
import unittest


ROOT = Path(__file__).resolve().parents[1]
AWK = shutil.which("awk")
if not AWK:
    git_awk = Path("C:/Program Files/Git/usr/bin/awk.exe")
    if git_awk.is_file():
        AWK = str(git_awk)


@unittest.skipUnless(AWK, "awk is required for the Pi boot configuration test")
class BootConfigTests(unittest.TestCase):
    def render(self, config):
        return subprocess.run(
            [AWK, "-f", str(ROOT / "boot-config.awk")],
            input=config, text=True, capture_output=True, check=True,
        ).stdout

    def test_scoped_host_overlay_does_not_skip_zero2_peripheral(self):
        stock = "[cm4]\notg_mode=1\n[cm5]\ndtoverlay=dwc2,dr_mode=host\n[all]\n"
        result = self.render(stock)
        self.assertIn(stock, result)
        self.assertEqual(result.count("dtoverlay=dwc2,dr_mode=peripheral"), 1)
        self.assertEqual(self.render(result), result)

    def test_last_board_specific_section_does_not_capture_overlay(self):
        stock = "[all]\ndtoverlay=dwc2\n[pi5]\ndtoverlay=unrelated\n"
        result = self.render(stock)
        section, _, last_settings = result.rpartition("[")
        self.assertIn("[pi5]\ndtoverlay=unrelated", section)
        self.assertTrue(last_settings.startswith("all]"))
        self.assertNotIn("dtoverlay=dwc2\n", result)
        self.assertIn("dtoverlay=dwc2,dr_mode=peripheral", last_settings)
        self.assertEqual(self.render(result), result)
