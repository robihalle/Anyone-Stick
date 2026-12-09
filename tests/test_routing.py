"""Exercise the rules generator and state migration without changing host networking."""
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]
BASH = shutil.which("bash", path=r"C:\Program Files\Git\bin") if os.name == "nt" else None
BASH = BASH or shutil.which("bash")


@unittest.skipUnless(BASH, "Bash is required to exercise the routing scripts")
class RoutingTests(unittest.TestCase):
    def shell(self, script, directory=None):
        env = os.environ.copy()
        if directory is not None:
            env["TEST_STATE"] = Path(directory).as_posix()
        return subprocess.run(
            [BASH, "-c", 'source ./anyone_routing.sh\n' + script],
            cwd=ROOT, env=env, text=True, capture_output=True, check=True,
        ).stdout

    def rules(self, mode, kill):
        return self.shell(f"routing_rules {mode} {kill}")

    def test_privacy_keeps_management_and_refuses_direct_forwarding(self):
        rules = self.rules("privacy", "off")
        self.assertIn("udp sport 68 udp dport 67 accept", rules)
        self.assertIn("tcp dport { 22, 53, 80 } accept", rules)
        self.assertIn('iifname != "usb0" ip daddr 192.168.7.1 drop', rules)
        self.assertIn("dnat ip to 127.0.0.1:9053", rules)
        self.assertIn("th dport 53 reject", rules)
        self.assertIn("dnat ip to 127.0.0.1:9040", rules)
        forward = rules.split("chain forward {")[1].split("chain output {")[0]
        self.assertIn('iifname "usb0" drop', forward)
        self.assertNotIn("ct state established,related accept", forward)
        self.assertNotIn("masquerade", rules)

    def test_waiting_for_privacy_never_installs_direct_nat(self):
        rules = self.rules("blocked", "off")
        self.assertNotIn("masquerade", rules)
        self.assertNotIn("dnat ip to 127.0.0.1:9040", rules)
        self.assertIn('iifname "usb0" drop', rules)
        self.assertIn("th dport 53 reject", rules)

    def test_kill_switch_blocks_even_established_egress_in_all_modes(self):
        for mode in ("normal", "privacy", "blocked"):
            with self.subTest(mode=mode):
                rules = self.rules(mode, "on")
                self.assertIn("jump kill_active", rules)
                self.assertNotIn("ct state established,related accept", rules)
                self.assertNotIn("masquerade", rules)
                self.assertIn('oifname "usb0" ip saddr 192.168.7.1 tcp sport { 22, 53, 80 } accept', rules)
                self.assertIn('iifname "usb0" drop', rules)
        normal = self.rules("normal", "off")
        self.assertIn("masquerade", normal)
        self.assertNotIn("jump kill_active", normal)

    @unittest.skipUnless(sys.platform == "linux" and shutil.which("nft") and shutil.which("unshare"),
                         "requires Linux nftables and network namespaces")
    def test_all_kernel_transactions(self):
        if subprocess.run(["unshare", "--net", "true"], capture_output=True).returncode:
            self.skipTest("network namespace creation requires CAP_SYS_ADMIN")
        # The kernel loads each transaction in an isolated namespace. Replacing
        # the previous mode also exercises the idempotent table creation/removal.
        subprocess.run(["unshare", "--net", BASH, "-c", """
source ./anyone_routing.sh
for mode in normal blocked privacy; do
    for kill in on off; do
        routing_rules "$mode" "$kill" | nft -f -
        nft list table inet anyone_stick >/dev/null
        if [[ "$kill" == on ]]; then nft list chain inet anyone_stick kill_active >/dev/null
        elif nft list chain inet anyone_stick kill_active 2>/dev/null; then exit 1; fi
    done
done
"""], cwd=ROOT, check=True)

    def test_boot_migrates_an_active_legacy_filter_and_kill_switch(self):
        with tempfile.TemporaryDirectory() as state:
            self.shell("""
STATE_DIR="$TEST_STATE"; DESIRED="$STATE_DIR/desired_mode"
KILL="$STATE_DIR/killswitch_active"; VERIFIED="$STATE_DIR/runtime_verified"
iptables() {
    case " $* " in
        *" --to-ports 9040 "*|*" -j ANYONE_KS "*) return 0 ;;
        *) return 1 ;;
    esac
}
initialize_state
[[ "$(desired_mode)" == privacy && "$(effective_mode)" == blocked && "$(kill_state)" == on ]]
write_state "$DESIRED" normal
initialize_state
[[ "$(desired_mode)" == normal && "$(kill_state)" == on ]]
""", directory=state)

    def test_persistent_choice_and_runtime_confirmation_remain_distinct(self):
        with tempfile.TemporaryDirectory() as state:
            self.shell("""
STATE_DIR="$TEST_STATE"; DESIRED="$STATE_DIR/desired_mode"
KILL="$STATE_DIR/killswitch_active"; VERIFIED="$STATE_DIR/runtime_verified"
iptables() { return 1; }
touch "$STATE_DIR/privacy_verified"
initialize_state
[[ "$(desired_mode)" == privacy && "$(effective_mode)" == blocked ]]
[[ ! -e "$STATE_DIR/privacy_verified" ]]
write_state "$VERIFIED" confirmed
[[ "$(effective_mode)" == privacy ]]
rm -f -- "$VERIFIED"
[[ "$(effective_mode)" == blocked ]]
write_state "$DESIRED" normal
initialize_state
[[ "$(effective_mode)" == normal ]]
write_state "$DESIRED" corrupt
[[ "$(effective_mode)" == blocked ]]
""", directory=state)
