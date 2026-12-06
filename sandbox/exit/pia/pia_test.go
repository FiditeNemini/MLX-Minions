package main

import (
	"bytes"
	"context"
	"crypto/ecdh"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/base64"
	"encoding/hex"
	"encoding/pem"
	"math/big"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"strings"
	"sync"
	"testing"
	"time"
)

// All tests use local fixtures; nothing contacts PIA.

const fixtureUser, fixturePass = "p0000000", "fixture-password-not-real"

func fixture(t *testing.T, name string) []byte {
	data, err := os.ReadFile("testdata/" + name)
	if err != nil {
		t.Fatal(err)
	}
	return data
}

func TestEmbeddedCAIsPIAs(t *testing.T) {
	block, _ := pem.Decode(piaCAPEM)
	if block == nil {
		t.Fatal("no PEM block")
	}
	sum := sha256.Sum256(block.Bytes)
	// Fingerprint of pia-foss/manual-connections ca.rsa.4096.crt.
	if hex.EncodeToString(sum[:]) != "1fd25658456eab3041fba77ccd398ab8124edcc1b8b2fc1d55fdf6b1bbfc9d70" {
		t.Fatalf("unexpected CA fingerprint %x", sum)
	}
	if _, err := newClient(); err != nil {
		t.Fatal(err)
	}
}

func TestParseServerList(t *testing.T) {
	regions, err := parseServerList(fixture(t, "serverlist.txt"))
	if err != nil {
		t.Fatal(err)
	}
	var ids []string
	for _, r := range regions {
		ids = append(ids, r.ID)
	}
	// Offline, private-address, malformed-id and non-WireGuard regions are dropped.
	if strings.Join(ids, ",") != "uk_london,se_stockholm" || len(regions[0].Servers.WG) != 2 {
		t.Fatalf("regions %v", regions)
	}
	if _, err := parseServerList([]byte("not json\n{}")); err == nil {
		t.Fatal("invalid list accepted")
	}
	if _, err := parseServerList([]byte(`{"regions":[]}`)); err == nil {
		t.Fatal("empty list accepted")
	}
}

// testCA issues a CA and a CN-only server certificate, as PIA's servers use.
func testCA(t *testing.T, cn string) (*x509.CertPool, tls.Certificate) {
	caKey, _ := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	caTemplate := &x509.Certificate{SerialNumber: big.NewInt(1), Subject: pkix.Name{CommonName: "Test PIA CA"},
		NotBefore: time.Now().Add(-time.Hour), NotAfter: time.Now().Add(time.Hour), IsCA: true,
		BasicConstraintsValid: true, KeyUsage: x509.KeyUsageCertSign}
	caDER, err := x509.CreateCertificate(rand.Reader, caTemplate, caTemplate, &caKey.PublicKey, caKey)
	if err != nil {
		t.Fatal(err)
	}
	ca, _ := x509.ParseCertificate(caDER)
	leafKey, _ := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	leafTemplate := &x509.Certificate{SerialNumber: big.NewInt(2), Subject: pkix.Name{CommonName: cn},
		NotBefore: time.Now().Add(-time.Hour), NotAfter: time.Now().Add(time.Hour),
		KeyUsage: x509.KeyUsageDigitalSignature}
	leafDER, err := x509.CreateCertificate(rand.Reader, leafTemplate, ca, &leafKey.PublicKey, caKey)
	if err != nil {
		t.Fatal(err)
	}
	pool := x509.NewCertPool()
	pool.AddCert(ca)
	return pool, tls.Certificate{Certificate: [][]byte{leafDER}, PrivateKey: leafKey}
}

type fakePIA struct {
	list, tokenAPI, wg *httptest.Server
	mu                 sync.Mutex
	gotUser, gotPass   string
	gotToken, gotPub   string
	addKeyCalls        int
	wgHandler          http.HandlerFunc
}

