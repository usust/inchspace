// Package protocol defines the private TLS control channel. File operations and
// their end-to-end encrypted payloads never enter this channel.
package protocol

import (
	"crypto/sha256"
	"crypto/tls"
	"encoding/hex"
	"errors"
	"net"
	"net/http"
	"regexp"
	"strconv"
	"time"
)

const (
	Version    = "1.0.0"
	MaxPeers   = 8
	MaxSignal  = 64 << 10
	MaxPayload = (36 << 20) + 37 // sealed envelope, request/reply byte and textual UUID
)

var ID = regexp.MustCompile("^[0-9a-f]{64}$")

// Credentials contains the deployment secret only at installation time. For a
// bridge process Token is the scoped device token derived by the parent app.
type Credentials struct {
	Host  string `json:"host"`
	Port  int    `json:"port"`
	Pin   string `json:"pin"`
	Token string `json:"token"`
}

func (c Credentials) Address() string { return net.JoinHostPort(c.Host, strconv.Itoa(c.Port)) }
func (c Credentials) Valid() bool {
	ip := net.ParseIP(c.Host).To4()
	if ip == nil || ip.String() != c.Host {
		return false
	}
	shared := ip[0] == 100 && ip[1] >= 64 && ip[1] <= 127
	benchmark := ip[0] == 198 && (ip[1] == 18 || ip[1] == 19)
	if c.Host != "127.0.0.1" && (!ip.IsGlobalUnicast() || ip.IsPrivate() || ip[0] == 0 || ip[0] >= 224 || shared || benchmark) {
		return false
	}
	return c.Port >= 1024 && c.Port <= 65535 && ID.MatchString(c.Pin) && ID.MatchString(c.Token)
}

func Fingerprint(der []byte) string { sum := sha256.Sum256(der); return hex.EncodeToString(sum[:]) }

func PinnedClient(pin string) *http.Client {
	// The installation creates a private, self-signed leaf. Require its exact
	// DER fingerprint before sending any bearer token. Never follow redirects.
	cfg := &tls.Config{MinVersion: tls.VersionTLS13, InsecureSkipVerify: true, VerifyConnection: func(state tls.ConnectionState) error {
		if len(state.PeerCertificates) == 1 {
			leaf := state.PeerCertificates[0]
			if Fingerprint(leaf.Raw) == pin && time.Now().Before(leaf.NotAfter) && time.Now().After(leaf.NotBefore) {
				return nil
			}
		}
		return errors.New("untrusted relay certificate")
	}}
	return &http.Client{
		Transport:     &http.Transport{TLSClientConfig: cfg, DisableKeepAlives: true},
		CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
	}
}

type Signal struct {
	Op      string   `json:"op"`
	Peer    string   `json:"peer,omitempty"`
	Peers   []string `json:"peers,omitempty"`
	Allowed []string `json:"allowed,omitempty"`
	Session string   `json:"session,omitempty"`
	SDP     string   `json:"sdp,omitempty"`
	TURN    *TURN    `json:"turn,omitempty"`
}

type TURN struct {
	Port     int    `json:"port"`
	Username string `json:"username"`
	Password string `json:"password"`
}
