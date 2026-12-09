import shutil
import subprocess
import unittest
from pathlib import Path


@unittest.skipUnless(shutil.which("bash"), "requires Bash")
class ImageTest(unittest.TestCase):
    def test_multiword_profiles_are_removed_by_uuid(self):
        script = r"""
source ./prepare_for_image.sh
nmcli() {
    case "$*" in
        "--terse --fields UUID connection show")
            echo wired
            if [[ ! -e "$fixture/deleted" ]]; then echo wifi; fi ;;
        "-g connection.type connection show uuid wired") echo 802-3-ethernet ;;
        "-g connection.id connection show uuid wired") echo Stick-Gateway ;;
        "-g connection.type connection show uuid wifi") echo 802-11-wireless ;;
        "-g connection.id connection show uuid wifi") echo "Mein WLAN" ;;
        "connection delete uuid wifi") touch "$fixture/deleted" ;;
        *) echo "Unexpected NetworkManager call: $*" >&2; return 2 ;;
    esac
}
fixture=$(mktemp -d)
trap 'rm -rf -- "$fixture"' EXIT
clear_network_profiles
test -e "$fixture/deleted"
"""
        subprocess.run(["bash", "-c", script], cwd=Path(__file__).resolve().parents[1], check=True)
