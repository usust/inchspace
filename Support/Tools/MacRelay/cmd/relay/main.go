package main

import (
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"os/signal"
	"strings"
	"syscall"

	"inchspace/macrelay/internal/protocol"
	"inchspace/macrelay/internal/server"
)

func main() {
	if err := run(os.Args[1:]); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}

func run(args []string) error {
	op := "serve"
	if len(args) > 0 && !strings.HasPrefix(args[0], "-") {
		op, args = args[0], args[1:]
	}
	if op == "version" {
		fmt.Println(protocol.Version)
		return nil
	}
	flags := flag.NewFlagSet("inchspace-relay", flag.ContinueOnError)
	flags.SetOutput(io.Discard)
	path := flags.String("config", "/etc/inchspace-relay/config.json", "")
	var c server.Config
	if op == "init" {
		flags.StringVar(&c.Host, "host", "", "")
		flags.IntVar(&c.Port, "port", 8443, "")
		flags.IntVar(&c.TurnPort, "turn-port", 3478, "")
		flags.IntVar(&c.MinPort, "min-port", 49160, "")
		flags.IntVar(&c.MaxPort, "max-port", 49200, "")
		flags.IntVar(&c.Mbps, "mbps", 100, "")
	}
	var speed int
	var id string
	if op == "block" || op == "unblock" {
		flags.StringVar(&id, "id", "", "")
	}
	if op == "set-rate" {
		flags.IntVar(&speed, "mbps", 0, "")
	}
	if flags.Parse(args) != nil || flags.NArg() != 0 {
		return errors.New("invalid relay arguments")
	}
	out := json.NewEncoder(os.Stdout)
	if op == "init" {
		cfg, err := server.Generate(c)
		if err != nil {
			return errors.New("invalid relay configuration")
		}
		if cfg.Save(*path, true) != nil {
			return errors.New("cannot create new relay configuration")
		}
		return out.Encode(cfg.Credentials)
	}
	c, err := server.Load(*path)
	if err != nil {
		return err
	}
	switch op {
	case "serve":
		ctx, cancel := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
		defer cancel()
		if server.Run(ctx, c) != nil {
			return errors.New(`{"event":"error"}`)
		}
	case "summary":
		return out.Encode(c.Summary())
	case "status":
		stats, err := c.Status()
		if err != nil {
			return errors.New("relay unavailable")
		}
		return out.Encode(stats)
	case "info":
		return out.Encode(c.Credentials)
	case "block", "unblock":
		if err := c.SetBlocked(id, op == "block"); err != nil {
			return err
		}
		if c.Save(*path, false) != nil {
			return errors.New("cannot update device permissions")
		}
	case "set-rate":
		c.Mbps = speed
		if c.Save(*path, false) != nil {
			return errors.New("cannot update rate limit")
		}
	default:
		return errors.New("unsupported command")
	}
	return nil
}
