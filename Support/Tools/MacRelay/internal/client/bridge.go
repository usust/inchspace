// Package client is a private stdin/stdout bridge. Its only payloads are opaque
// envelopes encrypted and authenticated in the app, before entering this process.
package client

import (
	"bufio"
	"context"
	"crypto/rand"
	"encoding/json"
	"io"
	"slices"
	"time"

	"github.com/pion/webrtc/v4"
	"inchspace/macrelay/internal/protocol"
)

type Command struct {
	protocol.Credentials
	Op         string   `json:"op"`
	ID         string   `json:"id"`
	Peer       string   `json:"peer"`
	Peers      []string `json:"peers"`
	Tag        string   `json:"tag"`
	ForceRelay bool     `json:"forceRelay"`
	Data       []byte   `json:"data"`
}

type Event struct {
	Op    string    `json:"op"`
	Peer  string    `json:"peer,omitempty"`
	Peers *[]string `json:"peers,omitempty"`
	Route string    `json:"route,omitempty"`
	Tag   string    `json:"tag,omitempty"`
	Error string    `json:"error,omitempty"`
	Data  []byte    `json:"data,omitempty"`
}

type bridge struct {
	ctx           context.Context
	start         Command
	session       *session
	relay         protocol.TURN
	links         map[string]*link
	allow, mutual []string
	output        *json.Encoder
	cancel        context.CancelFunc
	updates       chan update
}

type link struct {
	ctx          context.Context
	cancel       context.CancelFunc
	peer, id     string
	pc           *webrtc.PeerConnection
	dc           *webrtc.DataChannel
	queue        []Command
	created      time.Time
	writing      bool
	writingSince time.Time
}

func Run(ctx context.Context, input io.Reader, output io.Writer) {
	ctx, cancel := context.WithCancel(ctx)
	defer cancel()
	b := &bridge{ctx: ctx, cancel: cancel, output: json.NewEncoder(output), links: make(map[string]*link), updates: make(chan update, 16)}
	scanner := bufio.NewScanner(input)
	scanner.Buffer(make([]byte, 4096), protocol.MaxPayload*4/3+4096)
	if !scanner.Scan() || len(scanner.Bytes()) > 16384 || json.Unmarshal(scanner.Bytes(), &b.start) != nil ||
		b.start.Op != "start" || !b.start.Valid() || !protocol.ID.MatchString(b.start.ID) || !validIDs(b.start.Peers) {
		b.emit(Event{Op: "error", Error: "互联配置无效"})
		return
	}
	b.allow = b.start.Peers
	commands := make(chan Command)
	go func() {
		defer cancel()
		for scanner.Scan() {
			var cmd Command
			if json.Unmarshal(scanner.Bytes(), &cmd) != nil {
				cmd = Command{}
			}
			select {
			case <-ctx.Done():
				return
			case commands <- cmd:
			}
		}
	}()
	events := make(chan notice, 32)
	go reconnect(ctx, b.start, events)
	timer := time.NewTicker(time.Second)
	defer timer.Stop()
	for {
		select {
		case <-ctx.Done():
			for _, l := range b.links {
				l.shutdown()
			}
			return
		case cmd := <-commands:
			b.command(cmd)
		case msg := <-events:
			b.signal(msg)
		case change := <-b.updates:
			b.changed(change)
		case now := <-timer.C:
			for _, l := range b.links {
				if (l.pc == nil && now.Sub(l.created) > 5*time.Second) ||
					(l.dc == nil && now.Sub(l.created) > 15*time.Second) ||
					(l.writing && now.Sub(l.writingSince) > 42*time.Second) {
					b.drop(l, true)
				}
			}
		}
	}
}

func validIDs(ids []string) bool {
	if len(ids) > 64 {
		return false
	}
	for _, id := range ids {
		if !protocol.ID.MatchString(id) {
			return false
		}
	}
	return true
}

func (b *bridge) emit(ev Event) {
	if b.output.Encode(ev) != nil {
		b.cancel()
	}
}

