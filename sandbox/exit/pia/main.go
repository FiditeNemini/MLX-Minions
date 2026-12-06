// minions-pia-wg: print a per-session PIA WireGuard config (wg-quick format).
//
//	minions-pia-wg regions              list WireGuard regions (no credentials)
//	minions-pia-wg config -region <id>  register a new key and print the config
//
// Credentials come from PIA_USER and PIA_PASS (removed from the environment
// as soon as they are read) or, when those are unset, from stdin as two
// lines: username, then password. They are never written to disk, argv or
// logs. The config (it contains the private key) goes to stdout only.
package main

import (
	"bufio"
	"context"
	"flag"
	"fmt"
	"io"
	"os"
	"strings"
	"time"
)

func readCredentials(stdin io.Reader) (string, string, error) {
	user, pass := os.Getenv("PIA_USER"), os.Getenv("PIA_PASS")
	os.Unsetenv("PIA_USER")
	os.Unsetenv("PIA_PASS")
	if user != "" && pass != "" {
		return user, pass, nil
	}
	scanner := bufio.NewScanner(io.LimitReader(stdin, 4096))
	var lines []string
	for len(lines) < 2 && scanner.Scan() {
		lines = append(lines, strings.TrimRight(scanner.Text(), "\r"))
	}
	if len(lines) != 2 || lines[0] == "" || lines[1] == "" {
		return "", "", fmt.Errorf("PIA credentials are missing (set PIA_USER/PIA_PASS or pass two lines on stdin)")
	}
	return lines[0], lines[1], nil
}

func run(args []string, stdin io.Reader, stdout, stderr io.Writer, c *client) int {
	if len(args) < 1 {
		fmt.Fprintln(stderr, "usage: minions-pia-wg regions | config -region <id>")
		return 2
	}
	ctx, cancel := context.WithTimeout(context.Background(), 90*time.Second)
	defer cancel()
	switch args[0] {
	case "regions":
		regions, err := c.regions(ctx)
		if err != nil {
			fmt.Fprintln(stderr, "PIA:", err)
			return 1
		}
		for _, r := range regions {
			fmt.Fprintf(stdout, "%s\t%s\t%s\n", r.ID, r.Country, r.Name)
		}
		return 0
	case "config":
		flags := flag.NewFlagSet("config", flag.ContinueOnError)
		flags.SetOutput(stderr)
		id := flags.String("region", "", "PIA region id (see: minions-pia-wg regions)")
		if err := flags.Parse(args[1:]); err != nil || *id == "" {
			fmt.Fprintln(stderr, "config needs -region <id>")
			return 2
		}
		user, pass, err := readCredentials(stdin)
		if err != nil {
			fmt.Fprintln(stderr, "PIA:", err)
			return 1
		}
		config, err := c.configure(ctx, *id, user, pass)
		if err != nil {
			fmt.Fprintln(stderr, "PIA:", err)
			return 1
		}
		_, _ = io.WriteString(stdout, config)
		return 0
	}
	fmt.Fprintln(stderr, "usage: minions-pia-wg regions | config -region <id>")
	return 2
}

func main() {
	c, err := newClient()
	if err != nil {
		fmt.Fprintln(os.Stderr, "PIA:", err)
		os.Exit(1)
	}
	os.Exit(run(os.Args[1:], os.Stdin, os.Stdout, os.Stderr, c))
}
