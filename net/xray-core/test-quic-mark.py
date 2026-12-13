#!/usr/bin/env python3
"""Check the pinned QUIC pool patch against the matching Xray source archive."""
import hashlib
from pathlib import Path
import subprocess
import sys
import tarfile
import tempfile

archive = Path(sys.argv[1])
root = Path(__file__).resolve().parent
assert hashlib.sha256(archive.read_bytes()).hexdigest() == 'bdfa65c15cd25f931745d9c70c753503db5d119ff11960ca7b3a2e19c4b0a8d1'
with tempfile.TemporaryDirectory() as tmp:
    target = Path(tmp, 'transport/internet/quic/dialer.go')
    target.parent.mkdir(parents=True)
    with tarfile.open(archive) as src:
        def source(name):
            return src.extractfile('Xray-core-1.8.3/'+name).read().decode()
        target.write_text(source('transport/internet/quic/dialer.go'))
        disp = Path(tmp,'app/dispatcher/default.go')
        disp.parent.mkdir(parents=True)
        disp.write_text(source('app/dispatcher/default.go'))
        conf = source('transport/internet/config.pb.go')
        fields = source('infra/conf/xray.go')
        assert 'json:"outboundDetour"' in fields and 'json:"source"' in source('infra/conf/router.go')
    subprocess.run(['patch','-p1','-F0','-i',root/'patches/010-separate-quic-socket-marks.patch'],cwd=tmp,check=True)
    code = target.read_text()
    assert 's.conns[dest]' not in code and code.count('s.conns[key]') == 2
    assert code.count('map[connectionKey]') == 4
    formatted = subprocess.check_output(['gofmt',target],text=True)
    assert 'mark: sockopt.GetMark()' in formatted
    key = code[code.index('type connectionKey '):code.index('type clientConnections')].replace('net.Destination','string')
    getter = conf[conf.index('func (x *SocketConfig) GetMark()'):]
    getter = getter[:getter.index('\n}')+2]
    rule = next(line.strip() for line in code.splitlines() if 'key := connectionKey' in line)
    # Compile just the actual key and getter. No Xray binary, network or target toolchain.
    fixture = Path(tmp, 'key.go')
    fixture.write_text('package main\ntype SocketConfig struct { Mark int32 }\n'+key+getter+"""
func makeKey(dest string, sockopt *SocketConfig) connectionKey {
""" + rule + """
    return key
}
func main() {
    vip := &SocketConfig{0x20004000}
    plain := &SocketConfig{0x4000}
    pool := map[connectionKey]bool{makeKey("same", vip):true}
    if pool[makeKey("same", plain)] || pool[makeKey("same", nil)] ||
       pool[makeKey("other", vip)] || !pool[makeKey("same", vip)] { panic("wrong pool") }
}
""")
    subprocess.run(['go','run',fixture],cwd=tmp,check=True)
    print('PASS QUIC handler isolation, ordinary/VIP, nil mark, same-tier reuse, distinct destinations')

    subprocess.run(['patch','-p1','-F0','-i',root/'patches/011-live-eqos.patch'],cwd=tmp,check=True)
    subprocess.run(['gofmt','-e',disp],stdout=subprocess.DEVNULL,check=True)
    assert 'isPickRoute == 0 && handler.Tag() == "eqos-default"' in disp.read_text()
    check = disp.with_name('eqos_test.go')
    check.write_text((root/'tests/eqos_test.go').read_text())
    helper = disp.with_name('eqos.go')
    assert helper.read_text().count('"/dev/log"') == 1
    helper.write_text(helper.read_text().replace('"/dev/log"', '"diag.sock"'))
    subprocess.run(['go','test','-race',disp.with_name('eqos.go'),check],cwd=tmp,check=True)
