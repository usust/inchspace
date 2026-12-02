//go:build linux

package main

import (
	"bytes"
	"context"
	"encoding/binary"
	"encoding/json"
	"io"
	"os"
	"path/filepath"
	"syscall"
	"testing"
	"time"
)

type fixture struct {
	events chan event
	done   chan error
	cancel context.CancelFunc
}

func startFixture(t *testing.T, root string) *fixture {
	t.Helper()
	ctx, cancel := context.WithCancel(context.Background())
	reader, writer := io.Pipe()
	f := &fixture{events: make(chan event, 128), done: make(chan error, 1), cancel: cancel}
	go func() {
		decoder := json.NewDecoder(reader)
		for {
			var ev event
			if decoder.Decode(&ev) != nil {
				return
			}
			f.events <- ev
		}
	}()
	go func() { err := run(ctx, root, 200*time.Millisecond, writer); f.done <- err; writer.Close() }()
	t.Cleanup(func() { cancel(); reader.Close(); writer.Close() })
	f.wait(t, "ready")
	return f
}

func (f *fixture) wait(t *testing.T, kind string) event {
	t.Helper()
	timeout := time.NewTimer(4 * time.Second)
	defer timeout.Stop()
	for {
		select {
		case ev := <-f.events:
			if ev.Protocol != 1 {
				t.Fatalf("bad protocol: %+v", ev)
			}
			if ev.Type == kind {
				return ev
			}
		case err := <-f.done:
			t.Fatalf("watcher exited early: %v", err)
		case <-timeout.C:
			t.Fatalf("timed out waiting for %s", kind)
		}
	}
}

func TestRecursiveCreateWriteRenameDelete(t *testing.T) {
	root := t.TempDir()
	f := startFixture(t, root)
	nested := filepath.Join(root, "new", "nested")
	if err := os.MkdirAll(nested, 0700); err != nil {
		t.Fatal(err)
	}
	file := filepath.Join(nested, "hello.txt")
	if err := os.WriteFile(file, []byte("initial"), 0600); err != nil {
		t.Fatal(err)
	}
	f.wait(t, "change")
	// Ensure newly created directories have watches, including a same-size rewrite.
	if err := os.WriteFile(file, []byte("updated"), 0600); err != nil {
		t.Fatal(err)
	}
	f.wait(t, "change")
	if err := os.Rename(filepath.Join(root, "new"), filepath.Join(root, "renamed")); err != nil {
		t.Fatal(err)
	}
	f.wait(t, "change")
	file = filepath.Join(root, "renamed", "nested", "hello.txt")
	if err := os.Remove(file); err != nil {
		t.Fatal(err)
	}
	f.wait(t, "change")
	f.cancel()
	select {
	case err := <-f.done:
		if err != nil {
			t.Fatal(err)
		}
	case <-time.After(time.Second):
		t.Fatal("cancel did not exit")
	}
}

func TestMoveDirectoryIntoRoot(t *testing.T) {
	root, outside := t.TempDir(), t.TempDir()
	child := filepath.Join(outside, "child")
	if err := os.Mkdir(child, 0700); err != nil {
		t.Fatal(err)
	}
	f := startFixture(t, root)
	moved := filepath.Join(root, "moved")
	if err := os.Rename(child, moved); err != nil {
		t.Fatal(err)
	}
	f.wait(t, "change")
	if err := os.WriteFile(filepath.Join(moved, "new.txt"), []byte("hello"), 0600); err != nil {
		t.Fatal(err)
	}
	f.wait(t, "change")
}

func TestOverflowRequestsReconciliation(t *testing.T) {
	var output bytes.Buffer
	w := watcher{watches: map[int]string{}, output: json.NewEncoder(&output)}
	data := make([]byte, syscall.SizeofInotifyEvent)
	binary.NativeEndian.PutUint32(data[4:8], syscall.IN_Q_OVERFLOW)
	if err := w.consume(data, time.Now()); err != nil {
		t.Fatal(err)
	}
	if !w.dirty || !w.rebuild {
		t.Fatal("overflow did not schedule a reconciliation")
	}
	var ev event
	if err := json.Unmarshal(bytes.TrimSpace(output.Bytes()), &ev); err != nil {
		t.Fatal(err)
	}
	if ev.Type != "rescan" {
		t.Fatalf("unexpected event %+v", ev)
	}
}

func TestRootRemovalFailsAndSymlinksAreNotWatched(t *testing.T) {
	root := t.TempDir()
	external := t.TempDir()
	if err := os.Symlink(external, filepath.Join(root, "link")); err != nil {
		t.Fatal(err)
	}
	f := startFixture(t, root)
	if err := os.WriteFile(filepath.Join(external, "outside.txt"), []byte("outside"), 0600); err != nil {
		t.Fatal(err)
	}
	select {
	case ev := <-f.events:
		t.Fatalf("followed symlink: %+v", ev)
	case <-time.After(400 * time.Millisecond):
	}
	if err := os.RemoveAll(root); err != nil {
		t.Fatal(err)
	}
	select {
	case err := <-f.done:
		if err == nil {
			t.Fatal("root removal should fail")
		}
	case <-time.After(2 * time.Second):
		t.Fatal("root removal not detected")
	}
}
