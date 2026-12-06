// PIA WireGuard adapter. Private Internet Access publishes no static
// WireGuard configs; a client registers a fresh public key with the chosen
// region's WireGuard server for each session, as documented in
// github.com/pia-foss/manual-connections (get_token.sh, get_region.sh and
// connect_to_wireguard_with_token.sh):
//
//  1. fetch the public server list and pick the region's first WireGuard server;
//  2. exchange the username and password for a token;
//  3. generate an X25519 key pair locally;
//  4. call https://<server cn>:1337/addKey on the server's IP, verifying its
//     certificate against PIA's CA (ca.rsa.4096.crt) and common name;
//  5. build a wg-quick config from the reply.
//
// Credentials, the token and the private key exist only in memory. Errors
// never include URLs, request bodies or response bodies, because the token
// travels in the addKey query string.
package main

import (
	"bytes"
	"context"
	"crypto/ecdh"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	_ "embed"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"mime/multipart"
	"net"
	"net/http"
	"net/netip"
	"net/url"
	"regexp"
	"strconv"
	"strings"
	"time"
)

//go:embed ca.rsa.4096.crt
var piaCAPEM []byte

const (
	defaultServerList = "https://serverlist.piaservers.net/vpninfo/servers/v6"
	defaultTokenURL   = "https://www.privateinternetaccess.com/api/client/v2/token"
	addKeyPort        = "1337"
	maxResponse       = 4 << 20
)

type server struct {
	IP string `json:"ip"`
	CN string `json:"cn"`
}

type region struct {
	ID          string `json:"id"`
	Name        string `json:"name"`
	Country     string `json:"country"`
	PortForward bool   `json:"port_forward"`
	Geo         bool   `json:"geo"`
	Offline     bool   `json:"offline"`
	Servers     struct {
		WG []server `json:"wg"`
	} `json:"servers"`
}

type addKeyResponse struct {
	Status     string   `json:"status"`
	ServerKey  string   `json:"server_key"`
	ServerPort int      `json:"server_port"`
	PeerIP     string   `json:"peer_ip"`
	DNSServers []string `json:"dns_servers"`
}

type client struct {
	http       *http.Client // server list and token (system roots)
	serverList string
	tokenURL   string
	roots      *x509.CertPool // PIA's CA, for addKey only
	// dial connects to a WireGuard server's API; tests replace it.
	dial func(ctx context.Context, network, address string) (net.Conn, error)
}

func newClient() (*client, error) {
	roots := x509.NewCertPool()
	if !roots.AppendCertsFromPEM(piaCAPEM) {
		return nil, errors.New("embedded PIA CA is invalid")
	}
	d := &net.Dialer{Timeout: 10 * time.Second}
	return &client{
		http: &http.Client{Timeout: 20 * time.Second, Transport: &http.Transport{Proxy: nil,
			TLSHandshakeTimeout: 10 * time.Second, ResponseHeaderTimeout: 15 * time.Second},
			CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }},
		serverList: defaultServerList,
		tokenURL:   defaultTokenURL,
		roots:      roots,
		dial:       d.DialContext,
	}, nil
}

var regionID = regexp.MustCompile(`^[a-z0-9_-]{1,64}$`)

// parseServerList reads the JSON on the first line of PIA's server list
// (later lines carry a signature) and keeps regions usable for WireGuard.
func parseServerList(data []byte) ([]region, error) {
	first, _, _ := bytes.Cut(data, []byte("\n"))
	var list struct {
		Regions []region `json:"regions"`
	}
	if err := json.Unmarshal(first, &list); err != nil {
		return nil, errors.New("server list is not valid JSON")
	}
	var out []region
	for _, r := range list.Regions {
		if r.Offline || !regionID.MatchString(r.ID) {
			continue
		}
		var usable []server
		for _, s := range r.Servers.WG {
			if addr, err := netip.ParseAddr(s.IP); err == nil && addr.Is4() && addr.IsGlobalUnicast() &&
				!addr.IsPrivate() && s.CN != "" && len(s.CN) < 128 {
				usable = append(usable, s)
			}
		}
		if len(usable) > 0 {
			r.Servers.WG = usable
			out = append(out, r)
		}
	}
	if len(out) == 0 {
		return nil, errors.New("server list has no WireGuard regions")
	}
	return out, nil
}

