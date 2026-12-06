// minions-wireproxy-entry: start wireproxy (userspace WireGuard exposed as a
// SOCKS5 proxy) from a WireGuard config supplied at runtime.
//
// Environment (read once, then cleared; wireproxy starts with an empty one):
//
//	MINIONS_WG_SOURCE     config (default) or pia
//	MINIONS_WG_CONFIG_B64 base64 of a wg-quick file (source config); when
//	                      unset, the file is read from stdin
//	MINIONS_PIA_REGION    PIA region id (source pia); credentials come from
//	                      PIA_USER/PIA_PASS or two stdin lines and are
//	                      handed to minions-pia-wg on its stdin
//	MINIONS_WG_SOCKS_BIND SOCKS5 listen address (default 0.0.0.0:1080)
//
// The validated config is written to a private file on the /tmp tmpfs only
// for as long as wireproxy needs to read it, then removed. wireproxy's
// stderr is passed through with destination names filtered out. SIGTERM is
// forwarded as SIGINT, which wireproxy handles.
package main

import (
	"bufio"
	"bytes"
	"context"
	"encoding/base64"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"strings"
	"syscall"
	"time"
)

var (
	wireproxyBin = "/usr/local/bin/wireproxy"
	piaBin       = "/usr/local/bin/minions-pia-wg"
	runDir       = "/tmp/minions-wireproxy"
)

type settings struct {
	source    string
	configB64 string
	region    string
	piaUser   string
	piaPass   string
	socksBind string
}

// takeSettings reads the environment and clears it, so no secret is
// inherited by child processes. (The kernel's copy in /proc/1/environ, and
// the container runtime's record, still hold what was passed in; see
// docs/EGRESS_EXITS.md for why stdin or a tmpfs file is preferred.)
func takeSettings() settings {
	s := settings{
		source:    os.Getenv("MINIONS_WG_SOURCE"),
		configB64: os.Getenv("MINIONS_WG_CONFIG_B64"),
		region:    os.Getenv("MINIONS_PIA_REGION"),
		piaUser:   os.Getenv("PIA_USER"),
		piaPass:   os.Getenv("PIA_PASS"),
		socksBind: os.Getenv("MINIONS_WG_SOCKS_BIND"),
	}
	os.Clearenv()
	if s.source == "" {
		s.source = "config"
	}
	if s.socksBind == "" {
		s.socksBind = "0.0.0.0:1080"
	}
	return s
}

func readLimited(r io.Reader) (string, error) {
	data, err := io.ReadAll(io.LimitReader(r, 64<<10+1))
	if err != nil || len(data) > 64<<10 {
		return "", errors.New("config input unreadable or too large")
	}
	return string(data), nil
}

// obtainConfig returns the wg-quick text for the selected source.
func obtainConfig(ctx context.Context, s settings, stdin io.Reader) (string, error) {
	switch s.source {
	case "config":
		if s.configB64 != "" {
			raw, err := base64.StdEncoding.DecodeString(strings.TrimSpace(s.configB64))
			if err != nil {
				return "", errors.New("MINIONS_WG_CONFIG_B64 is not valid base64")
			}
			return string(raw), nil
		}
		return readLimited(stdin)
	case "pia":
		if s.region == "" {
			return "", errors.New("MINIONS_PIA_REGION is required for source pia")
		}
		creds := s.piaUser + "\n" + s.piaPass + "\n"
		if s.piaUser == "" || s.piaPass == "" {
			text, err := readLimited(stdin)
			if err != nil {
				return "", err
			}
			creds = text
		}
		cmd := exec.CommandContext(ctx, piaBin, "config", "-region", s.region)
		cmd.Env = []string{}
		cmd.Stdin = strings.NewReader(creds)
		var out bytes.Buffer
		cmd.Stdout = &out
		cmd.Stderr = os.Stderr // the adapter never prints secrets
		if err := cmd.Run(); err != nil {
			return "", errors.New("PIA key registration failed")
		}
		return out.String(), nil
	}
	return "", errors.New("MINIONS_WG_SOURCE must be config or pia")
}

