package client

import (
	"encoding/binary"
	"io"
	"net"
	"strconv"
	"sync"
	"sync/atomic"
	"time"

	"github.com/pion/ice/v4"
	"github.com/pion/logging"
	"github.com/pion/webrtc/v4"
	"inchspace/macrelay/internal/protocol"
)

const channelName = "inchspace-files/1"
const frameSize = 16 << 10
const headerSize = 8

type update struct {
	link *link
	op   string
	dc   *webrtc.DataChannel
	data []byte
	sdp  string
}

func (b *bridge) post(ev update) {
	select {
	case b.updates <- ev:
	case <-ev.link.ctx.Done():
	}
}

func (b *bridge) changed(ev update) {
	l := ev.link
	if b.links[l.peer] != l {
		return
	}
	switch ev.op {
	case "offer", "answer":
		b.session.send(protocol.Signal{Op: ev.op, Peer: l.peer, Session: l.id, SDP: ev.sdp})
	case "open":
		l.dc = ev.dc
		route := "p2p"
		pair, err := l.pc.SCTP().Transport().ICETransport().GetSelectedCandidatePair()
		if err != nil || pair == nil {
			b.drop(l, true)
			return
		}
		if pair.Local.Typ == webrtc.ICECandidateTypeRelay || pair.Remote.Typ == webrtc.ICECandidateTypeRelay {
			route = "relay"
		}
		if b.start.ForceRelay && route != "relay" {
			b.drop(l, true)
			return
		}
		b.emit(Event{Op: "route", Peer: l.peer, Route: route})
		b.writeNext(l)
	case "data":
		b.emit(Event{Op: "data", Peer: l.peer, Data: ev.data})
	case "sent":
		l.writing = false
		l.queue[0] = Command{}
		l.queue = l.queue[1:]
		b.writeNext(l)
	case "failed":
		b.drop(l, true)
	}
}