func (c *client) get(ctx context.Context, target string) ([]byte, error) {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, target, nil)
	if err != nil {
		return nil, errors.New("invalid request")
	}
	resp, err := c.http.Do(req)
	if err != nil {
		return nil, errors.New("request failed")
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("unexpected status %d", resp.StatusCode)
	}
	return io.ReadAll(io.LimitReader(resp.Body, maxResponse))
}

func (c *client) regions(ctx context.Context) ([]region, error) {
	data, err := c.get(ctx, c.serverList)
	if err != nil {
		return nil, fmt.Errorf("server list: %v", err)
	}
	return parseServerList(data)
}

// token exchanges credentials for a PIA token (multipart form, as get_token.sh does).
func (c *client) token(ctx context.Context, user, pass string) (string, error) {
	if user == "" || pass == "" {
		return "", errors.New("PIA credentials are missing")
	}
	var body bytes.Buffer
	form := multipart.NewWriter(&body)
	_ = form.WriteField("username", user)
	_ = form.WriteField("password", pass)
	_ = form.Close()
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, c.tokenURL, &body)
	if err != nil {
		return "", errors.New("token: invalid request")
	}
	req.Header.Set("Content-Type", form.FormDataContentType())
	resp, err := c.http.Do(req)
	if err != nil {
		return "", errors.New("token: request failed")
	}
	defer resp.Body.Close()
	if resp.StatusCode == http.StatusUnauthorized || resp.StatusCode == http.StatusForbidden {
		return "", errors.New("token: PIA rejected the credentials")
	}
	if resp.StatusCode != http.StatusOK {
		return "", fmt.Errorf("token: unexpected status %d", resp.StatusCode)
	}
	var reply struct {
		Token string `json:"token"`
	}
	if err := json.NewDecoder(io.LimitReader(resp.Body, 64<<10)).Decode(&reply); err != nil || reply.Token == "" ||
		len(reply.Token) > 4096 {
		return "", errors.New("token: PIA returned no token")
	}
	return reply.Token, nil
}

// generateKey returns a WireGuard (X25519) key pair, base64 encoded.
func generateKey() (private, public string, err error) {
	key, err := ecdh.X25519().GenerateKey(rand.Reader)
	if err != nil {
		return "", "", errors.New("key generation failed")
	}
	return base64.StdEncoding.EncodeToString(key.Bytes()),
		base64.StdEncoding.EncodeToString(key.PublicKey().Bytes()), nil
}

// verifyPIA checks the chain against PIA's CA and that the leaf names the
// expected server. PIA's server certificates carry the name only in the
// common name, which Go's hostname verification no longer accepts.
func verifyPIA(roots *x509.CertPool, cn string) func(tls.ConnectionState) error {
	return func(cs tls.ConnectionState) error {
		if len(cs.PeerCertificates) == 0 {
			return errors.New("no server certificate")
		}
		leaf := cs.PeerCertificates[0]
		intermediates := x509.NewCertPool()
		for _, cert := range cs.PeerCertificates[1:] {
			intermediates.AddCert(cert)
		}
		if _, err := leaf.Verify(x509.VerifyOptions{Roots: roots, Intermediates: intermediates,
			KeyUsages: []x509.ExtKeyUsage{x509.ExtKeyUsageAny}}); err != nil {
			return errors.New("server certificate is not signed by PIA")
		}
		if leaf.Subject.CommonName != cn && leaf.VerifyHostname(cn) != nil {
			return errors.New("server certificate names a different server")
		}
		return nil
	}
}

