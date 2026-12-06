package main

import (
	"bytes"
	"context"
	"encoding/base64"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// Keys are fixture values (random 32-byte strings), not real credentials.
const (
	privKey = "yAnz5TF+lXXJte14tji3zlMNq+hd2rYUIgJBgB3fBmk="
	pubKey  = "xTIBA5rboUvnH4htodjb6e697QjLERt1NAB4mZqp8Dg="
	pskKey  = "FpCyhws9cxwWoV4xELtfJvjJN+zQVRPISllRWgeopVE="
)

var mullvadStyle = `[Interface]
# Device: Fixture Fox
PrivateKey = ` + privKey + `
Address = 10.64.1.2/32,fc00:bbbb:bbbb:bb01::1:102/128
DNS = 10.64.0.1

[Peer]
PublicKey = ` + pubKey + `
AllowedIPs = 0.0.0.0/0,::0/0
Endpoint = 185.65.134.1:51820
`

var protonStyle = "[Interface]\r\n" +
	"# Key for fixture\r\n" +
	"PrivateKey = " + privKey + "\r\n" +
	"Address = 10.2.0.2/32\r\n" +
	"DNS = 10.2.0.1, vpn.internal\r\n" +
	"PostUp = iptables -A OUTPUT -j DROP\r\n" +
	"Table = off\r\n" +
	"MTU = 1380\r\n\r\n" +
	"[Peer]\r\n" +
	"# NL#1\r\n" +
	"PublicKey = " + pubKey + "\r\n" +
	"PresharedKey = " + pskKey + "\r\n" +
	"AllowedIPs = 0.0.0.0/0\r\n" +
	"Endpoint = NL-1.Example-VPN.net:51820\r\n" +
	"PersistentKeepalive = 25\r\n"

func TestParseProviderConfigs(t *testing.T) {
	cfg, err := parseWGQuick(mullvadStyle)
	if err != nil {
		t.Fatal(err)
	}
	out := renderWireproxy(cfg, "0.0.0.0:1080")
	for _, want := range []string{
		"PrivateKey = " + privKey, "Address = 10.64.1.2/32, fc00:bbbb:bbbb:bb01::1:102/128",
		"DNS = 10.64.0.1", "Endpoint = 185.65.134.1:51820", "AllowedIPs = 0.0.0.0/0, ::/0",
		"[Socks5]\nBindAddress = 0.0.0.0:1080\n",
	} {
		if !strings.Contains(out, want) {
			t.Errorf("mullvad render lacks %q:\n%s", want, out)
		}
	}
	if strings.Contains(out, "TunnelDomains") || strings.Contains(out, "LogDomains") {
		t.Error("split routing must never be configured")
	}

	cfg, err = parseWGQuick(protonStyle)
	if err != nil {
		t.Fatal(err)
	}
	out = renderWireproxy(cfg, "0.0.0.0:1080")
	for _, want := range []string{"DNS = 10.2.0.1\n", "MTU = 1380", "PresharedKey = " + pskKey,
		"Endpoint = nl-1.example-vpn.net:51820", "PersistentKeepalive = 25"} {
		if !strings.Contains(out, want) {
			t.Errorf("proton render lacks %q:\n%s", want, out)
		}
	}
	for _, dropped := range []string{"PostUp", "iptables", "Table", "vpn.internal"} {
		if strings.Contains(out, dropped) {
			t.Errorf("render kept %q", dropped)
		}
	}
}

func TestParseRefusals(t *testing.T) {
	replace := func(old, new string) string { return strings.Replace(mullvadStyle, old, new, 1) }
	cases := map[string]string{
		"no dns":          replace("DNS = 10.64.0.1\n", ""),
		"search-only dns": replace("DNS = 10.64.0.1", "DNS = corp.example"),
		"bad private key": replace(privKey, "c2hvcnQ="),
		"env reference":   replace(privKey, "$HOME"),
		"no address":      replace("Address = 10.64.1.2/32,fc00:bbbb:bbbb:bb01::1:102/128\n", ""),
		"no peer":         strings.Split(mullvadStyle, "[Peer]")[0],
		"no endpoint":     replace("Endpoint = 185.65.134.1:51820\n", ""),
		"no allowed ips":  replace("AllowedIPs = 0.0.0.0/0,::0/0\n", ""),
		"endpoint env":    replace("185.65.134.1:51820", "$HOST:51820"),
		"endpoint port":   replace("185.65.134.1:51820", "185.65.134.1:0"),
		"unknown key":     replace("DNS = 10.64.0.1", "DNS = 10.64.0.1\nTunnelDomains = .*"),
		"socks section":   mullvadStyle + "\n[Socks5]\nBindAddress = 0.0.0.0:1\n",
		"http section":    mullvadStyle + "\n[http]\nBindAddress = 0.0.0.0:1\n",
		"two interfaces":  mullvadStyle + "\n[Interface]\nPrivateKey = " + privKey + "\n",
		"duplicate key":   replace("DNS = 10.64.0.1", "DNS = 10.64.0.1\nPrivateKey = "+privKey),
		"key outside":     "PrivateKey = " + privKey + "\n" + mullvadStyle,
		"bad mtu":         replace("DNS = 10.64.0.1", "DNS = 10.64.0.1\nMTU = 10"),
		"bad allowed":     replace("0.0.0.0/0,::0/0", "0.0.0.0"),
		"not a key=value": replace("DNS = 10.64.0.1", "DNS 10.64.0.1"),
		"oversized":       mullvadStyle + strings.Repeat("#", 70<<10),
	}
	for name, text := range cases {
		_, err := parseWGQuick(text)
		if err == nil {
			t.Errorf("%s: accepted", name)
			continue
		}
		if strings.Contains(err.Error(), privKey) || strings.Contains(err.Error(), "c2hvcnQ=") {
			t.Errorf("%s: error echoes key material: %v", name, err)
		}
	}
}

func TestObtainConfigSources(t *testing.T) {
	ctx := context.Background()
	b64 := base64.StdEncoding.EncodeToString([]byte(mullvadStyle))
	got, err := obtainConfig(ctx, settings{source: "config", configB64: b64}, nil)
	if err != nil || got != mullvadStyle {
		t.Fatalf("b64: %v", err)
	}
	got, err = obtainConfig(ctx, settings{source: "config"}, strings.NewReader(mullvadStyle))
	if err != nil || got != mullvadStyle {
		t.Fatalf("stdin: %v", err)
	}
	if _, err := obtainConfig(ctx, settings{source: "config", configB64: "%%%"}, nil); err == nil {
		t.Fatal("bad base64 accepted")
	}
	if _, err := obtainConfig(ctx, settings{source: "pia"}, nil); err == nil {
		t.Fatal("pia without region accepted")
	}
	if _, err := obtainConfig(ctx, settings{source: "openvpn"}, nil); err == nil {
		t.Fatal("unknown source accepted")
	}

	// The PIA adapter receives credentials on stdin only, with an empty environment.
	dir := t.TempDir()
	fake := filepath.Join(dir, "fake-pia")
	script := "#!/bin/sh\n" +
		"[ -z \"$PIA_PASS\" ] || exit 9\n" +
		"[ \"$1 $2 $3\" = \"config -region uk_london\" ] || exit 8\n" +
		"read user; read pass\n" +
		"[ \"$user\" = fixture-user ] && [ \"$pass\" = fixture-pass ] || exit 7\n" +
		"printf 'CONFIG-FOR-%s\\n' \"$3\"\n"
	if err := os.WriteFile(fake, []byte(script), 0o700); err != nil {
		t.Fatal(err)
	}
	saved := piaBin
	piaBin = fake
	defer func() { piaBin = saved }()
	t.Setenv("PIA_PASS", "must-not-be-inherited")
	os.Unsetenv("PIA_PASS")
	got, err = obtainConfig(ctx, settings{source: "pia", region: "uk_london", piaUser: "fixture-user", piaPass: "fixture-pass"}, nil)
	if err != nil || got != "CONFIG-FOR-uk_london\n" {
		t.Fatalf("pia env credentials: %q %v", got, err)
	}
	got, err = obtainConfig(ctx, settings{source: "pia", region: "uk_london"}, strings.NewReader("fixture-user\nfixture-pass\n"))
	if err != nil || got != "CONFIG-FOR-uk_london\n" {
		t.Fatalf("pia stdin credentials: %q %v", got, err)
	}
	if _, err := obtainConfig(ctx, settings{source: "pia", region: "uk_london", piaUser: "fixture-user", piaPass: "wrong"}, nil); err == nil {
		t.Fatal("adapter failure not reported")
	}
}

func TestTakeSettingsClearsEnvironment(t *testing.T) {
	saved := os.Environ()
	defer func() {
		for _, kv := range saved {
			k, v, _ := strings.Cut(kv, "=")
			os.Setenv(k, v)
		}
	}()
	t.Setenv("MINIONS_WG_CONFIG_B64", "abc")
	t.Setenv("PIA_USER", "u")
	t.Setenv("PIA_PASS", "p")
	s := takeSettings()
	if s.configB64 != "abc" || s.piaPass != "p" || s.source != "config" || s.socksBind != "0.0.0.0:1080" {
		t.Fatalf("settings %+v", s)
	}
	if len(os.Environ()) != 0 {
		t.Fatalf("environment not cleared: %d entries", len(os.Environ()))
	}
}

func TestWritePrivateAndFilterLogs(t *testing.T) {
	dir := filepath.Join(t.TempDir(), "run")
	path, err := writePrivate(dir, "secret")
	if err != nil {
		t.Fatal(err)
	}
	info, _ := os.Stat(path)
	dirInfo, _ := os.Stat(dir)
	if info.Mode().Perm() != 0o600 || dirInfo.Mode().Perm() != 0o700 {
		t.Fatalf("modes %v %v", info.Mode(), dirInfo.Mode())
	}
	var out bytes.Buffer
	filterLogs(strings.NewReader("2026/09/28 Resolving address for secret.example\nhandshake ok\n"), &out)
	if out.String() != "handshake ok\n" {
		t.Fatalf("filtered %q", out.String())
	}
}
