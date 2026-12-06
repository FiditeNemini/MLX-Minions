package main

import (
	"encoding/base64"
	"errors"
	"fmt"
	"net"
	"net/netip"
	"regexp"
	"strconv"
	"strings"
)

// wgConfig is a validated wg-quick config. Every value is re-rendered from
// typed data, so nothing from the input reaches wireproxy verbatim.
type wgConfig struct {
	privateKey string
	addresses  []netip.Prefix
	dns        []netip.Addr
	mtu        int
	peers      []wgPeer
}

type wgPeer struct {
	publicKey    string
	presharedKey string
	endpoint     string // host:port
	allowedIPs   []netip.Prefix
	keepalive    int
}

// wg-quick keys that only configure the host interface; wireproxy has no
// interface, so they are dropped (PostUp and friends would be shell commands).
var hostOnlyKeys = map[string]bool{
	"postup": true, "postdown": true, "preup": true, "predown": true,
	"table": true, "saveconfig": true, "fwmark": true, "listenport": true,
}

var endpointHost = regexp.MustCompile(`^[A-Za-z0-9]([A-Za-z0-9.-]{0,251}[A-Za-z0-9])?$`)

func parseKey(value string) (string, error) {
	raw, err := base64.StdEncoding.DecodeString(value)
	if err != nil || len(raw) != 32 {
		return "", errors.New("invalid key")
	}
	return base64.StdEncoding.EncodeToString(raw), nil
}

func splitList(value string) []string {
	var out []string
	for _, item := range strings.Split(value, ",") {
		if item = strings.TrimSpace(item); item != "" {
			out = append(out, item)
		}
	}
	return out
}

func parsePrefixes(value string, allowBareAddress bool) ([]netip.Prefix, error) {
	var out []netip.Prefix
	for _, item := range splitList(value) {
		if p, err := netip.ParsePrefix(item); err == nil {
			out = append(out, p)
			continue
		}
		if a, err := netip.ParseAddr(item); err == nil && allowBareAddress {
			out = append(out, netip.PrefixFrom(a, a.BitLen()))
			continue
		}
		return nil, fmt.Errorf("invalid address %q", item)
	}
	return out, nil
}

func parseEndpoint(value string) (string, error) {
	host, port, err := net.SplitHostPort(value)
	if err != nil {
		return "", errors.New("invalid Endpoint")
	}
	n, err := strconv.Atoi(port)
	if err != nil || n <= 0 || n > 65535 {
		return "", errors.New("invalid Endpoint port")
	}
	if addr, err := netip.ParseAddr(host); err == nil {
		return net.JoinHostPort(addr.String(), port), nil
	}
	if !endpointHost.MatchString(host) {
		return "", errors.New("invalid Endpoint host")
	}
	return net.JoinHostPort(strings.ToLower(host), port), nil
}