func (b *bridge) signal(msg notice) {
	switch msg.Op {
	case "":
		b.session = nil
		b.mutual = nil
		for _, l := range b.links {
			b.drop(l, false)
		}
		b.emit(Event{Op: "offline"})
		b.emit(Event{Op: "peers", Peers: &[]string{}})
	case "turn":
		if msg.TURN == nil || msg.TURN.Port < 1024 || msg.TURN.Port > 65535 {
			msg.session.cancel()
			return
		}
		b.relay = *msg.TURN
		if b.session == nil {
			b.session = msg.session
			b.session.send(protocol.Signal{Op: "allow", Peers: b.allow})
			b.emit(Event{Op: "ready"})
		}
	case "peers":
		if b.session == nil || !validIDs(msg.Peers) || !validIDs(msg.Allowed) {
			return
		}
		b.mutual = msg.Allowed
		peers := append([]string{}, msg.Peers...)
		b.emit(Event{Op: "peers", Peers: &peers})
		for _, l := range b.links {
			if !b.canConnect(l.peer) {
				if l.id != "" {
					b.drop(l, false)
				}
				continue
			}
			if l.id == "" {
				b.request(l)
			}
		}
	default:
		if !b.canConnect(msg.Peer) {
			return
		}
		l := b.links[msg.Peer]
		switch msg.Op {
		case "connect":
			if b.start.ID < msg.Peer && l == nil {
				b.request(b.newLink(msg.Peer))
			}
		case "offer":
			if b.start.ID <= msg.Peer || msg.Session == "" || len(msg.Session) > 128 {
				return
			}
			if l != nil && l.id != "" {
				b.drop(l, false)
				l = nil
			}
			if l == nil {
				l = b.newLink(msg.Peer)
			}
			l.id = msg.Session
			b.negotiate(l, msg.SDP)
		case "answer":
			if l != nil && b.start.ID < msg.Peer && l.pc != nil && msg.Session == l.id {
				if l.pc.SetRemoteDescription(webrtc.SessionDescription{Type: webrtc.SDPTypeAnswer, SDP: msg.SDP}) != nil {
					b.drop(l, true)
				}
			}
		case "close":
			if l != nil && (l.id == msg.Session || l.id == "" || msg.Session == "") {
				b.drop(l, false)
			}
		}
	}
}

func (b *bridge) canConnect(id string) bool {
	return b.session != nil && id != b.start.ID && slices.Contains(b.allow, id) && slices.Contains(b.mutual, id)
}

func (b *bridge) command(cmd Command) {
	switch cmd.Op {
	case "allow":
		if !validIDs(cmd.Peers) {
			cmd.Peers = nil
		}
		b.allow = cmd.Peers
		for _, l := range b.links {
			if !slices.Contains(b.allow, l.peer) {
				b.drop(l, true)
			}
		}
		if b.session != nil {
			b.session.send(protocol.Signal{Op: "allow", Peers: b.allow})
		}
	case "disconnect":
		if l := b.links[cmd.Peer]; l != nil {
			b.drop(l, true)
		}
	case "send", "connect":
		if b.session == nil || !slices.Contains(b.allow, cmd.Peer) || cmd.Peer == b.start.ID {
			b.emit(Event{Op: "error", Tag: cmd.Tag, Error: "设备未在线或未授权"})
			return
		}
		if cmd.Op == "send" {
			if len(cmd.Data) == 0 || len(cmd.Data) > protocol.MaxPayload || len(cmd.Tag) > 128 {
				b.emit(Event{Op: "error", Tag: cmd.Tag, Error: "传输数据大小无效"})
				return
			}
			queued := len(cmd.Data)
			items := 0
			for _, l := range b.links {
				for _, pending := range l.queue {
					queued += len(pending.Data)
					items++
				}
			}
			if queued > 2*protocol.MaxPayload || items >= 32 {
				b.emit(Event{Op: "error", Tag: cmd.Tag, Error: "传输队列已满"})
				return
			}
		}
		l := b.links[cmd.Peer]
		if l == nil {
			l = b.newLink(cmd.Peer)
		}
		if cmd.Op == "send" {
			l.queue = append(l.queue, cmd)
		}
		if l.id == "" && b.canConnect(l.peer) {
			b.request(l)
		}
		b.writeNext(l)
	default:
		b.emit(Event{Op: "error", Tag: cmd.Tag, Error: "互联指令无效"})
	}
}

func (b *bridge) newLink(peer string) *link {
	ctx, cancel := context.WithCancel(b.ctx)
	l := &link{ctx: ctx, cancel: cancel, peer: peer, created: time.Now()}
	b.links[peer] = l
	return l
}

// A deterministic offerer prevents simultaneous connects from creating two
// associations. Both endpoints have the same file access and transport roles.
func (b *bridge) request(l *link) {
	if b.start.ID < l.peer {
		l.id = rand.Text()
		b.negotiate(l, "")
		return
	}
	b.session.send(protocol.Signal{Op: "connect", Peer: l.peer})
}

func (l *link) shutdown() {
	l.cancel()
	if l.pc != nil {
		go l.pc.Close()
	}
}

func (b *bridge) drop(l *link, tell bool) {
	delete(b.links, l.peer)
	l.shutdown()
	if tell && b.session != nil {
		b.session.send(protocol.Signal{Op: "close", Peer: l.peer, Session: l.id})
	}
	for _, cmd := range l.queue {
		b.emit(Event{Op: "error", Tag: cmd.Tag, Error: "设备连接中断或超时"})
	}
	b.emit(Event{Op: "route", Peer: l.peer, Route: "closed"})
}

func (b *bridge) writeNext(l *link) {
	if l.dc == nil || l.writing || len(l.queue) == 0 {
		return
	}
	l.writing = true
	l.writingSince = time.Now()
	go b.write(l, l.dc, l.queue[0].Data)
}
