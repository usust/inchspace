//go:build linux

package main

import (
	"bufio"
	"context"
	"crypto/sha256"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"os"
	"path/filepath"
	"sync"
	"time"
)

func serviceID(root string) (string, error) {
	path, err := filepath.EvalSymlinks(root)
	if err != nil {
		return "", err
	}
	path, err = filepath.Abs(path)
	if err != nil {
		return "", err
	}
	hash := sha256.Sum256([]byte(filepath.Clean(path)))
	return fmt.Sprintf("%x", hash[:8]), nil
}

func serviceSocket(root string) (string, error) {
	id, err := serviceID(root)
	if err != nil {
		return "", err
	}
	return "/run/inchspace-sync-" + id + "/events.sock", nil
}

type eventHub struct {
	mu      sync.Mutex
	clients map[chan []byte]bool
	ready   bool
}

func (h *eventHub) Write(data []byte) (int, error) {
	var ev event
	if err := json.Unmarshal(data, &ev); err != nil {
		return 0, err
	}
	h.mu.Lock()
	defer h.mu.Unlock()
	if ev.Type == "ready" {
		h.ready = true
	}
	for client := range h.clients {
		select {
		case client <- append([]byte(nil), data...):
		default:
			// A slow subscriber reconnects and performs a baseline reconciliation.
			close(client)
			delete(h.clients, client)
		}
	}
	return len(data), nil
}

func (h *eventHub) serve(ctx context.Context, conn net.Conn) {
	defer conn.Close()
	channel := make(chan []byte, 128)
	h.mu.Lock()
	if !h.ready {
		h.mu.Unlock()
		return
	}
	h.clients[channel] = true
	h.mu.Unlock()
	defer func() {
		h.mu.Lock()
		if h.clients[channel] {
			delete(h.clients, channel)
			close(channel)
		}
		h.mu.Unlock()
	}()
	conn.SetWriteDeadline(time.Now().Add(15 * time.Second))
	if err := json.NewEncoder(conn).Encode(event{protocolVersion, "ready", "systemd background watcher connected"}); err != nil {
		return
	}
	disconnected := make(chan struct{})
	go func() { _, _ = io.Copy(io.Discard, conn); close(disconnected) }()
	for {
		select {
		case <-ctx.Done():
			return
		case <-disconnected:
			return
		case data, ok := <-channel:
			if !ok {
				return
			}
			conn.SetWriteDeadline(time.Now().Add(15 * time.Second))
			if _, err := conn.Write(data); err != nil {
				return
			}
		}
	}
}

func runDaemon(ctx context.Context, root string, debounce time.Duration) error {
	socket, err := serviceSocket(root)
	if err != nil {
		return err
	}
	// systemd owns the per-service runtime directory and removes it on shutdown.
	if err := os.Remove(socket); err != nil && !os.IsNotExist(err) {
		return err
	}
	listener, err := net.Listen("unix", socket)
	if err != nil {
		return fmt.Errorf("listen: %w (start using the provided systemd service)", err)
	}
	defer listener.Close()
	defer os.Remove(socket)
	if err := os.Chmod(socket, 0600); err != nil {
		return err
	}
	ctx, cancel := context.WithCancel(ctx)
	defer cancel()
	hub := &eventHub{clients: make(map[chan []byte]bool)}
	go func() {
		<-ctx.Done()
		listener.Close()
	}()
	go func() {
		for {
			conn, err := listener.Accept()
			if err != nil {
				return
			}
			go hub.serve(ctx, conn)
		}
	}()
	return run(ctx, root, debounce, hub)
}

func connectService(ctx context.Context, root string, out io.Writer) error {
	socket, err := serviceSocket(root)
	if err != nil {
		return err
	}
	conn, err := net.DialTimeout("unix", socket, 5*time.Second)
	if err != nil {
		return err
	}
	defer conn.Close()
	done := make(chan struct{})
	defer close(done)
	go func() {
		select {
		case <-ctx.Done():
			conn.Close()
		case <-done:
		}
	}()
	scanner := bufio.NewScanner(conn)
	scanner.Buffer(make([]byte, 4096), 16384)
	for scanner.Scan() {
		conn.SetReadDeadline(time.Now().Add(35 * time.Second))
		if _, err := fmt.Fprintln(out, scanner.Text()); err != nil {
			return err
		}
	}
	if ctx.Err() != nil {
		return nil
	}
	if err := scanner.Err(); err != nil {
		return err
	}
	return fmt.Errorf("background service disconnected; check systemctl status")
}
