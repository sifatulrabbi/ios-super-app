package vpnproxy

import (
	"context"
	"fmt"
	"log/slog"
	"net"
	"net/netip"
	"strconv"
	"strings"
	"time"

	"golang.zx2c4.com/wireguard/conn"
	"golang.zx2c4.com/wireguard/device"
	"golang.zx2c4.com/wireguard/tun/netstack"
)

// keepaliveSeconds keeps the tunnel shaking hands while nobody browses, which is what LastHandshake reads.
const keepaliveSeconds = 25

// WireGuard is a Tunnel in this process: its own network stack over WireGuard, with no system interface, route or
// privilege. The host's network carries only the encrypted packets to the endpoint.
type WireGuard struct {
	device *device.Device
	net    *netstack.Net
	config WireGuardConfig
}

// OpenWireGuard starts the tunnel. It returns before the first handshake; LastHandshake says when that happened.
func OpenWireGuard(ctx context.Context, c WireGuardConfig, logger *slog.Logger) (*WireGuard, error) {
	endpoint, err := resolveEndpoint(ctx, c.Endpoint)
	if err != nil {
		return nil, err
	}
	tun, stack, err := netstack.CreateNetTUN(c.addresses, c.dns, c.mtu)
	if err != nil {
		return nil, fmt.Errorf("create the tunnel's network: %w", err)
	}
	dev := device.NewDevice(tun, conn.NewDefaultBind(), &device.Logger{
		Verbosef: device.DiscardLogf,
		Errorf:   func(format string, args ...any) { logger.Error("wireguard: " + fmt.Sprintf(format, args...)) },
	})
	settings := "private_key=" + c.privateKey + "\npublic_key=" + c.publicKey + "\nendpoint=" + endpoint.String() +
		"\nallowed_ip=0.0.0.0/0\npersistent_keepalive_interval=" + strconv.Itoa(keepaliveSeconds) + "\n"
	if c.presharedKey != "" {
		settings += "preshared_key=" + c.presharedKey + "\n"
	}
	if err := dev.IpcSet(settings); err != nil {
		dev.Close()
		return nil, fmt.Errorf("configure WireGuard: %w", err)
	}
	if err := dev.Up(); err != nil {
		dev.Close()
		return nil, fmt.Errorf("start WireGuard: %w", err)
	}
	return &WireGuard{device: dev, net: stack, config: c}, nil
}

func (w *WireGuard) Close() { w.device.Close() }

// FindEndpoint looks the endpoint's name up again and moves the tunnel to the answer. The provider can move a server, and
// WireGuard itself never asks again, so whoever sees the tunnel down calls this.
func (w *WireGuard) FindEndpoint(ctx context.Context) error {
	endpoint, err := resolveEndpoint(ctx, w.config.Endpoint)
	if err != nil {
		return err
	}
	return w.device.IpcSet("public_key=" + w.config.publicKey + "\nupdate_only=true\nendpoint=" + endpoint.String() + "\n")
}

func (w *WireGuard) LookupHost(ctx context.Context, host string) ([]netip.Addr, error) {
	found, err := w.net.LookupContextHost(ctx, host)
	if err != nil {
		return nil, err
	}
	addresses := make([]netip.Addr, 0, len(found))
	for _, text := range found {
		address, err := netip.ParseAddr(text)
		if err != nil {
			return nil, err
		}
		addresses = append(addresses, address)
	}
	return addresses, nil
}

func (w *WireGuard) DialTCP(ctx context.Context, address netip.AddrPort) (net.Conn, error) {
	c, err := w.net.DialContextTCPAddrPort(ctx, address)
	if err != nil {
		return nil, err // never a typed nil in the interface
	}
	return c, nil
}

func (w *WireGuard) LastHandshake() (time.Time, error) {
	state, err := w.device.IpcGet()
	if err != nil {
		return time.Time{}, err
	}
	for line := range strings.Lines(state) {
		if value, ok := strings.CutPrefix(strings.TrimSpace(line), "last_handshake_time_sec="); ok {
			seconds, err := strconv.ParseInt(value, 10, 64)
			if err != nil || seconds == 0 {
				return time.Time{}, err
			}
			return time.Unix(seconds, 0), nil
		}
	}
	return time.Time{}, nil
}

func resolveEndpoint(ctx context.Context, endpoint string) (netip.AddrPort, error) {
	host, rawPort, err := net.SplitHostPort(endpoint)
	if err != nil {
		return netip.AddrPort{}, err
	}
	port, err := strconv.ParseUint(rawPort, 10, 16)
	if err != nil {
		return netip.AddrPort{}, err
	}
	found, err := net.DefaultResolver.LookupNetIP(ctx, "ip4", host)
	if err != nil {
		return netip.AddrPort{}, fmt.Errorf("look up the WireGuard endpoint: %w", err)
	}
	return netip.AddrPortFrom(found[0].Unmap(), uint16(port)), nil
}