// addKey registers pub with the server, connecting to its listed IP and
// verifying it as its listed common name (curl --connect-to in PIA's script).
func (c *client) addKey(ctx context.Context, srv server, token, pub string) (*addKeyResponse, error) {
	target := net.JoinHostPort(srv.IP, addKeyPort)
	transport := &http.Transport{
		Proxy: nil,
		DialContext: func(ctx context.Context, network, _ string) (net.Conn, error) {
			return c.dial(ctx, network, target)
		},
		TLSClientConfig: &tls.Config{ServerName: srv.CN, MinVersion: tls.VersionTLS12,
			// Verification is done in full by VerifyConnection (CA chain and common name).
			InsecureSkipVerify: true, VerifyConnection: verifyPIA(c.roots, srv.CN)},
		TLSHandshakeTimeout: 10 * time.Second, ResponseHeaderTimeout: 15 * time.Second,
	}
	defer transport.CloseIdleConnections()
	query := url.Values{"pt": {token}, "pubkey": {pub}}
	u := url.URL{Scheme: "https", Host: net.JoinHostPort(srv.CN, addKeyPort), Path: "/addKey", RawQuery: query.Encode()}
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, u.String(), nil)
	if err != nil {
		return nil, errors.New("addKey: invalid request")
	}
	resp, err := (&http.Client{Transport: transport, Timeout: 20 * time.Second,
		CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}).Do(req)
	if err != nil {
		return nil, errors.New("addKey: request to the WireGuard server failed")
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("addKey: unexpected status %d", resp.StatusCode)
	}
	var reply addKeyResponse
	if err := json.NewDecoder(io.LimitReader(resp.Body, 64<<10)).Decode(&reply); err != nil {
		return nil, errors.New("addKey: invalid reply")
	}
	if reply.Status != "OK" {
		return nil, errors.New("addKey: server did not return OK")
	}
	return &reply, nil
}

func validKey(key string) bool {
	raw, err := base64.StdEncoding.DecodeString(key)
	return err == nil && len(raw) == 32
}

// buildConfig renders the wg-quick config. DNS is mandatory: without it
// names would be resolved outside the tunnel.
func buildConfig(private string, srv server, reply *addKeyResponse) (string, error) {
	if !validKey(private) || !validKey(reply.ServerKey) {
		return "", errors.New("addKey: invalid key in reply")
	}
	if reply.ServerPort <= 0 || reply.ServerPort > 65535 {
		return "", errors.New("addKey: invalid server port")
	}
	peer, err := netip.ParseAddr(strings.TrimSuffix(reply.PeerIP, "/32"))
	if err != nil || !peer.Is4() {
		return "", errors.New("addKey: invalid peer address")
	}
	var dns []string
	for _, s := range reply.DNSServers {
		if addr, err := netip.ParseAddr(s); err == nil && addr.Is4() {
			dns = append(dns, addr.String())
		}
	}
	if len(dns) == 0 {
		return "", errors.New("addKey: no DNS server in reply")
	}
	endpoint := net.JoinHostPort(srv.IP, strconv.Itoa(reply.ServerPort))
	return fmt.Sprintf(`[Interface]
Address = %s/32
PrivateKey = %s
DNS = %s

[Peer]
PublicKey = %s
AllowedIPs = 0.0.0.0/0
Endpoint = %s
PersistentKeepalive = 25
`, peer, private, strings.Join(dns, ", "), reply.ServerKey, endpoint), nil
}

// configure performs the whole handshake for one region and returns a
// wg-quick config for this session.
func (c *client) configure(ctx context.Context, id, user, pass string) (string, error) {
	if !regionID.MatchString(id) {
		return "", errors.New("invalid region id")
	}
	regions, err := c.regions(ctx)
	if err != nil {
		return "", err
	}
	var chosen *region
	for i := range regions {
		if regions[i].ID == id {
			chosen = &regions[i]
		}
	}
	if chosen == nil {
		return "", errors.New("region not found or offline")
	}
	token, err := c.token(ctx, user, pass)
	if err != nil {
		return "", err
	}
	private, public, err := generateKey()
	if err != nil {
		return "", err
	}
	var last error
	for _, srv := range chosen.Servers.WG {
		reply, err := c.addKey(ctx, srv, token, public)
		if err != nil {
			last = err
			continue
		}
		return buildConfig(private, srv, reply)
	}
	return "", last
}
