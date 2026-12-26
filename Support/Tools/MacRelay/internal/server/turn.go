package server

import (
	"crypto/rand"
	"errors"
	"io"
	"net"
	"time"

	"github.com/pion/logging"
	"github.com/pion/stun/v4"
	"github.com/pion/turn/v5"
	"golang.org/x/net/netutil"
	"golang.org/x/time/rate"
	"inchspace/macrelay/internal/protocol"
)

const realm = "inchspace"

var denied = errors.New("relay destination prohibited")

type ticket struct {
	user    *client
	expires time.Time
	key     []byte
}

func (h *hub) issue(c *client) {
	// Each credential can create allocations for five minutes. Subsequent
	// refreshes are valid only for that signaling session's existing allocations.
	for name, t := range h.tickets {
		if time.Now().After(t.expires) && !h.inUse(t) {
			delete(h.tickets, name)
		}
	}
	name, pass := rand.Text(), rand.Text()
	h.tickets[name] = &ticket{user: c, expires: time.Now().Add(5 * time.Minute), key: turn.GenerateAuthKey(name, realm, pass)}
	c.queue(protocol.Signal{Op: "turn", TURN: &protocol.TURN{Port: h.config.TurnPort, Username: name, Password: pass}})
}

func (h *hub) inUse(t *ticket) bool {
	for _, p := range h.ports {
		if p.ticket == t {
			return true
		}
	}
	return false
}

func (h *hub) auth(a *turn.RequestAttributes) (string, []byte, bool) {
	h.mu.Lock()
	defer h.mu.Unlock()
	t := h.tickets[a.Username]
	ip, _, _ := net.SplitHostPort(a.SrcAddr.String())
	if t == nil || a.Realm != realm || t.user.ip != ip || (time.Now().After(t.expires) && (a.Method == stun.MethodAllocate || !h.inUse(t))) {
		return "", nil, false
	}
	return a.Username, t.key, true
}

func (h *hub) known(ip string) bool {
	h.mu.Lock()
	defer h.mu.Unlock()
	for _, user := range h.users {
		if ip == user.ip {
			return true
		}
	}
	return false
}

// Ignore unauthenticated STUN discovery from IPs without an active WSS login.
type filteredUDP struct {
	net.PacketConn
	hub      *hub
	bindings *rate.Limiter
}

func (f *filteredUDP) ReadFrom(b []byte) (int, net.Addr, error) {
	for {
		n, addr, err := f.PacketConn.ReadFrom(b)
		if err != nil {
			return 0, nil, err
		}
		if n < 4 || !f.hub.known(addr.(*net.UDPAddr).IP.String()) {
			continue
		}
		if b[0] == 0 && b[1] == 1 && !f.bindings.Allow() {
			continue
		}
		return n, addr, nil
	}
}

type filteredTCP struct {
	net.Listener
	hub *hub
}

func (f *filteredTCP) Accept() (net.Conn, error) {
	for {
		conn, err := f.Listener.Accept()
		if err != nil {
			return nil, err
		}
		ip, _, _ := net.SplitHostPort(conn.RemoteAddr().String())
		if f.hub.known(ip) {
			return &idleConn{conn}, nil
		}
		conn.Close()
	}
}

type idleConn struct{ net.Conn }

func (c *idleConn) Read(p []byte) (int, error) {
	c.SetReadDeadline(time.Now().Add(90 * time.Second))
	return c.Conn.Read(p)
}

func (c *idleConn) Write(p []byte) (int, error) {
	c.SetWriteDeadline(time.Now().Add(10 * time.Second))
	return c.Conn.Write(p)
}

func (h *hub) startTURN() (*turn.Server, error) {
	addr := h.config.AddressOn(h.config.TurnPort)
	udp, err := net.ListenPacket("udp4", addr)
	if err != nil {
		return nil, err
	}
	tcp, err := net.Listen("tcp4", addr)
	if err != nil {
		udp.Close()
		return nil, err
	}
	permit := func(_ net.Addr, ip net.IP) bool { return ip.Equal(net.ParseIP(h.config.Host)) }
	cfg := turn.ServerConfig{
		Realm: realm, AuthHandler: h.auth, LoggerFactory: &logging.DefaultLoggerFactory{Writer: io.Discard},
		PacketConnConfigs: []turn.PacketConnConfig{{PacketConn: &filteredUDP{udp, h, rate.NewLimiter(32, 64)}, RelayAddressGenerator: h, PermissionHandler: permit}},
		ListenerConfigs:   []turn.ListenerConfig{{Listener: &filteredTCP{netutil.LimitListener(tcp, 64), h}, RelayAddressGenerator: h, PermissionHandler: permit}},
	}
	srv, err := turn.NewServer(cfg)
	if err != nil {
		udp.Close()
		tcp.Close()
	}
	return srv, err
}

