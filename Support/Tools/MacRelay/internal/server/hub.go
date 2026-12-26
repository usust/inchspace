package server

import (
	"context"
	"crypto/hmac"
	"encoding/json"
	"io"
	"log"
	"net"
	"net/http"
	"os"
	"slices"
	"sync"
	"time"

	"github.com/coder/websocket"
	"github.com/coder/websocket/wsjson"
	"golang.org/x/net/netutil"
	"golang.org/x/time/rate"
	"inchspace/macrelay/internal/protocol"
)

type client struct {
	id, ip string
	allow  []string
	send   chan protocol.Signal
	cancel context.CancelFunc
}

func (c *client) queue(s protocol.Signal) {
	select {
	case c.send <- s:
	default:
		c.cancel()
	}
}

func allowed(a, b *client) bool {
	return a != nil && b != nil && a != b && slices.Contains(a.allow, b.id) && slices.Contains(b.allow, a.id)
}

type hub struct {
	mu      sync.Mutex
	config  Config
	started time.Time
	users   map[string]*client
	tickets map[string]*ticket
	ports   map[int]*endpoint
	stats   Stats
	limit   *rate.Limiter
}

func newHub(config Config) *hub {
	speed := config.Mbps * 125000
	return &hub{
		config: config, started: time.Now(), users: make(map[string]*client),
		tickets: make(map[string]*ticket), ports: make(map[int]*endpoint),
		stats: config.Summary(), limit: rate.NewLimiter(rate.Limit(speed), max(16384, speed/8)),
	}
}

func event(name string) { json.NewEncoder(os.Stderr).Encode(map[string]string{"event": name}) }
func (h *hub) updatePeers() {
	for _, user := range h.users {
		update := protocol.Signal{Op: "peers"}
		for id, other := range h.users {
			if other == user {
				continue
			}
			update.Peers = append(update.Peers, id)
			if allowed(user, other) {
				update.Allowed = append(update.Allowed, id)
			}
		}
		slices.Sort(update.Peers)
		slices.Sort(update.Allowed)
		user.queue(update)
	}
}

func (h *hub) join(user *client) bool {
	h.mu.Lock()
	defer h.mu.Unlock()
	if old := h.users[user.id]; old != nil {
		old.cancel()
		h.remove(old)
	}
	if len(h.users) >= protocol.MaxPeers {
		return false
	}
	h.users[user.id] = user
	h.issue(user)
	h.updatePeers()
	event("joined")
	return true
}

func (h *hub) remove(user *client) {
	if h.users[user.id] != user {
		return
	}
	delete(h.users, user.id)
	for name, t := range h.tickets {
		if t.user == user {
			delete(h.tickets, name)
		}
	}
	for _, p := range h.ports {
		if p.ticket.user == user {
			p.closeLocked()
		}
	}
	h.updatePeers()
	event("left")
}

func (h *hub) handle(user *client, msg protocol.Signal) bool {
	h.mu.Lock()
	defer h.mu.Unlock()
	if h.users[user.id] != user {
		return false
	}
	switch msg.Op {
	case "allow":
		if len(msg.Peers) > 64 {
			return false
		}
		for _, id := range msg.Peers {
			if !protocol.ID.MatchString(id) {
				return false
			}
		}
		if !slices.Equal(user.allow, msg.Peers) {
			user.allow = msg.Peers
			h.updatePeers()
		}
	case "connect", "offer", "answer", "close":
		other := h.users[msg.Peer]
		if !allowed(user, other) {
			return true
		}
		other.queue(protocol.Signal{Op: msg.Op, Peer: user.id, Session: msg.Session, SDP: msg.SDP})
	default:
		return false
	}
	return true
}

func (h *hub) signal(w http.ResponseWriter, r *http.Request) {
	id := r.Header.Get("X-Inchspace-ID")
	if !protocol.ID.MatchString(id) || slices.Contains(h.config.Blocked, id) ||
		!hmac.Equal([]byte("Bearer "+h.config.DeviceToken(id)), []byte(r.Header.Get("Authorization"))) {
		w.WriteHeader(http.StatusUnauthorized)
		return
	}
	ws, err := websocket.Accept(w, r, nil)
	if err != nil {
		return
	}
	defer ws.CloseNow()
	ws.SetReadLimit(protocol.MaxSignal)
	ctx, cancel := context.WithCancel(r.Context())
	defer cancel()
	ip, _, _ := net.SplitHostPort(r.RemoteAddr)
	user := &client{id: id, ip: ip, cancel: cancel, send: make(chan protocol.Signal, 64)}
	if !h.join(user) {
		return
	}
	defer func() { h.mu.Lock(); defer h.mu.Unlock(); h.remove(user) }()
	go func() {
		defer cancel()
		limiter := rate.NewLimiter(10, 32)
		for {
			var msg protocol.Signal
			if wsjson.Read(ctx, ws, &msg) != nil || !limiter.Allow() || !h.handle(user, msg) {
				return
			}
		}
	}()
	heartbeat := time.NewTicker(10 * time.Second)
	defer heartbeat.Stop()
	refresh := time.NewTicker(4 * time.Minute)
	defer refresh.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-heartbeat.C:
			timeout, stop := context.WithTimeout(ctx, 8*time.Second)
			err = ws.Ping(timeout)
			stop()
		case <-refresh.C:
			h.mu.Lock()
			if h.users[id] == user {
				h.issue(user)
			}
			h.mu.Unlock()
		case msg := <-user.send:
			timeout, stop := context.WithTimeout(ctx, 8*time.Second)
			err = wsjson.Write(timeout, ws, msg)
			stop()
		}
		if err != nil {
			return
		}
	}
}

// A single process owns both TLS signaling and the matching TURN allocations.
func Run(ctx context.Context, config Config) error {
	if err := config.check(); err != nil {
		return err
	}
	h := newHub(config)
	listener, err := net.Listen("tcp4", config.AddressOn(config.Port))
	if err != nil {
		return err
	}
	defer listener.Close()
	relay, err := h.startTURN()
	if err != nil {
		return err
	}
	defer relay.Close()
	mux := http.NewServeMux()
	mux.HandleFunc("GET /v1/connect", h.signal)
	mux.HandleFunc("GET /v1/status", h.status)
	s := &http.Server{
		Handler: mux, TLSConfig: config.TLS(), MaxHeaderBytes: 4096,
		ReadHeaderTimeout: 8 * time.Second, IdleTimeout: 10 * time.Second,
		ErrorLog: log.New(io.Discard, "", 0), BaseContext: func(net.Listener) context.Context { return ctx },
	}
	stopped := context.AfterFunc(ctx, func() { s.Close() })
	defer stopped()
	event("started")
	defer event("stopped")
	err = s.ServeTLS(netutil.LimitListener(listener, 64), "", "")
	if err == http.ErrServerClosed {
		return nil
	}
	return err
}
