package dispatcher

import (
	"context"
	"fmt"
	"net"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

func TestPolicy(t *testing.T) {
	p := parseEQOS("v:192.168.111.212 l:192.168.110.11\n")
	for ip, want := range map[string]bool{"192.168.110.10": true, "192.168.119.39": true, "192.168.110.11": false, "192.168.110.40": false, "192.168.111.212": true, "192.168.109.20": false, "::1": false} {
		if p.vip(net.ParseIP(ip)) != want {
			t.Fatal(ip)
		}
	}
	for _, raw := range []string{"", "v:192.168.1.2", "garbage\n", "v:x\n", "v:1.2.3.4 l:1.2.3.4\n"} {
		if parseEQOS(raw).vip(net.ParseIP("192.168.110.10")) {
			t.Fatal(raw)
		}
	}
}
func TestLive(t *testing.T) {
	var state atomic.Value
	state.Store("\n")
	m := &eqosMonitor{read: func() string { return state.Load().(string) }, interval: time.Millisecond * 5}
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	var removed, kept atomic.Int32
	add := func(ctx context.Context, ip string, n *atomic.Int32) bool {
		return m.admit(ctx, []net.IP{net.ParseIP(ip)}, func() { n.Add(1) })
	}
	if add(context.Background(), "192.168.110.10", &kept) || add(ctx, "192.168.110.40", &kept) || !add(ctx, "192.168.110.10", &removed) || !add(ctx, "192.168.110.11", &kept) {
		t.Fatal("initial")
	}
	state.Store("")
	if add(ctx, "192.168.110.10", &kept) {
		t.Fatal("read failure")
	}
	time.Sleep(20 * time.Millisecond)
	if kept.Load()+removed.Load() != 0 {
		t.Fatal("temporary outage")
	}
	state.Store("l:192.168.110.10\n")
	var wg sync.WaitGroup
	for i := 0; i < 32; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			c, done := context.WithCancel(ctx)
			defer done()
			if add(c, "192.168.110.10", &removed) || !add(c, "192.168.110.11", &kept) {
				t.Error("refresh")
			}
		}()
	}
	wg.Wait()
	wait := func(ok func() bool) {
		deadline := time.Now().Add(time.Second)
		for !ok() {
			if time.Now().After(deadline) {
				t.Fatal("monitor timeout")
			}
			time.Sleep(time.Millisecond)
		}
	}
	wait(func() bool { return removed.Load() == 1 })
	cancel()
	wait(func() bool { m.mu.Lock(); defer m.mu.Unlock(); return len(m.active) == 0 && !m.running })
	if kept.Load() != 0 || removed.Load() != 1 {
		t.Fatal("unrelated disconnect")
	}
}
func TestMaximumSnapshot(t *testing.T) {
	var b strings.Builder
	for i := 100; i < 325; i++ {
		fmt.Fprintf(&b, "v:192.168.%d.%d ", 110+i/150, 100+i%150)
	}
	// Select a unique subnet for each group of 150.
	raw := b.String() + "l:192.168.1.10 l:192.168.1.11 l:192.168.1.12\n"
	if len(raw) != 4095 || len(parseEQOS(raw)) != 228 || parseEQOS(" "+raw) != nil {
		t.Fatal(len(raw), len(parseEQOS(raw)))
	}
}

// Technical telemetry only. No page flow, scenario or navigation.
// flow-id:
// bdd-id:
// jump-id:
func TestCounts(t *testing.T) {
	var tally eqosCounts
	ch := make(chan [4]uint64, 2)
	emit := func(c [4]uint64) { ch <- c }
	var wg sync.WaitGroup
	for i := 0; i < 20; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			for _, v := range []struct {
				ip  string
				vip bool
			}{{"192.168.110.10", true}, {"192.168.110.50", false}, {"2001:db8::1", false}, {"", false}} {
				tally.record([]net.IP{net.ParseIP(v.ip)}, v.vip, time.Second, emit)
			}
		}()
	}
	wg.Wait()
	select {
	case c := <-ch:
		if c != [4]uint64{20, 20, 20, 20} {
			t.Fatal(c)
		}
	case <-time.After(3 * time.Second):
		t.Fatal("no diagnostic")
	}
	tally.mu.Lock()
	defer tally.mu.Unlock()
	if tally.pending || tally.count != [4]uint64{} {
		t.Fatal("counters not reset")
	}
}

// Host test substitutes a private Unix socket, never the router's logd.
func TestEmit(t *testing.T) {
	sock, err := net.ListenUnixgram("unixgram", &net.UnixAddr{Name: "diag.sock", Net: "unixgram"})
	if err != nil {
		t.Fatal(err)
	}
	defer sock.Close()
	sock.SetReadDeadline(time.Now().Add(time.Second))
	emitEQOS([4]uint64{1, 2, 3, 4})
	var b [512]byte
	n, _, err := sock.ReadFromUnix(b[:])
	if err != nil || !strings.HasPrefix(string(b[:n]), "<30>n60-proxy: window_s=60 vip4=1 ordinary4=2 ipv6_no_identity=3 unknown=4 pid=") || !strings.Contains(string(b[:n]), " end=") {
		t.Fatalf("bad datagram %q %v", b[:n], err)
	}
}
