"""D03 firmware regression. flow-id:  bdd-id:  jump-id:  (no product UI)."""
import subprocess
import tempfile
import unittest
from pathlib import Path

ETC = Path(__file__).resolve().parent / 'luci-app-mosdns/root/etc'


class Ifup(unittest.TestCase):
    def exercise(self, during_sleep, expected, initial=0, custom=1, rc=0, on_restart=":", before_ifup=":"):
        with tempfile.TemporaryDirectory() as tmp:
            source = (ETC / 'init.d/mosdns').read_text()
            hook = (ETC / 'hotplug.d/iface/99-mosdns').read_text()
            # Mock router commands only. Use the real debounce, readiness and stop logic.
            script = r'''
ACTION=ifup INTERFACE=wan DEVICE=eth0 enabled=1 busy=0
uci() {
    case "$3" in
        *.enabled) echo "$enabled";;
        *.custom_local_dns) echo "$custom";;
        *.listen_port) echo 5335;;
        *.configfile) echo /var/etc/mosdns.json;;
    esac
}
logger() { :; }
flock() {
    [ "$2" = 1000 ] || return 0
    if [ "${transient_busy:-0}" = 1 ]; then transient_busy=0; return 1; fi
    [ "$busy" = 0 ]
}
pidof() { [ "$ready" = 1 ]; }
netstat() { echo 'udp 0 0 127.0.0.1:5335 0.0.0.0:* 42/mosdns'; }
config_load() { :; }
config_foreach() { :; }
mosdns_redirect() { :; }
mock_init() { echo "$*" >> calls; ON_RESTART; return "$rc"; }
mock_dns() { cat current-dns; }
complete_start() {
    ready=1
    _MOSDNS_INSTANCE_STARTED=1
    custom_local_dns=0
    local_dns=192.0.2.1
    echo "$1" > current-dns
    service_started || exit 2
}
sleep() { if [ "$1" = 2 ]; then DURING_SLEEP; fi; }
mkdir -p var/run var/log var/lock
touch var/run/mosdns.started
BEFORE_IFUP
''' + source + '\n(\n' + hook.replace('/etc/init.d/mosdns', 'mock_init').replace(
                '/usr/share/mosdns/mosdns.sh', 'mock_dns').replace(
                '\nexit 0\n', '\nwait\nexit 0\n') + '\n)\n'
            script = script.replace('BEFORE_IFUP', before_ifup).replace('DURING_SLEEP', during_sleep).replace('ON_RESTART', on_restart).replace('/var/', tmp + '/var/').replace(
                '/lib/functions/mosdns-health.sh', tmp + '/no-helper')
            script = script.replace('/proc/uptime', 'mock-uptime')
            subprocess.run(['bash', '-c', script], cwd=tmp, check=True, timeout=5,
                           env=dict(ready=str(initial), custom=str(custom), rc=str(rc), PATH='/usr/bin:/bin'))
            calls = Path(tmp, 'calls')
            log = Path(tmp, 'var/log/boot_net_diag.log').read_text()
            self.assertEqual(calls.read_text().splitlines() if calls.exists() else [], expected, log)
            if rc:
                self.assertIn('failed rc=7', log)

    def test_startup_completes(self):
        self.exercise('ready=1', [])

    def test_disabled(self):
        self.exercise('enabled=0', [])

    def test_stop(self):
        self.exercise('action=stop; stop_service', [])

    def test_busy(self):
        self.exercise('busy=1', [])

    def test_transient_busy_wan_change(self):
        self.exercise('transient_busy=1; complete_start 192.0.2.2', ['restart'], custom=0)

    def test_early_boot_waits_for_first_init(self):
        self.exercise(':', [], custom=0, before_ifup='rm var/run/mosdns.started; echo 22 > mock-uptime')

    def test_early_boot_dns_changed_after_init_started(self):
        self.exercise('complete_start 192.0.2.2', ['restart'], custom=0,
                      before_ifup='rm var/run/mosdns.started; echo 22 > mock-uptime; touch var/lock/mosdns_init.lock')

    def test_dynamic_already_current(self):
        self.exercise('complete_start 192.0.2.1', [], initial=1, custom=0)

    def test_wan_changes_during_restart(self):
        self.exercise(':', ['restart', 'restart'], initial=1, custom=0, on_restart='''
            if [ ! -f again ]; then
                touch again var/run/mosdns.ifup.pending
                complete_start 192.0.2.2
            fi''')

    def test_repeated_ifup_unchanged_during_restart(self):
        self.exercise(':', ['restart'], initial=1, custom=0, on_restart='''
            if [ ! -f again ]; then
                touch again var/run/mosdns.ifup.pending
                complete_start 192.0.2.1
            fi''')

    def test_static_healthy(self):
        self.exercise(':', [], initial=1)

    def test_still_down(self):
        self.exercise(':', ['restart'])

    def test_dynamic_healthy(self):
        self.exercise(':', ['restart'], initial=1, custom=0)

    def test_dynamic_startup_already_current(self):
        self.exercise('complete_start 192.0.2.1', [], custom=0)

    def test_dynamic_startup_wan_changed(self):
        self.exercise('complete_start 192.0.2.2', ['restart'], custom=0)

    def test_internal_stop_does_not_block_recovery(self):
        self.exercise('action=restart; stop_service', ['restart'])

    def test_static_switch_during_debounce(self):
        self.exercise('custom=1', [], initial=1, custom=0)

    def test_failure_visible(self):
        self.exercise(':', ['restart'], rc=7)


if __name__ == '__main__':
    unittest.main()