// newFakePIA serves the fixtures. wgCN is the name in the WireGuard server's certificate.
func newFakePIA(t *testing.T, wgCN string) (*fakePIA, *client) {
	f := &fakePIA{}
	list := fixture(t, "serverlist.txt")
	f.list = httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) { w.Write(list) }))
	f.tokenAPI = httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPost || r.ParseMultipartForm(1<<16) != nil {
			http.Error(w, "bad", http.StatusBadRequest)
			return
		}
		f.mu.Lock()
		f.gotUser, f.gotPass = r.FormValue("username"), r.FormValue("password")
		f.mu.Unlock()
		if r.FormValue("username") != fixtureUser || r.FormValue("password") != fixturePass {
			http.Error(w, `{"message":"unauthorized"}`, http.StatusUnauthorized)
			return
		}
		w.Write(fixture(t, "token_ok.json"))
	}))
	roots, cert := testCA(t, wgCN)
	reply := fixture(t, "addkey_ok.json")
	f.wgHandler = func(w http.ResponseWriter, r *http.Request) {
		f.mu.Lock()
		f.addKeyCalls++
		f.gotToken, f.gotPub = r.URL.Query().Get("pt"), r.URL.Query().Get("pubkey")
		f.mu.Unlock()
		if r.URL.Path != "/addKey" || r.Host != "london401:1337" {
			http.Error(w, "bad", http.StatusBadRequest)
			return
		}
		w.Write(reply)
	}
	f.wg = httptest.NewUnstartedServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { f.wgHandler(w, r) }))
	f.wg.TLS = &tls.Config{Certificates: []tls.Certificate{cert}}
	f.wg.StartTLS()
	t.Cleanup(func() { f.list.Close(); f.tokenAPI.Close(); f.wg.Close() })
	c, err := newClient()
	if err != nil {
		t.Fatal(err)
	}
	c.serverList, c.tokenURL, c.roots = f.list.URL, f.tokenAPI.URL, roots
	var dialled []string
	d := &net.Dialer{}
	c.dial = func(ctx context.Context, network, address string) (net.Conn, error) {
		dialled = append(dialled, address)
		if address != "203.0.113.10:1337" { // first WireGuard server of uk_london
			return nil, net.UnknownNetworkError("unexpected address " + address)
		}
		return d.DialContext(ctx, network, f.wg.Listener.Addr().String())
	}
	return f, c
}

func TestConfigureEndToEndWithFixtures(t *testing.T) {
	f, c := newFakePIA(t, "london401")
	config, err := c.configure(context.Background(), "uk_london", fixtureUser, fixturePass)
	if err != nil {
		t.Fatal(err)
	}
	if f.gotUser != fixtureUser || f.gotPass != fixturePass || f.gotToken != "FIXTURE-TOKEN-0123456789abcdef" {
		t.Fatalf("token exchange: %q %q", f.gotUser, f.gotToken)
	}
	for _, want := range []string{
		"[Interface]\nAddress = 10.1.20.30/32\n",
		"DNS = 10.0.0.243, 10.0.0.242\n",
		"PublicKey = cHViS2V5Rml4dHVyZUJ5dGVzMDEyMzQ1Njc4OWFiY2Q=\n",
		"AllowedIPs = 0.0.0.0/0\n",
		"Endpoint = 203.0.113.10:1337\n",
	} {
		if !strings.Contains(config, want) {
			t.Errorf("config lacks %q:\n%s", want, config)
		}
	}
	// The registered public key belongs to the private key in the config.
	var private string
	for _, line := range strings.Split(config, "\n") {
		if v, ok := strings.CutPrefix(line, "PrivateKey = "); ok {
			private = v
		}
	}
	raw, err := base64.StdEncoding.DecodeString(private)
	if err != nil {
		t.Fatal(err)
	}
	key, err := ecdh.X25519().NewPrivateKey(raw)
	if err != nil || base64.StdEncoding.EncodeToString(key.PublicKey().Bytes()) != f.gotPub {
		t.Fatalf("registered key does not match the config's private key")
	}
	// A second session registers a different key.
	again, err := c.configure(context.Background(), "uk_london", fixtureUser, fixturePass)
	if err != nil || again == config {
		t.Fatal("keys must be fresh per session")
	}
}

func TestConfigureRefusals(t *testing.T) {
	f, c := newFakePIA(t, "london401")
	ctx := context.Background()
	if _, err := c.configure(ctx, "de_berlin", fixtureUser, fixturePass); err == nil || !strings.Contains(err.Error(), "offline") {
		t.Errorf("offline region: %v", err)
	}
	if _, err := c.configure(ctx, "../etc", fixtureUser, fixturePass); err == nil {
		t.Error("bad region id accepted")
	}
	_, err := c.configure(ctx, "uk_london", fixtureUser, "wrong-password-value")
	if err == nil || !strings.Contains(err.Error(), "rejected") || strings.Contains(err.Error(), "wrong-password-value") {
		t.Errorf("bad credentials: %v", err)
	}
	if f.addKeyCalls != 0 {
		t.Error("addKey called without a token")
	}
	// Server did not return OK.
	f.wgHandler = func(w http.ResponseWriter, _ *http.Request) { w.Write([]byte(`{"status":"ERROR"}`)) }
	if _, err := c.configure(ctx, "uk_london", fixtureUser, fixturePass); err == nil {
		t.Error("non-OK addKey accepted")
	}
	// No DNS in the reply: refuse rather than resolve outside the tunnel.
	f.wgHandler = func(w http.ResponseWriter, _ *http.Request) {
		w.Write(bytes.Replace(fixture(t, "addkey_ok.json"), []byte(`"dns_servers":["10.0.0.243","10.0.0.242"]`), []byte(`"dns_servers":[]`), 1))
	}
	if _, err := c.configure(ctx, "uk_london", fixtureUser, fixturePass); err == nil || !strings.Contains(err.Error(), "DNS") {
		t.Errorf("missing DNS: %v", err)
	}
}

