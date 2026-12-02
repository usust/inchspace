//go:build linux

package main

import (
	"context"
	"encoding/json"
	"net"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestServiceIDUsesCanonicalDirectory(t *testing.T) {
	root := t.TempDir()
	alias := filepath.Join(t.TempDir(), "alias")
	if err := os.Symlink(root, alias); err != nil {
		t.Fatal(err)
	}
	first, err := serviceID(root)
	if err != nil {
		t.Fatal(err)
	}
	second, err := serviceID(alias)
	if err != nil {
		t.Fatal(err)
	}
	if len(first) != 16 || first != second {
		t.Fatalf("inconsistent service IDs: %q %q", first, second)
	}
	socket, err := serviceSocket(root)
	if err != nil || !strings.HasSuffix(socket, first+"/events.sock") {
		t.Fatalf("bad socket: %s %v", socket, err)
	}
}

func TestDaemonSubscriberReceivesReadyAndChange(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	hub := &eventHub{clients: make(map[chan []byte]bool)}
	if _, err := hub.Write([]byte("{\"protocol\":1,\"type\":\"ready\"}\n")); err != nil {
		t.Fatal(err)
	}
	server, client := net.Pipe()
	defer client.Close()
	done := make(chan struct{})
	go func() { hub.serve(ctx, server); close(done) }()
	client.SetReadDeadline(time.Now().Add(time.Second))
	decoder := json.NewDecoder(client)
	var ev event
	if err := decoder.Decode(&ev); err != nil || ev.Type != "ready" {
		t.Fatalf("ready: %+v %v", ev, err)
	}
	if _, err := hub.Write([]byte("{\"protocol\":1,\"type\":\"change\"}\n")); err != nil {
		t.Fatal(err)
	}
	if err := decoder.Decode(&ev); err != nil || ev.Type != "change" {
		t.Fatalf("change: %+v %v", ev, err)
	}
	cancel()
	select {
	case <-done:
	case <-time.After(time.Second):
		t.Fatal("subscriber did not stop")
	}
	// The hub remains alive when the client disconnects.
	if !hub.ready {
		t.Fatal("subscriber disconnect stopped daemon")
	}
}

func TestSlowSubscribersAreDisconnected(t *testing.T) {
	channel := make(chan []byte, 1)
	hub := &eventHub{clients: map[chan []byte]bool{channel: true}}
	for i := 0; i < 2; i++ {
		if _, err := hub.Write([]byte("{\"protocol\":1,\"type\":\"change\"}\n")); err != nil {
			t.Fatal(err)
		}
	}
	if len(hub.clients) != 0 {
		t.Fatal("slow subscriber retained")
	}
}