// A TURN allocation is a port on an in-memory switch. Never dial or bind the
// advertised address. Only the other Mac's authorized allocation is reachable,
// even if a client requests a different port on the same public IPv4 address.
type datagram struct {
	from  *endpoint
	data  []byte
	ready time.Time
}

type endpoint struct {
	hub    *hub
	ticket *ticket
	addr   *net.UDPAddr
	inbox  chan datagram
	closed chan struct{}
}

func (h *hub) Validate() error { return h.config.check() }
func (h *hub) AllocateListener(turn.AllocateListenerConfig) (net.Listener, net.Addr, error) {
	return nil, nil, denied
}

func (h *hub) AllocateConn(turn.AllocateConnConfig) (net.Conn, error) { return nil, denied }
func (h *hub) AllocatePacketConn(c turn.AllocateListenerConfig) (net.PacketConn, net.Addr, error) {
	h.mu.Lock()
	defer h.mu.Unlock()
	t := h.tickets[c.UserID]
	if c.Network != "udp4" || c.RequestedPort != 0 || t == nil || time.Now().After(t.expires) {
		return nil, nil, denied
	}
	count := 0
	for _, p := range h.ports {
		if p.ticket.user == t.user {
			count++
		}
	}
	if count >= 16 {
		return nil, nil, denied
	}
	for port := h.config.MinPort; port <= h.config.MaxPort; port++ {
		if h.ports[port] != nil {
			continue
		}
		addr := &net.UDPAddr{IP: net.ParseIP(h.config.Host).To4(), Port: port}
		p := &endpoint{hub: h, ticket: t, addr: addr, inbox: make(chan datagram, 1024), closed: make(chan struct{})}
		h.ports[port] = p
		return p, addr, nil
	}
	return nil, nil, denied
}

func (p *endpoint) LocalAddr() net.Addr              { return p.addr }
func (p *endpoint) SetDeadline(time.Time) error      { return errors.ErrUnsupported }
func (p *endpoint) SetWriteDeadline(time.Time) error { return errors.ErrUnsupported }
func (p *endpoint) SetReadDeadline(time.Time) error  { return errors.ErrUnsupported }
func (p *endpoint) closeLocked() {
	if p.hub.ports[p.addr.Port] == p {
		delete(p.hub.ports, p.addr.Port)
		close(p.closed)
	}
}

func (p *endpoint) Close() error {
	p.hub.mu.Lock()
	defer p.hub.mu.Unlock()
	p.closeLocked()
	return nil
}

func (p *endpoint) ReadFrom(b []byte) (int, net.Addr, error) {
	for {
		var d datagram
		select {
		case d = <-p.inbox:
		case <-p.closed:
			return 0, nil, net.ErrClosed
		}
		if delay := time.Until(d.ready); delay > 0 {
			select {
			case <-time.After(delay):
			case <-p.closed:
				return 0, nil, net.ErrClosed
			}
		}
		// Check authorization again after pacing, including allocation reuse.
		h := p.hub
		h.mu.Lock()
		if h.ports[p.addr.Port] != p {
			h.mu.Unlock()
			return 0, nil, net.ErrClosed
		}
		if h.ports[d.from.addr.Port] != d.from || !allowed(d.from.ticket.user, p.ticket.user) {
			h.stats.Dropped++
			h.mu.Unlock()
			continue
		}
		h.stats.TX += uint64(len(d.data))
		h.mu.Unlock()
		return copy(b, d.data), d.from.addr, nil
	}
}

func (p *endpoint) WriteTo(b []byte, destination net.Addr) (int, error) {
	addr, ok := destination.(*net.UDPAddr)
	if !ok || !p.addr.IP.Equal(addr.IP) || len(b) > 1600 {
		return 0, denied
	}
	h := p.hub
	h.mu.Lock()
	defer h.mu.Unlock()
	dest := h.ports[addr.Port]
	if h.ports[p.addr.Port] != p || dest == nil || !allowed(p.ticket.user, dest.ticket.user) {
		return 0, denied
	}
	h.stats.RX += uint64(len(b))
	// Reserve delivery time without blocking the shared STUN/TURN read loop.
	// Bound both queue length and waiting time in case a client floods a link.
	now := time.Now()
	r := h.limit.ReserveN(now, len(b))
	if r.OK() {
		if delay := r.DelayFrom(now); delay <= time.Second {
			select {
			case dest.inbox <- datagram{from: p, data: append([]byte(nil), b...), ready: now.Add(delay)}:
				return len(b), nil
			default:
			}
		}
		r.CancelAt(now)
	}
	h.stats.Dropped++
	return len(b), nil
}
