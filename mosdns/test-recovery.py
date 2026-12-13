"""D03 firmware-only interleavings. flow-id:  bdd-id:  jump-id:  (no product UI)."""
import os
import subprocess
import tempfile
import unittest
from pathlib import Path

ETC = Path(__file__).resolve().parent / 'luci-app-mosdns/root/etc'
FIRMWARE = Path(os.environ.get('FIRMWARE_ROOT', ETC.parents[4] / 'immortalwrt-mt798x_237'))


class Recovery(unittest.TestCase):
    def check_steps(self, steps):
        init = (ETC / 'init.d/mosdns').read_text()
        health = (FIRMWARE / 'files/lib/functions/mosdns-health.sh').read_text()
        with tempfile.TemporaryDirectory() as tmp:
            script = r'''
enabled=1 ready=1 reload_rc=0 action=stop
uci() { case "$3" in *.enabled) echo "$enabled";; *.listen_port) echo 5335;; *.redirect) echo 1;; esac; }
logger() { :; }
flock() { return "${busy:-0}"; }
config_load() { :; }
config_foreach() { :; }
netstat() { [ "$ready" = 1 ] && echo 'udp 0 0 127.0.0.1:5335 0.0.0.0:* 42/mosdns'; }
mkdir -p var/run var/log var/lock
''' + init + health + r'''
reload_dnsmasq() { return "$reload_rc"; }
service_call() {
    echo "$1" >> calls
    action="$1"
    case "$1" in
        stop) stop_service; PROCD_LAST_UBUS_RC=0; service_stopped;;
        restart) return "${restart_rc:-0}";;
        *) exit 88;;
    esac
}
stop() { stop_service; }
start() { exit 89; }
echo 5335 > "$MOSDNS_REDIRECT"
''' + steps
            script = script.replace('/var/', tmp + '/var/').replace('/etc/init.d/mosdns ', 'service_call ')
            result = subprocess.run(['bash', '-c', script], cwd=tmp, timeout=5,
                                    env={'PATH': '/usr/bin:/bin'}, capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stderr)

    def test_failed_stop_retried_without_restart(self):
        self.check_steps(r'''
reload_rc=1
(stop_service) && exit 10
[ -f "$MOSDNS_REDIRECT.pending" ] || exit 11
(mosdns_recover) && exit 12
reload_rc=0
mosdns_recover || exit 13
[ ! -f "$MOSDNS_REDIRECT.pending" ] || exit 14
mosdns_recover || exit 15
[ "$(cat calls)" = $'stop\nstop' ]
''')

    def test_interruption_after_detaching_redirect(self):
        self.check_steps(r'''
stop_service || exit 20
[ ! -e "$MOSDNS_REDIRECT.pending" ] || exit 21
mosdns_recover || exit 22
mosdns_recover || exit 23
[ "$(cat calls)" = stop ]
''')

    def test_start_or_restart_supersedes_stop(self):
        for command in ['start_service', 'restart']:
            with self.subTest(command=command):
                self.check_steps(r'''
touch "$MOSDNS_STOPPED"
reload_rc=1
action=restart
(''' + command + r''') && exit 30
mosdns_recover || exit 31
[ "$(cat calls)" = restart ]
''')

    def test_failed_procd_delete_still_needs_stop(self):
        self.check_steps(r'''
stop_service || exit 50
PROCD_LAST_UBUS_RC=7
service_stopped && exit 51
[ -s "$MOSDNS_STOPPED" ] || exit 52
mosdns_recover || exit 53
[ ! -s "$MOSDNS_STOPPED" ] || exit 54
[ "$(cat calls)" = stop ]
''')

    def test_already_absent_acknowledges_stop(self):
        self.check_steps(r'''
stop_service || exit 60
PROCD_LAST_UBUS_RC=4
service_stopped || exit 61
mosdns_recover || exit 62
[ ! -e calls ]
''')

    def test_busy_lock_and_completed_stop(self):
        self.check_steps(r'''
touch "$MOSDNS_STOPPED" "$MOSDNS_REDIRECT.pending"
busy=1
mosdns_recover || exit 40
busy=0
rm "$MOSDNS_REDIRECT.pending"
mosdns_recover || exit 41
[ ! -e calls ]
''')


if __name__ == '__main__':
    unittest.main()