// writePrivate writes the rendered config readable by this user only.
func writePrivate(dir, text string) (string, error) {
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return "", err
	}
	if err := os.Chmod(dir, 0o700); err != nil {
		return "", err
	}
	path := filepath.Join(dir, "wireproxy.conf")
	_ = os.Remove(path)
	f, err := os.OpenFile(path, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o600)
	if err != nil {
		return "", err
	}
	if _, err := io.WriteString(f, text); err != nil {
		f.Close()
		os.Remove(path)
		return "", err
	}
	return path, f.Close()
}

// filterLogs copies wireproxy's output, dropping lines that name
// destinations (wireproxy logs each SOCKS name lookup).
func filterLogs(r io.Reader, w io.Writer) {
	scanner := bufio.NewScanner(r)
	scanner.Buffer(make([]byte, 0, 4096), 64<<10)
	for scanner.Scan() {
		line := scanner.Text()
		if strings.Contains(line, "Resolving address for") || strings.Contains(line, "Health metric request") {
			continue
		}
		fmt.Fprintln(w, line)
	}
}

func waitListening(ctx context.Context, bind string) bool {
	_, port, err := net.SplitHostPort(bind)
	if err != nil {
		return false
	}
	target := net.JoinHostPort("127.0.0.1", port)
	for {
		conn, err := net.DialTimeout("tcp", target, time.Second)
		if err == nil {
			conn.Close()
			return true
		}
		select {
		case <-ctx.Done():
			return false
		case <-time.After(200 * time.Millisecond):
		}
	}
}

func run() int {
	s := takeSettings()
	if _, _, err := net.SplitHostPort(s.socksBind); err != nil {
		fmt.Fprintln(os.Stderr, "wireproxy entry: invalid MINIONS_WG_SOCKS_BIND")
		return 2
	}
	setup, cancel := context.WithTimeout(context.Background(), 2*time.Minute)
	defer cancel()
	text, err := obtainConfig(setup, s, os.Stdin)
	if err != nil {
		fmt.Fprintln(os.Stderr, "wireproxy entry:", err)
		return 1
	}
	cfg, err := parseWGQuick(text)
	text = ""
	if err != nil {
		fmt.Fprintln(os.Stderr, "wireproxy entry: WireGuard config refused:", err)
		return 1
	}
	path, err := writePrivate(runDir, renderWireproxy(cfg, s.socksBind))
	if err != nil {
		fmt.Fprintln(os.Stderr, "wireproxy entry: cannot write the runtime config (is /tmp a writable tmpfs?)")
		return 1
	}
	defer os.Remove(path)

	child := exec.Command(wireproxyBin, "-s", "-c", path)
	child.Env = []string{}
	child.Stdout = os.Stderr
	logs, err := child.StderrPipe()
	if err != nil {
		return 1
	}
	if err := child.Start(); err != nil {
		fmt.Fprintln(os.Stderr, "wireproxy entry: cannot start wireproxy")
		return 1
	}
	filtered := make(chan struct{})
	go func() { filterLogs(logs, os.Stderr); close(filtered) }()

	signals := make(chan os.Signal, 2)
	signal.Notify(signals, syscall.SIGTERM, syscall.SIGINT, syscall.SIGQUIT)
	go func() {
		for range signals {
			_ = child.Process.Signal(syscall.SIGINT)
		}
	}()
	// wireproxy has parsed the config once its SOCKS listener is up; the
	// file (it holds the private key) is removed straight away.
	go func() {
		if waitListening(setup, s.socksBind) {
			_ = os.Remove(path)
			fmt.Fprintln(os.Stderr, "wireproxy entry: SOCKS5 listener ready")
		}
	}()
	err = child.Wait()
	<-filtered
	_ = os.Remove(path)
	var exit *exec.ExitError
	if errors.As(err, &exit) {
		if code := exit.ExitCode(); code >= 0 {
			return code
		}
		return 0 // stopped by the forwarded signal
	}
	if err != nil {
		return 1
	}
	return 0
}

func main() {
	os.Exit(run())
}