func TestAddKeyVerifiesPIACertificate(t *testing.T) {
	ctx := context.Background()
	srv := server{IP: "203.0.113.10", CN: "london401"}
	// Certificate for a different server name.
	_, c := newFakePIA(t, "london999")
	_, err := c.addKey(ctx, srv, "SECRET-TOKEN", "pub")
	if err == nil || strings.Contains(err.Error(), "SECRET-TOKEN") {
		t.Errorf("wrong CN: %v", err)
	}
	// Right name, but signed by a CA other than the pinned one.
	_, c = newFakePIA(t, "london401")
	other, _ := testCA(t, "london401")
	c.roots = other
	if _, err := c.addKey(ctx, srv, "SECRET-TOKEN", "pub"); err == nil || strings.Contains(err.Error(), "SECRET-TOKEN") {
		t.Errorf("foreign CA: %v", err)
	}
	// The real PIA CA does not trust the test server either.
	_, c = newFakePIA(t, "london401")
	c.roots = nil
	fresh, _ := newClient()
	c.roots = fresh.roots
	if _, err := c.addKey(ctx, srv, "SECRET-TOKEN", "pub"); err == nil {
		t.Error("test certificate accepted by the PIA CA")
	}
}

func TestBuildConfigValidation(t *testing.T) {
	priv, _, _ := generateKey()
	srv := server{IP: "203.0.113.10", CN: "x"}
	good := addKeyResponse{Status: "OK", ServerKey: priv, ServerPort: 1337, PeerIP: "10.1.2.3", DNSServers: []string{"10.0.0.243"}}
	if _, err := buildConfig(priv, srv, &good); err != nil {
		t.Fatal(err)
	}
	for _, mutate := range []func(*addKeyResponse){
		func(r *addKeyResponse) { r.ServerKey = "short" },
		func(r *addKeyResponse) { r.ServerPort = 0 },
		func(r *addKeyResponse) { r.PeerIP = "not-an-ip" },
		func(r *addKeyResponse) { r.PeerIP = "10.1.2.3\nPostUp = rm -rf /" },
		func(r *addKeyResponse) { r.DNSServers = []string{"dns.example"} },
		func(r *addKeyResponse) { r.DNSServers = nil },
	} {
		r := good
		mutate(&r)
		if _, err := buildConfig(priv, srv, &r); err == nil {
			t.Errorf("accepted %+v", r)
		}
	}
}

func TestRunCredentialsFromStdinAndEnv(t *testing.T) {
	_, c := newFakePIA(t, "london401")
	var out, errOut bytes.Buffer
	stdin := strings.NewReader(fixtureUser + "\n" + fixturePass + "\n")
	if code := run([]string{"config", "-region", "uk_london"}, stdin, &out, &errOut, c); code != 0 {
		t.Fatalf("stdin credentials: %d %s", code, errOut.String())
	}
	if !strings.HasPrefix(out.String(), "[Interface]\n") || strings.Contains(errOut.String(), fixturePass) {
		t.Fatalf("output %q / %q", out.String(), errOut.String())
	}
	t.Setenv("PIA_USER", fixtureUser)
	t.Setenv("PIA_PASS", fixturePass)
	out.Reset()
	if code := run([]string{"config", "-region", "uk_london"}, strings.NewReader(""), &out, &errOut, c); code != 0 {
		t.Fatalf("env credentials: %d %s", code, errOut.String())
	}
	if os.Getenv("PIA_PASS") != "" || os.Getenv("PIA_USER") != "" {
		t.Fatal("credentials left in the environment")
	}
	errOut.Reset()
	if code := run([]string{"config", "-region", "uk_london"}, strings.NewReader("only-user\n"), &out, &errOut, c); code == 0 {
		t.Fatal("missing password accepted")
	}
	out.Reset()
	if code := run([]string{"regions"}, nil, &out, &errOut, c); code != 0 || !strings.Contains(out.String(), "uk_london\tGB\tUK London") {
		t.Fatalf("regions: %d %q", code, out.String())
	}
}
