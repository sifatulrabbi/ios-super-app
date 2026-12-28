package vpnproxy

import (
	"context"
	"crypto/ecdh"
	"crypto/rand"
	"encoding/base64"
	"encoding/hex"
	"fmt"
	"io"
	"log/slog"
	"net"
	"net/http/httptest"
	"net/netip"
	"strings"
	"testing"
	"time"

	"github.com/sifatulrabbi/ios-super-app/internal/proxytoken"
	"golang.org/x/net/dns/dnsmessage"
	"golang.zx2c4.com/wireguard/conn"
	"golang.zx2c4.com/wireguard/device"
	"golang.zx2c4.com/wireguard/tun/netstack"
)

type keyPair struct{ private, public []byte }

func newKeyPair(t *testing.T) keyPair {
	t.Helper()
	k, err := ecdh.X25519().GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	return keyPair{k.Bytes(), k.PublicKey().Bytes()}
}

// provider is the far end of a real WireGuard tunnel over loopback: a DNS server that knows one name, and a "site" on a
// public address that exists only inside the tunnel.
func provider(t *testing.T) (config string, stop func()) {
	t.Helper()
	server, client := newKeyPair(t), newKeyPair(t)
	dns, site := netip.MustParseAddr("10.14.0.1"), netip.MustParseAddr("93.184.216.34")
	tun, stack, err := netstack.CreateNetTUN([]netip.Addr{dns, site}, nil, defaultMTU)
	if err != nil {
		t.Fatal(err)
	}
	dev := device.NewDevice(tun, conn.NewDefaultBind(), device.NewLogger(device.LogLevelSilent, ""))
	if err := dev.IpcSet(fmt.Sprintf("private_key=%s\npublic_key=%s\nallowed_ip=10.14.0.2/32\n", hex.EncodeToString(server.private), hex.EncodeToString(client.public))); err != nil {
		t.Fatal(err)
	}
	if err := dev.Up(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(dev.Close)
	state, _ := dev.IpcGet()
	port := ""
	for line := range strings.Lines(state) {
		if v, ok := strings.CutPrefix(strings.TrimSpace(line), "listen_port="); ok {
			port = v
		}
	}
	listener, err := stack.ListenTCPAddrPort(netip.AddrPortFrom(site, 443))
	if err != nil {
		t.Fatal(err)
	}
	go func() {
		for {
			c, err := listener.Accept()
			if err != nil {
				return
			}
			go func() { _, _ = io.WriteString(c, "from "+c.RemoteAddr().(*net.TCPAddr).IP.String()); _ = c.Close() }()
		}
	}()
	udp, err := stack.ListenUDPAddrPort(netip.AddrPortFrom(dns, 53))
	if err != nil {
		t.Fatal(err)
	}
	go func() {
		buf := make([]byte, 1500)
		for {
			n, from, err := udp.ReadFrom(buf)
			if err != nil {
				return
			}
			var m dnsmessage.Message
			if m.Unpack(buf[:n]) != nil || len(m.Questions) != 1 {
				continue
			}
			m.Response = true
			m.Additionals = nil
			if q := m.Questions[0]; q.Name.String() == "only-in-tunnel.example." {
				m.Answers = []dnsmessage.Resource{{Header: dnsmessage.ResourceHeader{Name: q.Name, Type: q.Type, Class: q.Class, TTL: 1}, Body: &dnsmessage.AResource{A: site.As4()}}}
			} else {
				m.RCode = dnsmessage.RCodeNameError
			}
			out, _ := m.Pack()
			_, _ = udp.WriteTo(out, from)
		}
	}()
	b64 := base64.StdEncoding.EncodeToString
	return fmt.Sprintf("[Interface]\nPrivateKey = %s\nAddress = 10.14.0.2/16, fd00::2/64\nDNS = 10.14.0.1\n\n[Peer]\nPublicKey = %s\nAllowedIPs = 0.0.0.0/0, ::/0\nEndpoint = 127.0.0.1:%s\n", b64(client.private), b64(server.public), port), dev.Close
}

func TestTheProxyBrowsesThroughARealWireGuardTunnel(t *testing.T) {
	text, stop := provider(t)
	config, err := ParseWireGuardConfig(text)
	if err != nil {
		t.Fatal(err)
	}
	quiet := slog.New(slog.DiscardHandler)
	tunnel, err := OpenWireGuard(context.Background(), config, quiet)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(tunnel.Close)
	p, err := New(Config{Key: testKey, Tunnel: tunnel, Clock: time.Now, Logger: quiet})
	if err != nil {
		t.Fatal(err)
	}
	for deadline := time.Now().Add(5 * time.Second); !p.Up(); time.Sleep(20 * time.Millisecond) {
		if time.Now().After(deadline) {
			t.Fatal("no handshake")
		}
	}
	server := httptest.NewServer(p)
	defer server.Close()
	addr, token := server.Listener.Addr().String(), proxytoken.Issue(testKey, time.Now().Add(time.Hour))

	_, br, resp := connect(t, addr, "only-in-tunnel.example:443", token)
	if resp.StatusCode != 200 {
		t.Fatalf("status %d", resp.StatusCode)
	}
	if got, err := io.ReadAll(br); err != nil || string(got) != "from 10.14.0.2" {
		t.Fatalf("got %q, %v", got, err)
	}

	// The far end goes away. The handshake is still fresh, so the dial itself has to fail: there is no other way out.
	stop()
	ctx, cancel := context.WithTimeout(context.Background(), time.Second)
	defer cancel()
	if c, err := tunnel.DialTCP(ctx, netip.MustParseAddrPort("93.184.216.34:443")); err == nil {
		_ = c.Close()
		t.Fatal("reached the site with the tunnel gone")
	}
}

func TestWireGuardConfigProblemsNameTheSettingAndNeverTheValue(t *testing.T) {
	key := base64.StdEncoding.EncodeToString(testKey)
	good := "[Interface]\nPrivateKey = " + key + "\nAddress = 10.14.0.2/16\nDNS = 162.252.172.57, 149.154.159.92\n[Peer]\nPublicKey = " + key + "\nAllowedIPs = 0.0.0.0/0\nEndpoint = us-nyc.example.com:51820\nPersistentKeepalive = 25\n"
	c, err := ParseWireGuardConfig(good)
	if err != nil || c.Endpoint != "us-nyc.example.com:51820" || len(c.dns) != 2 || c.mtu != defaultMTU {
		t.Fatalf("%+v, %v", c, err)
	}
	for name, change := range map[string][2]string{
		"bad key":      {"PrivateKey = " + key, "PrivateKey = c2VjcmV0"},
		"no dns":       {"DNS = 162.252.172.57, 149.154.159.92\n", ""},
		"bad address":  {"10.14.0.2/16", "secret-value"},
		"split tunnel": {"0.0.0.0/0", "10.0.0.0/8"},
		"hook":         {"[Peer]", "PostUp = secret-value\n[Peer]"},
		"no peer":      {"[Peer]\n", ""},
		"two peers":    {"[Peer]", "[Peer]\n[Peer]"},
		"no port":      {":51820", ""},
	} {
		t.Run(name, func(t *testing.T) {
			_, err := ParseWireGuardConfig(strings.Replace(good, change[0], change[1], 1))
			if err == nil {
				t.Fatal("accepted")
			}
			if strings.Contains(err.Error(), "secret") || strings.Contains(err.Error(), "c2Vj") || strings.Contains(err.Error(), key) {
				t.Fatalf("the error quotes a value: %v", err)
			}
		})
	}
}
