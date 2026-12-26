package client

import (
	"bytes"
	"context"
	"crypto/rand"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"slices"
	"strings"
	"testing"
	"time"

	"inchspace/macrelay/internal/protocol"
	"inchspace/macrelay/internal/server"
)

func newConfig(t *testing.T) server.Config {
	t.Helper()
	listener, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer listener.Close()
	c := server.Config{
		Credentials: protocol.Credentials{Host: "127.0.0.1", Port: listener.Addr().(*net.TCPAddr).Port},
		MinPort:     49160, MaxPort: 49200, Mbps: 100,
	}
	for range 8 {
		tcp, err := net.Listen("tcp4", "127.0.0.1:0")
		if err != nil {
			t.Fatal(err)
		}
		udp, err := net.ListenPacket("udp4", tcp.Addr().String())
		tcp.Close()
		if err == nil {
			c.TurnPort = udp.LocalAddr().(*net.UDPAddr).Port
			udp.Close()
			break
		}
	}
	if c.TurnPort >= c.MinPort && c.TurnPort <= c.MaxPort {
		c.MinPort = 41000
		c.MaxPort = 41040
	}
	c, err = server.Generate(c)
	if err != nil {
		t.Fatal(err)
	}
	return c
}

func startRelay(t *testing.T, c server.Config) func() {
	t.Helper()
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan error, 1)
	go func() { done <- server.Run(ctx, c) }()
	stop := func() {
		if ctx.Err() == nil {
			cancel()
			if err := <-done; err != nil {
				t.Error(err)
			}
		}
	}
	t.Cleanup(stop)
	for range 100 {
		select {
		case err := <-done:
			cancel()
			t.Fatal(err)
		default:
		}
		if _, err := c.Status(); err == nil {
			return stop
		}
		time.Sleep(10 * time.Millisecond)
	}
	t.Fatal("relay did not start")
	return nil
}

type mac struct {
	id     string
	input  *json.Encoder
	events chan Event
}

func TestPinnedStatusRequiresCorrectCertificateAndAdminToken(t *testing.T) {
	c := newConfig(t)
	for i := range 64 {
		if err := c.SetBlocked(fmt.Sprintf("%064x", i), true); err != nil {
			t.Fatal(err)
		}
	}
	startRelay(t, c)
	stats, err := c.Status()
	if err != nil || !slices.Equal(stats.Blocked, c.Blocked) {
		t.Fatal("incomplete device list", err)
	}
	wrong := c
	wrong.Pin = strings.Repeat("0", 64)
	if _, err := wrong.Status(); err == nil {
		t.Fatal("accepted a different TLS certificate")
	}
	wrong = c
	wrong.Token = c.DeviceToken(strings.Repeat("a", 64))
	if _, err := wrong.Status(); err == nil {
		t.Fatal("accepted a device token for management")
	}
}

func startMac(t *testing.T, c server.Config, id string, relay bool) *mac {
	t.Helper()
	in, writer := io.Pipe()
	reader, out := io.Pipe()
	a := &mac{id: id, input: json.NewEncoder(writer), events: make(chan Event, 32)}
	done := make(chan struct{})
	go func() { defer close(done); Run(t.Context(), in, out); out.Close() }()
	go func() {
		defer close(a.events)
		dec := json.NewDecoder(reader)
		for {
			var ev Event
			if dec.Decode(&ev) != nil {
				return
			}
			select {
			case a.events <- ev:
			case <-t.Context().Done():
				return
			}
		}
	}()
	t.Cleanup(func() {
		writer.Close()
		reader.Close()
		select {
		case <-done:
		case <-time.After(time.Second):
			t.Error("bridge did not exit on EOF")
		}
	})
	credentials := c.Credentials
	credentials.Token = c.DeviceToken(id)
	a.send(t, Command{Op: "start", ID: id, Credentials: credentials, ForceRelay: relay})
	a.wait(t, "ready")
	return a
}

