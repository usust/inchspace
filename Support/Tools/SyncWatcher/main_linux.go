//go:build linux

// inchspace-sync-watch emits protocol-v1 NDJSON events over an existing SSH session.
// Supports a systemd daemon with a private Unix socket; events reach the Mac over SSH.
package main

import (
	"context"
	"encoding/binary"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"io/fs"
	"os"
	"os/signal"
	"path/filepath"
	"strings"
	"syscall"
	"time"
)

const protocolVersion = 1

type event struct {
	Protocol int    `json:"protocol"`
	Type     string `json:"type"`
	Message  string `json:"message,omitempty"`
}

type watcher struct {
	fd          int
	root        string
	watches     map[int]string
	output      *json.Encoder
	dirty       bool
	lastChange  time.Time
	firstChange time.Time
	rebuild     bool
}

func (w *watcher) emit(kind, message string) error {
	return w.output.Encode(event{protocolVersion, kind, message})
}

func (w *watcher) refresh() error {
	seen := make(map[string]bool)
	known := make(map[string]int)
	for wd, path := range w.watches {
		known[path] = wd
	}
	err := filepath.WalkDir(w.root, func(path string, entry fs.DirEntry, walkErr error) error {
		if walkErr != nil {
			if path != w.root && errors.Is(walkErr, fs.ErrNotExist) {
				return nil
			}
			return walkErr
		}
		if !entry.IsDir() {
			return nil
		} // Do not follow symbolic links.
		seen[path] = true
		if _, exists := known[path]; exists {
			return nil
		}
		mask := uint32(syscall.IN_CREATE | syscall.IN_CLOSE_WRITE | syscall.IN_MODIFY | syscall.IN_ATTRIB | syscall.IN_DELETE | syscall.IN_MOVED_FROM | syscall.IN_MOVED_TO | syscall.IN_DELETE_SELF | syscall.IN_MOVE_SELF | syscall.IN_ONLYDIR | syscall.IN_DONT_FOLLOW | syscall.IN_EXCL_UNLINK)
		wd, err := syscall.InotifyAddWatch(w.fd, path, mask)
		if err != nil {
			if path != w.root && errors.Is(err, syscall.ENOENT) {
				return nil
			}
			return fmt.Errorf("watch %s: %w (check permissions and fs.inotify.max_user_watches)", path, err)
		}
		w.watches[wd] = path
		return nil
	})
	if err != nil {
		return err
	}
	for wd, path := range w.watches {
		if !seen[path] {
			_, _ = syscall.InotifyRmWatch(w.fd, uint32(wd))
			delete(w.watches, wd)
		}
	}
	return nil
}

func (w *watcher) changed(now time.Time) {
	if !w.dirty {
		w.firstChange = now
	}
	w.dirty = true
	w.lastChange = now
}

func (w *watcher) consume(data []byte, now time.Time) error {
	for len(data) >= syscall.SizeofInotifyEvent {
		wd := int(int32(binary.NativeEndian.Uint32(data[0:4])))
		mask := binary.NativeEndian.Uint32(data[4:8])
		length := int(binary.NativeEndian.Uint32(data[12:16]))
		size := syscall.SizeofInotifyEvent + length
		if size > len(data) {
			return fmt.Errorf("truncated inotify event")
		}
		data = data[size:]
		if mask&syscall.IN_Q_OVERFLOW != 0 {
			w.changed(now)
			w.rebuild = true
			if err := w.emit("rescan", "inotify queue overflow; full reconciliation required"); err != nil {
				return err
			}
			continue
		}
		path := w.watches[wd]
		if path == "" {
			continue
		}
		if mask&(syscall.IN_DELETE_SELF|syscall.IN_MOVE_SELF|syscall.IN_UNMOUNT) != 0 && path == w.root {
			return fmt.Errorf("watched root was removed, moved, or unmounted")
		}
		if mask&syscall.IN_IGNORED != 0 {
			delete(w.watches, wd)
			w.rebuild = true
			continue
		}
		w.changed(now)
		if mask&syscall.IN_ISDIR != 0 || mask&(syscall.IN_DELETE_SELF|syscall.IN_MOVE_SELF) != 0 {
			w.rebuild = true
		}
	}
	return nil
}

