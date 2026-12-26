package server

import (
	"crypto/hmac"
	"encoding/json"
	"errors"
	"io"
	"net"
	"net/http"
	"strconv"
	"time"

	"inchspace/macrelay/internal/protocol"
)

// Stats counts encrypted datagrams at the virtual TURN switch. A packet is
// counted once on arrival and once on delivery, irrespective of TCP/UDP.
type Stats struct {
	Version     string   `json:"version"`
	Host        string   `json:"host"`
	Port        int      `json:"port"`
	TurnPort    int      `json:"turn_port"`
	Mbps        int      `json:"mbps"`
	Pin         string   `json:"pin"`
	Online      int      `json:"online"`
	Allocations int      `json:"allocations"`
	Uptime      int64    `json:"uptime"`
	RX          uint64   `json:"rx"`
	TX          uint64   `json:"tx"`
	Dropped     uint64   `json:"dropped"`
	Blocked     []string `json:"blocked"`
}

func (c Config) Summary() Stats {
	return Stats{Version: protocol.Version, Host: c.Host, Port: c.Port, TurnPort: c.TurnPort, Mbps: c.Mbps, Pin: c.Pin, Blocked: append([]string{}, c.Blocked...)}
}

func (h *hub) status(w http.ResponseWriter, r *http.Request) {
	ip, _, _ := net.SplitHostPort(r.RemoteAddr)
	if ip != "127.0.0.1" || !hmac.Equal([]byte(r.Header.Get("Authorization")), []byte("Bearer "+h.config.DeviceToken("status"))) {
		w.WriteHeader(http.StatusUnauthorized)
		return
	}
	h.mu.Lock()
	stats := h.stats
	stats.Online = len(h.users)
	stats.Allocations = len(h.ports)
	stats.Uptime = int64(time.Since(h.started).Seconds())
	h.mu.Unlock()
	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(stats)
}

func (c Config) Status() (Stats, error) {
	var stats Stats
	client := protocol.PinnedClient(c.Pin)
	client.Timeout = 4 * time.Second
	req, err := http.NewRequest("GET", "https://127.0.0.1:"+strconv.Itoa(c.Port)+"/v1/status", nil)
	if err != nil {
		return stats, err
	}
	req.Header.Set("Authorization", "Bearer "+c.DeviceToken("status"))
	res, err := client.Do(req)
	if err != nil {
		return stats, err
	}
	defer res.Body.Close()
	if res.StatusCode != http.StatusOK {
		return stats, errors.New("relay unavailable")
	}
	err = json.NewDecoder(io.LimitReader(res.Body, 8192)).Decode(&stats)
	return stats, err
}