func (a *mac) send(t *testing.T, cmd Command) {
	t.Helper()
	if err := a.input.Encode(cmd); err != nil {
		t.Fatal(err)
	}
}

func (a *mac) wait(t *testing.T, want string) Event {
	t.Helper()
	timeout := time.After(18 * time.Second)
	for {
		select {
		case e, ok := <-a.events:
			if !ok {
				t.Fatal("unexpected EOF")
			}
			t.Logf("mac-%s %s route=%s bytes=%d", a.id[:1], e.Op, e.Route, len(e.Data))
			if e.Op == want {
				return e
			}
			if e.Op == "error" {
				t.Fatal(e.Error)
			}
		case <-timeout:
			t.Fatal("timed out waiting for " + want)
		}
	}
}

func (a *mac) see(t *testing.T, other *mac) {
	t.Helper()
	for {
		e := a.wait(t, "peers")
		if e.Peers != nil && slices.Contains(*e.Peers, other.id) {
			return
		}
	}
}

func TestLoopback(t *testing.T) {
	for _, test := range []struct {
		name, route    string
		forceA, forceB bool
	}{
		{"p2p", "p2p", false, false},
		{"relay", "relay", true, true},
		{"onlyAnswererForcesRelay", "relay", false, true},
	} {
		t.Run(test.name, func(t *testing.T) {
			route := test.route
			c := newConfig(t)
			stop := startRelay(t, c)
			a := startMac(t, c, strings.Repeat("a", 64), test.forceA)
			b := startMac(t, c, strings.Repeat("b", 64), test.forceB)
			a.see(t, b)
			b.see(t, a)
			a.send(t, Command{Op: "send", Peer: b.id, Tag: "untrusted", Data: []byte("not approved")})
			if e := a.wait(t, "error"); e.Tag != "untrusted" {
				t.Fatal("missing error tag")
			}
			a.send(t, Command{Op: "allow", Peers: []string{b.id}})
			b.send(t, Command{Op: "allow", Peers: []string{a.id}})
			data := make([]byte, 256<<10+123)
			rand.Read(data)
			b.send(t, Command{Op: "send", Peer: a.id, Tag: "from-b", Data: data})
			for _, m := range []*mac{a, b} {
				if e := m.wait(t, "route"); e.Route != route {
					t.Fatal("wrong route", e.Route)
				}
			}
			if e := a.wait(t, "data"); e.Peer != b.id || !bytes.Equal(e.Data, data) {
				t.Fatal("damaged data")
			}
			a.send(t, Command{Op: "send", Peer: b.id, Tag: "reply", Data: data})
			if e := b.wait(t, "data"); e.Peer != a.id || !bytes.Equal(e.Data, data) {
				t.Fatal("damaged reply")
			}
			stats, err := c.Status()
			if err != nil || stats.Online != 2 {
				t.Fatal("status", err)
			}
			if route == "relay" && (stats.Allocations < 4 || stats.TX < uint64(len(data))*2 || stats.RX < stats.TX) {
				t.Fatal("missing TURN usage")
			}
			a.send(t, Command{Op: "allow", Peers: []string{}})
			for _, m := range []*mac{a, b} {
				if e := m.wait(t, "route"); e.Route != "closed" {
					t.Fatal("revocation left route open")
				}
			}
			if route == "relay" {
				return
			}
			a.send(t, Command{Op: "allow", Peers: []string{b.id}})
			stop()
			a.wait(t, "offline")
			b.wait(t, "offline")
			startRelay(t, c)
			a.wait(t, "ready")
			b.wait(t, "ready")
			a.see(t, b)
			b.see(t, a)
			a.send(t, Command{Op: "connect", Peer: b.id})
			b.send(t, Command{Op: "connect", Peer: a.id})
			a.wait(t, "route")
			b.wait(t, "route")
			a.send(t, Command{Op: "send", Peer: b.id, Tag: "after-reconnect", Data: data})
			if e := b.wait(t, "data"); !bytes.Equal(e.Data, data) {
				t.Fatal("reconnect failed")
			}
		})
	}
}
