package server

import (
	"crypto/ed25519"
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"encoding/hex"
	"encoding/json"
	"errors"
	"math/big"
	"net"
	"os"
	"path/filepath"
	"slices"
	"syscall"
	"time"

	"inchspace/macrelay/internal/protocol"
)

type Config struct {
	protocol.Credentials
	TurnPort    int      `json:"turn_port"`
	MinPort     int      `json:"min_port"`
	MaxPort     int      `json:"max_port"`
	Mbps        int      `json:"mbps"`
	Certificate []byte   `json:"certificate"`
	PrivateKey  []byte   `json:"private_key"`
	Blocked     []string `json:"blocked"`
}

func (c *Config) SetBlocked(id string, blocked bool) error {
	if !protocol.ID.MatchString(id) {
		return errors.New("invalid device ID")
	}
	i := slices.Index(c.Blocked, id)
	if blocked && i < 0 {
		if len(c.Blocked) >= 64 {
			return errors.New("device block list is full")
		}
		c.Blocked = append(c.Blocked, id)
	} else if !blocked && i >= 0 {
		c.Blocked = slices.Delete(c.Blocked, i, i+1)
	}
	return nil
}

func (c Config) BindIP() string {
	if c.Host == "127.0.0.1" {
		return c.Host
	}
	return "0.0.0.0"
}

func (c Config) check() error {
	if len(c.Blocked) > 64 {
		return errors.New("invalid device block list")
	}
	for _, id := range c.Blocked {
		if !protocol.ID.MatchString(id) {
			return errors.New("invalid device ID")
		}
	}
	if !c.Valid() || c.Port == c.TurnPort || c.TurnPort < 1024 || c.TurnPort > 65535 ||
		c.MinPort < 1024 || c.MaxPort > 65535 || c.MinPort > c.MaxPort-3 ||
		c.Mbps < 1 || c.Mbps > 10000 || (c.MinPort <= c.TurnPort && c.TurnPort <= c.MaxPort) {
		return errors.New("invalid relay configuration")
	}
	cert, err := x509.ParseCertificate(c.Certificate)
	if err != nil || protocol.Fingerprint(c.Certificate) != c.Pin || len(c.PrivateKey) != ed25519.SeedSize ||
		!ed25519.NewKeyFromSeed(c.PrivateKey).Public().(ed25519.PublicKey).Equal(cert.PublicKey) {
		return errors.New("invalid relay certificate")
	}
	return nil
}

func (c Config) TLS() *tls.Config {
	cert := tls.Certificate{Certificate: [][]byte{c.Certificate}, PrivateKey: ed25519.NewKeyFromSeed(c.PrivateKey)}
	return &tls.Config{Certificates: []tls.Certificate{cert}, MinVersion: tls.VersionTLS13}
}

func (c Config) DeviceToken(id string) string {
	key, _ := hex.DecodeString(c.Token)
	mac := hmac.New(sha256.New, key)
	mac.Write([]byte("inchspace-relay/1/" + id))
	return hex.EncodeToString(mac.Sum(nil))
}

func Generate(c Config) (Config, error) {
	public, private, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		return c, err
	}
	template := &x509.Certificate{
		SerialNumber: big.NewInt(1), NotBefore: time.Now().Add(-24 * time.Hour), NotAfter: time.Now().AddDate(10, 0, 0),
		KeyUsage: x509.KeyUsageDigitalSignature, ExtKeyUsage: []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
	}
	c.Certificate, err = x509.CreateCertificate(rand.Reader, template, template, public, private)
	if err != nil {
		return c, err
	}
	c.PrivateKey = private.Seed()
	c.Pin = protocol.Fingerprint(c.Certificate)
	key := make([]byte, 32)
	rand.Read(key)
	c.Token = hex.EncodeToString(key)
	return c, c.check()
}

func Load(path string) (Config, error) {
	var c Config
	info, err := os.Lstat(path)
	if err != nil || !info.Mode().IsRegular() || info.Mode().Perm()&0077 != 0 || info.Size() > 16384 {
		return c, errors.New("configuration must be a private, regular file")
	}
	data, err := os.ReadFile(path)
	if err != nil || json.Unmarshal(data, &c) != nil {
		return c, errors.New("cannot read relay configuration")
	}
	return c, c.check()
}

func (c Config) Save(path string, create bool) error {
	if err := c.check(); err != nil {
		return err
	}
	dir := filepath.Dir(path)
	if err := os.MkdirAll(dir, 0700); err != nil {
		return err
	}
	temp, err := os.CreateTemp(dir, ".relay-")
	if err != nil {
		return err
	}
	defer os.Remove(temp.Name())
	defer temp.Close()
	if !create {
		// Keep the installation's account ownership when an administrator updates the limit.
		if err := preserveOwner(path, temp); err != nil {
			return err
		}
	}
	if err := json.NewEncoder(temp).Encode(c); err != nil {
		return err
	}
	if err := temp.Sync(); err != nil {
		return err
	}
	if err := temp.Close(); err != nil {
		return err
	}
	if create {
		return os.Link(temp.Name(), path)
	}
	return os.Rename(temp.Name(), path)
}

func (c Config) AddressOn(port int) string {
	return (&net.TCPAddr{IP: net.ParseIP(c.BindIP()), Port: port}).String()
}

func preserveOwner(path string, file *os.File) error {
	if os.Geteuid() != 0 {
		return nil
	}
	info, err := os.Stat(path)
	if err != nil {
		return err
	}
	st := info.Sys().(*syscall.Stat_t)
	return file.Chown(int(st.Uid), int(st.Gid))
}
