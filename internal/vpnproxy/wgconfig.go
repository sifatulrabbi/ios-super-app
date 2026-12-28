package vpnproxy

import (
	"bufio"
	"encoding/base64"
	"encoding/hex"
	"errors"
	"fmt"
	"net"
	"net/netip"
	"strconv"
	"strings"
)

const defaultMTU = 1420

// WireGuardConfig is the part of a provider's WireGuard file the tunnel uses. Keys are hex, as wireguard-go wants them.
type WireGuardConfig struct {
	privateKey   string
	addresses    []netip.Addr
	dns          []netip.Addr
	mtu          int
	publicKey    string
	presharedKey string
	// Endpoint is host:port; the host may be a name, looked up outside the tunnel since there is none yet.
	Endpoint string
}

// ParseWireGuardConfig reads a standard one-peer file that routes all IPv4. Errors name the setting, never its value,
// since a value may be a private key. A line with no known setting gets only its number: a misplaced key looks like a name.
func ParseWireGuardConfig(text string) (WireGuardConfig, error) {
	c := WireGuardConfig{mtu: defaultMTU}
	section, peers, routesAll := "", 0, false
	scanner := bufio.NewScanner(strings.NewReader(text))
	for number := 1; scanner.Scan(); number++ {
		line, _, _ := strings.Cut(scanner.Text(), "#")
		line = strings.TrimSpace(line)
		if line == "" {
			continue
		}
		if strings.HasPrefix(line, "[") {
			section = strings.ToLower(line)
			if section == "[peer]" {
				peers++
			}
			continue
		}
		name, value, ok := strings.Cut(line, "=")
		if !ok {
			return WireGuardConfig{}, errors.New("WireGuard config has a line that is not a setting")
		}
		name, value = strings.ToLower(strings.TrimSpace(name)), strings.TrimSpace(value)
		var err error
		switch section + name {
		case "[interface]privatekey":
			c.privateKey, err = hexKey(value)
		case "[interface]address":
			c.addresses, err = appendIPv4(c.addresses, value)
		case "[interface]dns":
			c.dns, err = appendIPv4(c.dns, value)
		case "[interface]mtu":
			c.mtu, err = strconv.Atoi(value)
			if err == nil && (c.mtu < 576 || c.mtu > 65535) {
				err = errors.New("out of range")
			}
		case "[peer]publickey":
			c.publicKey, err = hexKey(value)
		case "[peer]presharedkey":
			c.presharedKey, err = hexKey(value)
		case "[peer]endpoint":
			c.Endpoint = value
			_, _, err = net.SplitHostPort(value)
		case "[peer]allowedips":
			for _, prefix := range strings.Split(value, ",") {
				routesAll = routesAll || strings.TrimSpace(prefix) == "0.0.0.0/0"
			}
		case "[peer]persistentkeepalive", "[interface]listenport":
			// The tunnel sets its own keepalive, and needs no fixed port.
		default:
			return WireGuardConfig{}, fmt.Errorf("WireGuard config: line %d is not a supported setting", number)
		}
		if err != nil {
			// Not wrapped: strconv and netip quote their input.
			return WireGuardConfig{}, fmt.Errorf("WireGuard config: %s is invalid", name)
		}
	}
	switch {
	case peers != 1:
		return WireGuardConfig{}, errors.New("WireGuard config must have exactly one [Peer]")
	case c.privateKey == "" || c.publicKey == "" || c.Endpoint == "":
		return WireGuardConfig{}, errors.New("WireGuard config needs PrivateKey, PublicKey and Endpoint")
	case len(c.addresses) == 0 || len(c.dns) == 0:
		return WireGuardConfig{}, errors.New("WireGuard config needs an IPv4 Address and DNS")
	case !routesAll:
		return WireGuardConfig{}, errors.New("WireGuard config must route 0.0.0.0/0")
	}
	return c, nil
}

func hexKey(value string) (string, error) {
	key, err := base64.StdEncoding.DecodeString(value)
	if err != nil || len(key) != 32 {
		return "", errors.New("not a WireGuard key")
	}
	return hex.EncodeToString(key), nil
}

// appendIPv4 adds a list's IPv4 addresses, with or without a prefix length, and leaves IPv6 ones out.
func appendIPv4(to []netip.Addr, list string) ([]netip.Addr, error) {
	for _, item := range strings.Split(list, ",") {
		bare, _, _ := strings.Cut(strings.TrimSpace(item), "/")
		address, err := netip.ParseAddr(bare)
		if err != nil {
			return nil, err
		}
		if address.Is4() {
			to = append(to, address)
		}
	}
	return to, nil
}