// parseWGQuick validates a standard wg-quick config (as issued by Mullvad,
// Proton, IVPN, AirVPN, or minions-pia-wg). DNS is mandatory: without it
// wireproxy would resolve names with the container's resolver, outside the
// tunnel. Error messages never echo key material.
func parseWGQuick(text string) (*wgConfig, error) {
	if len(text) > 64<<10 {
		return nil, errors.New("config too large")
	}
	cfg := &wgConfig{}
	section := ""
	interfaces := 0
	var peer *wgPeer
	seen := map[string]bool{}
	for n, line := range strings.Split(strings.ReplaceAll(text, "\r\n", "\n"), "\n") {
		if i := strings.IndexByte(line, '#'); i >= 0 {
			line = line[:i]
		}
		line = strings.TrimSpace(line)
		if line == "" || strings.HasPrefix(line, ";") {
			continue
		}
		if strings.HasPrefix(line, "[") && strings.HasSuffix(line, "]") {
			section = strings.ToLower(strings.TrimSpace(line[1 : len(line)-1]))
			seen = map[string]bool{}
			switch section {
			case "interface":
				interfaces++
			case "peer":
				cfg.peers = append(cfg.peers, wgPeer{})
				peer = &cfg.peers[len(cfg.peers)-1]
			default:
				return nil, fmt.Errorf("line %d: unsupported section", n+1)
			}
			continue
		}
		name, value, ok := strings.Cut(line, "=")
		if !ok {
			return nil, fmt.Errorf("line %d: expected key = value", n+1)
		}
		key := strings.ToLower(strings.TrimSpace(name))
		value = strings.TrimSpace(value)
		if hostOnlyKeys[key] && section == "interface" {
			continue
		}
		if seen[key] && key != "address" && key != "dns" && key != "allowedips" {
			return nil, fmt.Errorf("line %d: duplicate %s", n+1, strings.TrimSpace(name))
		}
		seen[key] = true
		var err error
		switch section + "." + key {
		case "interface.privatekey":
			cfg.privateKey, err = parseKey(value)
		case "interface.address":
			var p []netip.Prefix
			p, err = parsePrefixes(value, true)
			cfg.addresses = append(cfg.addresses, p...)
		case "interface.dns":
			// wg-quick also allows search domains here; only addresses are kept.
			for _, item := range splitList(value) {
				if a, perr := netip.ParseAddr(item); perr == nil {
					cfg.dns = append(cfg.dns, a)
				}
			}
		case "interface.mtu":
			cfg.mtu, err = strconv.Atoi(value)
			if err == nil && (cfg.mtu < 576 || cfg.mtu > 9000) {
				err = errors.New("out of range")
			}
		case "peer.publickey":
			peer.publicKey, err = parseKey(value)
		case "peer.presharedkey":
			peer.presharedKey, err = parseKey(value)
		case "peer.endpoint":
			peer.endpoint, err = parseEndpoint(value)
		case "peer.allowedips":
			var p []netip.Prefix
			p, err = parsePrefixes(value, false)
			peer.allowedIPs = append(peer.allowedIPs, p...)
		case "peer.persistentkeepalive":
			if strings.EqualFold(value, "off") {
				peer.keepalive = 0
			} else {
				peer.keepalive, err = strconv.Atoi(value)
				if err == nil && (peer.keepalive < 0 || peer.keepalive > 65535) {
					err = errors.New("out of range")
				}
			}
		default:
			if section == "" {
				return nil, fmt.Errorf("line %d: key outside a section", n+1)
			}
			return nil, fmt.Errorf("line %d: unsupported key %s", n+1, strings.TrimSpace(name))
		}
		if err != nil {
			return nil, fmt.Errorf("line %d: invalid %s", n+1, strings.TrimSpace(name))
		}
	}
	switch {
	case interfaces != 1:
		return nil, errors.New("exactly one [Interface] is required")
	case cfg.privateKey == "":
		return nil, errors.New("[Interface] needs PrivateKey")
	case len(cfg.addresses) == 0:
		return nil, errors.New("[Interface] needs Address")
	case len(cfg.dns) == 0:
		return nil, errors.New("[Interface] needs a DNS server address (names must resolve inside the tunnel)")
	case len(cfg.peers) == 0:
		return nil, errors.New("at least one [Peer] is required")
	}
	for i, p := range cfg.peers {
		if p.publicKey == "" || p.endpoint == "" || len(p.allowedIPs) == 0 {
			return nil, fmt.Errorf("peer %d needs PublicKey, Endpoint and AllowedIPs", i+1)
		}
	}
	return cfg, nil
}

func joinPrefixes(ps []netip.Prefix) string {
	parts := make([]string, len(ps))
	for i, p := range ps {
		parts[i] = p.String()
	}
	return strings.Join(parts, ", ")
}

// renderWireproxy writes wireproxy's config: the tunnel plus one SOCKS5
// listener. Without TunnelDomains every connection and every lookup goes
// through the tunnel; there is no direct route to fall back to.
func renderWireproxy(cfg *wgConfig, socksBind string) string {
	var b strings.Builder
	b.WriteString("[Interface]\n")
	fmt.Fprintf(&b, "PrivateKey = %s\n", cfg.privateKey)
	fmt.Fprintf(&b, "Address = %s\n", joinPrefixes(cfg.addresses))
	dns := make([]string, len(cfg.dns))
	for i, a := range cfg.dns {
		dns[i] = a.String()
	}
	fmt.Fprintf(&b, "DNS = %s\n", strings.Join(dns, ", "))
	if cfg.mtu > 0 {
		fmt.Fprintf(&b, "MTU = %d\n", cfg.mtu)
	}
	for _, p := range cfg.peers {
		b.WriteString("\n[Peer]\n")
		fmt.Fprintf(&b, "PublicKey = %s\n", p.publicKey)
		if p.presharedKey != "" {
			fmt.Fprintf(&b, "PresharedKey = %s\n", p.presharedKey)
		}
		fmt.Fprintf(&b, "Endpoint = %s\n", p.endpoint)
		fmt.Fprintf(&b, "AllowedIPs = %s\n", joinPrefixes(p.allowedIPs))
		if p.keepalive > 0 {
			fmt.Fprintf(&b, "PersistentKeepalive = %d\n", p.keepalive)
		}
	}
	fmt.Fprintf(&b, "\n[Socks5]\nBindAddress = %s\n", socksBind)
	return b.String()
}
