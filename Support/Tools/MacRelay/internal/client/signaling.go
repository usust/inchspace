package client

import (
	"context"
	"net/http"
	"time"

	"github.com/coder/websocket"
	"github.com/coder/websocket/wsjson"
	"inchspace/macrelay/internal/protocol"
)

type session struct {
	messages chan protocol.Signal
	cancel   context.CancelFunc
}

type notice struct {
	protocol.Signal
	session *session
}

func (s *session) send(msg protocol.Signal) {
	select {
	case s.messages <- msg:
	default:
		s.cancel()
	}
}

func reconnect(ctx context.Context, start Command, events chan<- notice) {
	delay := time.Second
	for ctx.Err() == nil {
		before := time.Now()
		signIn(ctx, start, events)
		select {
		case events <- notice{}:
		case <-ctx.Done():
			return
		}
		if time.Since(before) > 30*time.Second {
			delay = time.Second
		}
		select {
		case <-ctx.Done():
			return
		case <-time.After(delay):
		}
		delay = min(delay*2, 15*time.Second)
	}
}

func signIn(ctx context.Context, start Command, events chan<- notice) {
	ctx, cancel := context.WithCancel(ctx)
	defer cancel()
	s := &session{messages: make(chan protocol.Signal, 64), cancel: cancel}
	opts := &websocket.DialOptions{HTTPClient: protocol.PinnedClient(start.Pin), HTTPHeader: http.Header{}}
	opts.HTTPHeader.Set("Authorization", "Bearer "+start.Token)
	opts.HTTPHeader.Set("X-Inchspace-ID", start.ID)
	timeout, stop := context.WithTimeout(ctx, 8*time.Second)
	conn, _, err := websocket.Dial(timeout, "wss://"+start.Address()+"/v1/connect", opts)
	stop()
	if err != nil {
		return
	}
	defer conn.CloseNow()
	conn.SetReadLimit(protocol.MaxSignal)
	go func() {
		defer cancel()
		clock := time.NewTicker(10 * time.Second)
		defer clock.Stop()
		for {
			var err error
			select {
			case <-ctx.Done():
				return
			case <-clock.C:
				t, done := context.WithTimeout(ctx, 8*time.Second)
				err = conn.Ping(t)
				done()
			case msg := <-s.messages:
				t, done := context.WithTimeout(ctx, 8*time.Second)
				err = wsjson.Write(t, conn, msg)
				done()
			}
			if err != nil {
				return
			}
		}
	}()
	for {
		var update protocol.Signal
		if wsjson.Read(ctx, conn, &update) != nil {
			return
		}
		select {
		case events <- notice{Signal: update, session: s}:
		case <-ctx.Done():
			return
		}
	}
}
