package server

import (
	"bytes"
	"encoding/json"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/pion/stun/v4"
	"github.com/pion/turn/v5"
	"golang.org/x/time/rate"
	"inchspace/macrelay/internal/protocol"
)

func fixture(t *testing.T) Config {
	t.Helper()
	cfg, err := Generate(Config{Credentials: protocol.Credentials{Host: "127.0.0.1", Port: 8443}, TurnPort: 3478, MinPort: 49160, MaxPort: 49200, Mbps: 1})
	if err != nil {
		t.Fatal(err)
	}
	return cfg
}

func TestConfigRoundTripAndScopedAuth(t *testing.T) {
	cfg := fixture(t)
	path := filepath.Join(t.TempDir(), "config.json")
	if err := cfg.Save(path, true); err != nil {
		t.Fatal(err)
	}
	if cfg.Save(path, true) == nil {
		t.Fatal("init replaced existing credentials")
	}
	loaded, err := Load(path)
	if err != nil {
		t.Fatal(err)
	}
	id := strings.Repeat("a", 64)
	other := strings.Repeat("b", 64)
	loaded.Mbps = 17
	if loaded.SetBlocked(strings.Repeat("A", 64), true) == nil {
		t.Fatal("accepted invalid device")
	}
	if err := loaded.SetBlocked(id, true); err != nil {
		t.Fatal(err)
	}
	if err := loaded.Save(path, false); err != nil {
		t.Fatal(err)
	}
	saved, err := Load(path)
	if err != nil || saved.Mbps != 17 || saved.Credentials != cfg.Credentials || !bytes.Equal(saved.PrivateKey, cfg.PrivateKey) {
		t.Fatal("update changed credentials", err)
	}
	summary, err := json.Marshal(saved.Summary())
	if err != nil || bytes.Contains(summary, []byte(saved.Token)) || bytes.Contains(summary, []byte("private_key")) || len(saved.Summary().Blocked) != 1 {
		t.Fatal("unsafe or incomplete summary")
	}
	request := func(id, auth string) int {
		r := httptest.NewRequest("GET", "https://127.0.0.1/v1/connect", nil)
		r.Header.Set("Authorization", "Bearer "+auth)
		r.Header.Set("X-Inchspace-ID", id)
		w := httptest.NewRecorder()
		newHub(saved).signal(w, r)
		return w.Code
	}
	for _, pair := range [][2]string{{id, saved.DeviceToken(id)}, {other, saved.DeviceToken(id)}, {other, saved.Token}} {
		if request(pair[0], pair[1]) != http.StatusUnauthorized {
			t.Fatal("accepted blocked or mismatched identity")
		}
	}
	if err := saved.SetBlocked(id, false); err != nil {
		t.Fatal(err)
	}
	if request(id, saved.DeviceToken(id)) == http.StatusUnauthorized {
		t.Fatal("device remains blocked")
	}
	if err := os.Chmod(path, 0644); err != nil {
		t.Fatal(err)
	}
	if _, err := Load(path); err == nil {
		t.Fatal("accepted readable configuration")
	}
	saved.Token = strings.Repeat("0", 64)
	if saved.DeviceToken(id) != "6c7fec9827a54e216cdcab07350e9a7d8d0041b7dca58e77a26d9d97d36e6442" {
		t.Fatal("device token encoding")
	}
}

func TestTURNOnlySwitchesBetweenMutuallyAuthorizedLiveAllocations(t *testing.T) {
	h := newHub(fixture(t))
	register := func(letter string) (*client, string, net.PacketConn) {
		t.Helper()
		c := &client{id: strings.Repeat(letter, 64), ip: "127.0.0.1", send: make(chan protocol.Signal, 16)}
		h.users[c.id] = c
		h.issue(c)
		name := (<-c.send).TURN.Username
		p, _, err := h.AllocatePacketConn(turn.AllocateListenerConfig{Network: "udp4", UserID: name})
		if err != nil {
			t.Fatal(err)
		}
		return c, name, p
	}
	a, name, from := register("a")
	b, _, to := register("b")
	msg := []byte("sealed")
	a.allow = []string{b.id}
	if _, err := from.WriteTo(msg, to.LocalAddr()); err == nil {
		t.Fatal("permission from one side was enough")
	}
	b.allow = []string{a.id}
	for _, other := range []net.Addr{from.LocalAddr(), &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 8443}, &net.UDPAddr{IP: net.IPv4(127, 0, 0, 2), Port: 49161}} {
		if _, err := from.WriteTo(msg, other); err == nil {
			t.Fatal("permitted unrelated destination")
		}
	}
	if _, err := h.AllocateConn(turn.AllocateConnConfig{}); err == nil {
		t.Fatal("TCP proxy permitted")
	}
	if _, err := from.WriteTo(msg, to.LocalAddr()); err != nil {
		t.Fatal(err)
	}
	buf := make([]byte, 16)
	n, src, err := to.ReadFrom(buf)
	if err != nil || !bytes.Equal(buf[:n], msg) || src.String() != from.LocalAddr().String() {
		t.Fatal("wrong relayed packet")
	}
	h.limit = rate.NewLimiter(0, 1)
	from.WriteTo(msg, to.LocalAddr())
	if h.stats.TX != uint64(len(msg)) || h.stats.RX != uint64(2*len(msg)) || h.stats.Dropped != 1 {
		t.Fatal("rate limiting or byte counts")
	}
	attr := &turn.RequestAttributes{Realm: realm, Username: name, SrcAddr: &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)}, Method: stun.MethodAllocate}
	if _, _, ok := h.auth(attr); !ok {
		t.Fatal("valid TURN ticket rejected")
	}
	h.tickets[name].expires = time.Now().Add(-time.Minute)
	if _, _, ok := h.auth(attr); ok {
		t.Fatal("expired TURN ticket created a new allocation")
	}
	attr.Method = stun.MethodRefresh
	if _, _, ok := h.auth(attr); !ok {
		t.Fatal("expired ticket interrupted an existing allocation")
	}
	h.remove(a)
	if _, _, ok := h.auth(attr); ok {
		t.Fatal("disconnected credential accepted")
	}
	if _, err := from.WriteTo(msg, to.LocalAddr()); err == nil {
		t.Fatal("closed allocation forwarded data")
	}
}
