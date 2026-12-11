#!/usr/bin/env python3
"""Offline N60 regression. Source the shipped shell functions with isolated ip/procd doubles."""
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
M = ROOT / 'net/mwan3/files'
D = ROOT / 'mosdns/luci-app-mosdns/root/etc/init.d/mosdns'


def functions(path):
    return '\n'.join(l for l in path.read_text().splitlines()
                     if not l.startswith(('. ', 'CONF=$(', 'main "$@"'))).replace('/var/lock/procd_mwan3.lock', './lock').replace('/proc/sys/kernel/random/uuid', './uuid')


class Services(unittest.TestCase):
    def run_shell(self, code):
        with tempfile.TemporaryDirectory() as tmp:
            env = dict(os.environ, LC_ALL='C')
            result = subprocess.run(['bash', '-c', 'set -e\n' + code], cwd=tmp,
                                    capture_output=True, text=True, timeout=10, env=env)
            self.assertEqual(result.returncode, 0, result.stderr + result.stdout)

    def mwan(self, code):
        self.run_shell('set +e\n' + '\n'.join(map(functions, [M/'lib/mwan3/common.sh', M/'lib/mwan3/mwan3.sh',
                                                 M/'etc/init.d/mwan3', M/'usr/sbin/mwan3rtmon'])) + r'''
set -e
MWAN3_STATUS_DIR=$PWD/state
MWAN3TRACK_STATUS_DIR=$PWD/track
mkdir -p state/iface_state track
echo generation > uuid
LOG() { echo "$*" >&2; }
logger() { LOG "$@"; }
config_get() { printf -v "$1" %s ipv4; }
mwan3_get_iface_id() { printf -v "$1" %s 1; }
config_foreach() { :; }
mwan3_init() { :; }
MMX_MASK=0x3f00
MM_BLACKHOLE=61 MM_UNREACHABLE=62 MMX_BLACKHOLE=0x3d00 MMX_UNREACHABLE=0x3e00
IPT4=true IPT4R=true IPT6=true IPT6R=true IPS=true NO_IPV6=0
IP4="fake 4" IP6="fake 6"
fake() {
    local f=$1
    shift
    if [ "$1" = -N ]; then shift; fi
    echo "$f $*" >> calls
    case "$*" in
        "rule add "*) [ "$4" != "$fail_pref" ] ;;
        "rule flush "*) [ ! -f fail_rule ] ;;
        "route flush "*) [ ! -f fail_route ] ;;
        "route list table all"*) echo 'default dev foreign table 52 proto static'
            [ ! -f fail_route ] || echo 'default dev wan table 1 proto 242' ;;
        "rule list"*) echo '1310: from all lookup 52'
                      echo '2001: from all lookup foreign' ;;
        *) return 1 ;;
    esac
}
''' + code)

    def test_owned_stop_and_retry(self):
        self.mwan(r'''
mwan3_create_iface_rules wan eth0
mwan3_set_general_rules
touch fail_route
for attempt in 1 2; do
    stop_service || :
    if service_stopped; then exit 11; fi
    [ -d state ]
done
mv fail_route recovered
stop_service
service_stopped
[ ! -d state ]
grep -Fx '4 route flush table 1 proto 242' calls
! grep -E 'route flush table (52|all)|rule del pref|rule flush.*1310' calls || exit 21
[ "$(grep -c 'route flush table 1 proto 242' calls)" = 3 ]
[ "$(grep -c 'rule add .*protocol 242' calls)" = 7 ]
[ "$(grep -c 'rule flush .*protocol 242' calls)" -ge 7 ]
if grep -E 'rule flush|route flush' calls | grep -v 'proto.* 242'; then exit 22; fi
''')

    def test_partial_rule_failure_and_ifdown(self):
        self.mwan(r'''
fail_pref=2001
if mwan3_create_iface_rules wan eth0; then exit 51; fi
grep 'rule flush .*1001 .*242' calls
fail_pref=
mwan3_create_iface_rules wan eth0
touch fail_rule
if mwan3_delete_iface_rules wan; then exit 52; fi
mv fail_rule recovered
mwan3_delete_iface_rules wan
mwan3_delete_iface_route wan
grep -Fx '4 route flush table 1 proto 242' calls
''')

    def test_start_failure_rollback(self):
        self.mwan(r'''
mwan3_update_iface_to_table() { :; }
mwan3_set_connected_ipset() { :; }
mwan3_set_custom_ipset() { :; }
mwan3_set_user_rules() { :; }
mwan3_set_policies_iptables() { :; }
procd_open_instance() { touch registered; }
procd_set_param() { :; }
procd_close_instance() { :; }
fail_pref=2062
if start_service; then exit 81; fi
if service_started || service_running || [ -e registered ]; then exit 82; fi
grep -Fx '4 rule flush pref 2061 protocol 242' calls
fail_pref=
mkdir -p state
bad_restore() { cat >/dev/null; return 5; }
IPT4R=bad_restore
if start_service; then exit 83; fi
if service_started || service_running || [ -e registered ]; then exit 84; fi
[ -e state/cleanup_pending ]
IPT4R=true
mwan3_init() { mkdir -p state; }
start_service
service_started
service_running
[ -e registered ]
PROCD_LAST_UBUS_RC=16
if service_started || service_running; then exit 85; fi
''')

    def test_stop_dependency_failure(self):
        self.mwan(r'''
IPT4R=false
broken_sets() {
    if [ "$1" = -n ]; then echo mwan3_connected; else return 6; fi
}
IPS=broken_sets
if stop_service || service_stopped; then exit 72; fi
[ -f state/cleanup_pending ]
IPT4R=true
if stop_service || service_stopped; then exit 73; fi
IPS=true
stop_service
service_stopped
[ ! -d state ]
''')

    def test_same_prefix_foreign_metric_and_rollback(self):
        self.mwan(r'''
IP=routes
routes() {
    echo "$*" >> routes
    case "$*" in
        *replace*) exit 90 ;;
        *'add '*'new'*) return 2 ;;
    esac
    return 0
}
old='default via old metric 20'
if mwan3_sync_route 1 'default via new metric 10' "$old"; then exit 91; fi
[ "$(wc -l < routes)" -eq 1 ]
if mwan3_sync_route 1 'default via new metric 20' "$old"; then exit 92; fi
grep -Fx 'route del table 1 default via old metric 20 proto 242' routes
[ "$(tail -1 routes)" = 'route add table 1 default via old metric 20 proto 242' ]
''')

    def test_shutdown_gate(self):
        code = (M/'etc/hotplug.d/iface/16-mwan3-user').read_text()
        code = '\n'.join(l for l in code.splitlines() if not l.lstrip().startswith('. /'))
        code = code.replace('/etc/mwan3.user', './hook').replace('/etc/init.d/mwan3 running', 'true')
        self.run_shell(r'''
printf '#!/bin/sh\necho called >> calls\n' > hook
chmod +x hook
logger() { :; }
config_load() { :; }
config_get_bool() { enabled=1; }
procd_lock() { :; }
ACTION=disconnected INTERFACE=wan
''' + 'dispatch() (\n' + code + '\n)\n' + r'''
MWAN3_SHUTDOWN=1 dispatch
[ ! -e calls ]
dispatch
[ "$(cat calls)" = called ]
''')

    def test_stale_monitor(self):
        self.mwan(r'''
echo current > state/generation
mwan3_rtmon_route_handle() { echo commit >> writes; }
flock() { :; }
MWAN3_GENERATION=old
if mwan3_rtmon_dispatch route ipv4; then exit 41; fi
[ ! -f writes ]
MWAN3_GENERATION=current
mwan3_rtmon_dispatch route ipv4
mv state/generation stopped
if mwan3_rtmon_dispatch route ipv4; then exit 42; fi
[ "$(cat writes)" = commit ]
''')

    def mos(self, code):
        self.run_shell(functions(D) + r'''
MOSDNS_REDIRECT=$PWD/redirect
is_mosdns_ready() { return 0; }
mosdns_diag_log() { echo "$*" >&2; }
uci() { echo "$*" >> uci_calls; return 1; }
reload_dnsmasq() { cat redirect >> applied 2>/dev/null || echo off >> applied; [ ! -e fail ]; }
''' + code)

    def test_dns_rollback_retry_and_disable(self):
        self.mos(r'''
mosdns_redirect 5335
touch fail
for i in 1 2; do
    if mosdns_redirect 5353; then exit 21; fi
    [ "$(cat redirect)" = 5335 ]
done
mv fail ok
mosdns_redirect 5353
[ "$(cat redirect)" = 5353 ]
touch fail
if mosdns_redirect ''; then exit 22; fi
[ ! -e redirect ]
mv fail ok2
mosdns_redirect ''
[ "$(tail -n 2 applied)" = "$(printf 'off\noff')" ]
[ ! -e uci_calls ]
''')

    def test_stop_keeps_listener_when_reload_fails(self):
        self.mos(r'''
mosdns_lock() { :; }
mosdns_unlock() { :; }
config_load() { :; }
config_foreach() { :; }
enabled=1
mosdns_redirect 5335
touch fail
if (stop_service; touch killed); then exit 61; fi
[ ! -f killed ]
[ -e redirect.pending ]
mv fail ok
(stop_service; touch killed)
[ -f killed ]
[ ! -e redirect.pending ]
''')

    def test_disabled_start_waits_for_dnsmasq_before_empty_set(self):
        self.mos(r'''
mosdns_lock() { :; }
mosdns_unlock() { :; }
config_load() { :; }
config_foreach() { :; }
delcron() { :; }
enabled=0
mosdns_redirect 5335
touch fail
if (start_service; touch published); then exit 71; fi
[ ! -e published ]
[ -e redirect.pending ]
mv fail ok
start_service
[ ! -e redirect.pending ]
PROCD_LAST_UBUS_RC=7
if service_started; then exit 72; fi
PROCD_LAST_UBUS_RC=0
service_started
''')

    def test_listener_scope(self):
        self.run_shell(functions(D) + r'''
pidof() { :; }
netstat() { echo "udp 0 0 $addr:5335 0.0.0.0:* 12/mosdns"; }
redirect=1
addr=192.0.2.1
if is_mosdns_ready 5335; then exit 63; fi
for addr in 127.0.0.1 0.0.0.0 ::; do is_mosdns_ready 5335; done
redirect=0 addr=192.0.2.1
is_mosdns_ready 5335
''')

    def test_dns_ready_only(self):
        self.mos(r'''
_MOSDNS_INSTANCE_STARTED=1 redirect=1 listen_port=5335
get_listen_port() { echo 5335; }
is_mosdns_ready() { return 1; }
sleep() { :; }
if service_started; then exit 31; fi
[ ! -e redirect ]
if mosdns_redirect 65536; then exit 32; fi
[ ! -e redirect ]
''')


if __name__ == '__main__':
    unittest.main(verbosity=2)