func run(ctx context.Context, root string, debounce time.Duration, out io.Writer) error {
	absolute, err := filepath.Abs(root)
	if err != nil {
		return err
	}
	absolute, err = filepath.EvalSymlinks(absolute)
	if err != nil {
		return err
	}
	info, err := os.Stat(absolute)
	if err != nil {
		return err
	}
	if !info.IsDir() {
		return fmt.Errorf("path must be a directory")
	}
	fd, err := syscall.InotifyInit1(syscall.IN_CLOEXEC | syscall.IN_NONBLOCK)
	if err != nil {
		return err
	}
	defer syscall.Close(fd)
	w := watcher{fd: fd, root: absolute, watches: make(map[int]string), output: json.NewEncoder(out)}
	if err := w.refresh(); err != nil {
		return err
	}
	// Ready means all initial watches exist. The client now starts its baseline sync.
	if err := w.emit("ready", "linux inotify watcher ready"); err != nil {
		return err
	}
	tick := time.NewTicker(50 * time.Millisecond)
	defer tick.Stop()
	heartbeat := time.NewTicker(10 * time.Second)
	defer heartbeat.Stop()
	buf := make([]byte, 256*1024)
	for {
		select {
		case <-ctx.Done():
			return nil
		case <-heartbeat.C:
			if err := w.emit("heartbeat", ""); err != nil {
				return err
			}
		case now := <-tick.C:
			// Drain a bounded number per iteration so continuous writes cannot starve flushes.
			for i := 0; i < 32; i++ {
				n, err := syscall.Read(fd, buf)
				if errors.Is(err, syscall.EAGAIN) {
					break
				}
				if errors.Is(err, syscall.EINTR) {
					continue
				}
				if err != nil {
					return err
				}
				if n == 0 {
					break
				}
				if err := w.consume(buf[:n], now); err != nil {
					return err
				}
			}
			if w.rebuild {
				// Forget directory paths after renames; descriptors follow inodes, not paths.
				for wd := range w.watches {
					_, _ = syscall.InotifyRmWatch(fd, uint32(wd))
				}
				w.watches = make(map[int]string)
				// Drain IN_IGNORED before descriptor numbers can be reused.
				for {
					_, err := syscall.Read(fd, buf)
					if errors.Is(err, syscall.EAGAIN) {
						break
					}
					if err != nil && !errors.Is(err, syscall.EINTR) {
						return err
					}
				}
				if err := w.refresh(); err != nil {
					return err
				}
				w.rebuild = false
				w.changed(now) // Reconcile changes made while the watch tree was rebuilt.
			}
			if w.dirty && (now.Sub(w.lastChange) >= debounce || now.Sub(w.firstChange) >= 2*time.Second) {
				if err := w.emit("change", ""); err != nil {
					return err
				}
				w.dirty = false
			}
		}
	}
}

func main() {
	root := flag.String("path", "", "absolute directory to watch recursively")
	debounce := flag.Int("debounce-ms", 800, "coalesce changes for 200..5000 ms (continuous writes flush at least every 2s)")
	daemon := flag.Bool("daemon", false, "run as a systemd background service")
	connect := flag.Bool("connect-or-watch", false, "subscribe to installed service, or use session mode when not installed")
	id := flag.Bool("service-id", false, "print directory service identifier")
	version := flag.Bool("version", false, "print version")
	flag.Parse()
	if *version {
		fmt.Println("inchspace-sync-watch 1.1.0 linux/amd64 protocol=1")
		return
	}
	if *id {
		value, err := serviceID(*root)
		if err != nil {
			fmt.Fprintln(os.Stderr, err)
			os.Exit(1)
		}
		fmt.Println(value)
		return
	}
	encoder := json.NewEncoder(os.Stdout)
	if !filepath.IsAbs(*root) || strings.ContainsAny(*root, "\n\r\x00") || *debounce < 200 || *debounce > 5000 {
		_ = encoder.Encode(event{protocolVersion, "error", "use --path /absolute/directory --debounce-ms 200..5000"})
		os.Exit(2)
	}
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM, syscall.SIGHUP)
	defer stop()
	// The Mac holds SSH stdin open; EOF means the session ended. No orphan watcher.
	if !*daemon {
		go func() { _, _ = io.Copy(io.Discard, os.Stdin); stop() }()
	}
	var err error
	if *daemon {
		err = runDaemon(ctx, *root, time.Duration(*debounce)*time.Millisecond)
	} else if *connect {
		socket, socketErr := serviceSocket(*root)
		if socketErr != nil {
			err = socketErr
		} else if _, statErr := os.Stat(filepath.Dir(socket)); statErr == nil {
			err = connectService(ctx, *root, os.Stdout)
		} else if os.IsNotExist(statErr) {
			id, idErr := serviceID(*root)
			if idErr != nil {
				err = idErr
			} else if _, unitErr := os.Stat("/etc/systemd/system/inchspace-sync-" + id + ".service"); unitErr == nil {
				err = connectService(ctx, *root, os.Stdout)
			} else if os.IsNotExist(unitErr) {
				err = run(ctx, *root, time.Duration(*debounce)*time.Millisecond, os.Stdout)
			} else {
				err = unitErr
			}
		} else {
			err = statErr
		}
	} else {
		err = run(ctx, *root, time.Duration(*debounce)*time.Millisecond, os.Stdout)
	}
	if err != nil {
		_ = encoder.Encode(event{protocolVersion, "error", err.Error()})
		os.Exit(1)
	}
}