func (b *bridge) negotiate(l *link, offer string) {
	settings := webrtc.SettingEngine{LoggerFactory: &logging.DefaultLoggerFactory{Writer: io.Discard}}
	settings.SetICEMulticastDNSMode(ice.MulticastDNSModeDisabled)
	settings.SetNetworkTypes([]webrtc.NetworkType{webrtc.NetworkTypeUDP4})
	settings.SetICEProxyDialer(&net.Dialer{Timeout: 3 * time.Second})
	settings.SetSTUNGatherTimeout(1200 * time.Millisecond)
	settings.SetICETimeouts(4*time.Second, 7*time.Second, 2*time.Second)
	settings.SetRelayAcceptanceMinWait(900 * time.Millisecond)
	settings.SetSCTPMaxMessageSize(frameSize)
	if b.start.Host == "127.0.0.1" {
		settings.SetIncludeLoopbackCandidate(true)
		settings.SetIPFilter(func(ip net.IP) bool { return ip.Equal(net.IPv4(127, 0, 0, 1)) })
		settings.SetRemoteIPFilter(func(ip net.IP) bool { return ip.Equal(net.IPv4(127, 0, 0, 1)) })
	} else {
		settings.SetRemoteIPFilter(func(ip net.IP) bool { return ip.IsGlobalUnicast() })
	}
	addr := net.JoinHostPort(b.start.Host, strconv.Itoa(b.relay.Port))
	turn := webrtc.ICEServer{
		URLs:     []string{"turn:" + addr + "?transport=udp", "turn:" + addr + "?transport=tcp"},
		Username: b.relay.Username, Credential: b.relay.Password,
	}
	cfg := webrtc.Configuration{ICEServers: []webrtc.ICEServer{turn}}
	if b.start.ForceRelay {
		cfg.ICETransportPolicy = webrtc.ICETransportPolicyRelay
	} else {
		cfg.ICEServers = append(cfg.ICEServers, webrtc.ICEServer{URLs: []string{"stun:" + addr}})
	}
	pc, err := webrtc.NewAPI(webrtc.WithSettingEngine(settings)).NewPeerConnection(cfg)
	if err != nil {
		b.drop(l, true)
		return
	}
	l.pc = pc
	failed := func() { b.post(update{link: l, op: "failed"}) }
	pc.OnConnectionStateChange(func(state webrtc.PeerConnectionState) {
		if state == webrtc.PeerConnectionStateFailed || state == webrtc.PeerConnectionStateClosed {
			failed()
		}
	})
	var attached atomic.Bool
	bind := func(dc *webrtc.DataChannel) {
		if dc.Label() != channelName || !dc.Ordered() || !attached.CompareAndSwap(false, true) {
			failed()
			return
		}
		opened := sync.OnceFunc(func() { b.post(update{link: l, op: "open", dc: dc}) })
		dc.OnOpen(opened)
		dc.OnClose(failed)
		dc.OnError(func(error) { failed() })
		var a assembly
		dc.OnMessage(func(msg webrtc.DataChannelMessage) {
			opened()
			if msg.IsString {
				failed()
				return
			}
			data, ok := a.consume(msg.Data)
			if !ok {
				failed()
				return
			}
			if data != nil {
				b.post(update{link: l, op: "data", data: data})
			}
		})
	}
	pc.OnDataChannel(bind)
	go func() {
		var local webrtc.SessionDescription
		var err error
		if offer == "" {
			dc, createErr := pc.CreateDataChannel(channelName, nil)
			if createErr != nil {
				failed()
				return
			}
			bind(dc)
			local, err = pc.CreateOffer(nil)
		} else {
			if pc.SetRemoteDescription(webrtc.SessionDescription{Type: webrtc.SDPTypeOffer, SDP: offer}) != nil {
				failed()
				return
			}
			local, err = pc.CreateAnswer(nil)
		}
		if err != nil {
			failed()
			return
		}
		gathered := webrtc.GatheringCompletePromise(pc)
		if pc.SetLocalDescription(local) != nil {
			failed()
			return
		}
		// A blocked UDP port must not hold up a working TCP allocation.
		select {
		case <-l.ctx.Done():
			return
		case <-gathered:
		case <-time.After(2500 * time.Millisecond):
		}
		result := pc.LocalDescription()
		if result == nil {
			failed()
			return
		}
		b.post(update{link: l, op: result.Type.String(), sdp: result.SDP})
	}()
}

// Each reliable, ordered message carries a total length and contiguous offset.
// Fragmentation below the SCTP message limit is independent of the file format.
type assembly struct {
	buf   []byte
	total int
}

func (a *assembly) consume(frame []byte) ([]byte, bool) {
	if len(frame) <= headerSize || len(frame) > frameSize {
		return nil, false
	}
	total := int(binary.BigEndian.Uint32(frame))
	off := int(binary.BigEndian.Uint32(frame[4:]))
	if total > protocol.MaxPayload || off != len(a.buf) || (off > 0 && total != a.total) || off+len(frame)-headerSize > total {
		return nil, false
	}
	a.total = total
	a.buf = append(a.buf, frame[headerSize:]...)
	if len(a.buf) < a.total {
		return nil, true
	}
	data := a.buf
	*a = assembly{}
	return data, true
}

func (b *bridge) write(l *link, dc *webrtc.DataChannel, data []byte) {
	for off := 0; off < len(data); {
		for dc.BufferedAmount() > 512<<10 {
			select {
			case <-l.ctx.Done():
				return
			case <-time.After(5 * time.Millisecond):
			}
		}
		if l.ctx.Err() != nil {
			return
		}
		n := min(len(data)-off, frameSize-headerSize)
		frame := make([]byte, n+headerSize)
		binary.BigEndian.PutUint32(frame, uint32(len(data)))
		binary.BigEndian.PutUint32(frame[4:], uint32(off))
		copy(frame[headerSize:], data[off:off+n])
		if dc.Send(frame) != nil {
			b.post(update{link: l, op: "failed"})
			return
		}
		off += n
	}
	b.post(update{link: l, op: "sent"})
}
