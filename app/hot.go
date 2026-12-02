package main

import (
	"encoding/json"
	"log/slog"
	"os"
	"sync"
	"time"
)

// leaseCreds is the shape of every database credential file rendered by Vault
// Agent (db.json, redis.json, couchbase.json, clickhouse.json).
type leaseCreds struct {
	Username      string `json:"username"`
	Password      string `json:"password"`
	LeaseID       string `json:"lease_id"`
	LeaseDuration int    `json:"lease_duration"`
}

// hotClient owns a client built from a credentials file that Vault Agent
// rewrites. When the file changes to a new identity, it builds a new client and
// closes the old one after a grace period (in-flight requests finish). A
// re-render with the same identity (lease renewal) keeps the client.
type hotClient[C any] struct {
	name  string
	path  string
	build func(leaseCreds) (C, error)
	close func(C)

	mu       sync.Mutex
	client   C
	creds    leaseCreds
	issuedAt time.Time
	modTime  time.Time
	ready    bool
}

func newHotClient[C any](name, path string, build func(leaseCreds) (C, error), closeFn func(C)) *hotClient[C] {
	return &hotClient[C]{name: name, path: path, build: build, close: closeFn}
}

func (h *hotClient[C]) get() (C, leaseCreds, time.Time, error) {
	var zero C
	fi, err := os.Stat(h.path)
	if err != nil {
		return zero, leaseCreds{}, time.Time{}, err
	}

	h.mu.Lock()
	defer h.mu.Unlock()
	if h.ready && fi.ModTime().Equal(h.modTime) {
		return h.client, h.creds, h.issuedAt, nil
	}

	raw, err := os.ReadFile(h.path)
	if err != nil {
		return zero, leaseCreds{}, time.Time{}, err
	}
	var c leaseCreds
	if err := json.Unmarshal(raw, &c); err != nil {
		return zero, leaseCreds{}, time.Time{}, err
	}
	h.modTime = fi.ModTime()

	if h.ready && c.Username == h.creds.Username && c.Password == h.creds.Password {
		h.creds.LeaseDuration = c.LeaseDuration
		return h.client, h.creds, h.issuedAt, nil
	}

	client, err := h.build(c)
	if err != nil {
		return zero, leaseCreds{}, time.Time{}, err
	}
	old, hadOld := h.client, h.ready
	h.client, h.creds, h.issuedAt, h.ready = client, c, fi.ModTime(), true
	if hadOld {
		go func() { time.Sleep(5 * time.Second); h.close(old) }()
	}
	// Never log the password.
	slog.Info("credentials loaded", "store", h.name, "username", c.Username, "lease_id", c.LeaseID, "lease_duration", c.LeaseDuration)
	return client, c, h.issuedAt, nil
}
