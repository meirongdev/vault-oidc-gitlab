// demo-app: a tiny message board that knows nothing about Vault.
//
// Vault Agent (injected sidecar) renders two files into a shared tmpfs:
//
//	/vault/secrets/db.json      short-lived MySQL credentials (database/creds/app-rw)
//	/vault/secrets/config.json  static config from kv/demo-app/config
//
// The app re-reads db.json whenever it changes and swaps its connection pool, so
// rotated credentials are picked up without a restart. Connections have a short
// max lifetime because MySQL keeps sessions of dropped users alive.
package main

import (
	"context"
	"database/sql"
	_ "embed"
	"encoding/json"
	"errors"
	"html/template"
	"log/slog"
	"net/http"
	"os"
	"os/signal"
	"strings"
	"sync"
	"syscall"
	"time"
	"unicode/utf8"

	"github.com/go-sql-driver/mysql"
)

//go:embed index.html
var indexHTML string

var page = template.Must(template.New("index").Parse(indexHTML))

type dbCreds struct {
	Username      string `json:"username"`
	Password      string `json:"password"`
	LeaseID       string `json:"lease_id"`
	LeaseDuration int    `json:"lease_duration"`
}

// credStore owns the *sql.DB built from the credentials file.
type credStore struct {
	path   string
	dbAddr string

	mu       sync.Mutex
	db       *sql.DB
	creds    dbCreds
	modTime  time.Time
	issuedAt time.Time
}

func (s *credStore) get() (*sql.DB, dbCreds, time.Time, error) {
	fi, err := os.Stat(s.path)
	if err != nil {
		return nil, dbCreds{}, time.Time{}, err
	}

	s.mu.Lock()
	defer s.mu.Unlock()

	if s.db != nil && fi.ModTime().Equal(s.modTime) {
		return s.db, s.creds, s.issuedAt, nil
	}

	raw, err := os.ReadFile(s.path)
	if err != nil {
		return nil, dbCreds{}, time.Time{}, err
	}
	var c dbCreds
	if err := json.Unmarshal(raw, &c); err != nil {
		return nil, dbCreds{}, time.Time{}, err
	}
	s.modTime = fi.ModTime()

	// Re-rendered after a lease renewal but same account: keep the pool.
	if s.db != nil && c.Username == s.creds.Username && c.Password == s.creds.Password {
		s.creds.LeaseDuration = c.LeaseDuration
		return s.db, s.creds, s.issuedAt, nil
	}

	cfg := mysql.NewConfig()
	cfg.User = c.Username
	cfg.Passwd = c.Password
	cfg.Net = "tcp"
	cfg.Addr = s.dbAddr
	cfg.DBName = "demo"
	cfg.ParseTime = true
	cfg.Timeout = 5 * time.Second
	cfg.ReadTimeout = 5 * time.Second
	cfg.WriteTimeout = 5 * time.Second

	db, err := sql.Open("mysql", cfg.FormatDSN())
	if err != nil {
		return nil, dbCreds{}, time.Time{}, err
	}
	db.SetMaxOpenConns(5)
	db.SetMaxIdleConns(2)
	db.SetConnMaxLifetime(30 * time.Second)

	old := s.db
	s.db, s.creds, s.issuedAt = db, c, fi.ModTime()
	if old != nil {
		go func() { time.Sleep(5 * time.Second); _ = old.Close() }()
	}
	// Never log the password.
	slog.Info("database credentials loaded", "username", c.Username, "lease_id", c.LeaseID, "lease_duration", c.LeaseDuration)
	return db, c, s.issuedAt, nil
}

type message struct {
	ID        int64
	Author    string
	Body      string
	CreatedAt time.Time
}

type pageData struct {
	Pod         string
	DBUser      string
	LeaseID     string
	LeaseTTL    int
	IssuedAt    string
	IssuedAgo   string
	Banner      string
	Messages    []message
	Error       string
	VaultRoleDB string
}

type app struct {
	store      *credStore
	configPath string
	pod        string
}

func (a *app) banner() string {
	raw, err := os.ReadFile(a.configPath)
	if err != nil {
		return ""
	}
	var cfg map[string]any
	if json.Unmarshal(raw, &cfg) != nil {
		return ""
	}
	b, _ := cfg["banner"].(string)
	return b
}

func (a *app) index(w http.ResponseWriter, r *http.Request) {
	if r.URL.Path != "/" {
		http.NotFound(w, r)
		return
	}
	ctx, cancel := context.WithTimeout(r.Context(), 5*time.Second)
	defer cancel()

	data := pageData{Pod: a.pod, Banner: a.banner(), VaultRoleDB: "database/creds/app-rw"}
	db, creds, issued, err := a.store.get()
	if err != nil {
		slog.Error("credentials unavailable", "err", err)
		data.Error = "数据库凭据尚未就绪"
		a.render(w, http.StatusServiceUnavailable, data)
		return
	}
	data.LeaseID, data.LeaseTTL = creds.LeaseID, creds.LeaseDuration
	data.IssuedAt = issued.UTC().Format(time.RFC3339)
	data.IssuedAgo = time.Since(issued).Round(time.Second).String()

	if err := db.QueryRowContext(ctx, "SELECT CURRENT_USER()").Scan(&data.DBUser); err != nil {
		slog.Error("query current user", "err", err)
		data.Error = "数据库查询失败"
		a.render(w, http.StatusServiceUnavailable, data)
		return
	}
	rows, err := db.QueryContext(ctx, "SELECT id, author, body, created_at FROM messages ORDER BY id DESC LIMIT 20")
	if err != nil {
		slog.Error("query messages", "err", err)
		data.Error = "数据库查询失败"
		a.render(w, http.StatusServiceUnavailable, data)
		return
	}
	defer rows.Close()
	for rows.Next() {
		var m message
		if err := rows.Scan(&m.ID, &m.Author, &m.Body, &m.CreatedAt); err == nil {
			data.Messages = append(data.Messages, m)
		}
	}
	a.render(w, http.StatusOK, data)
}

func (a *app) render(w http.ResponseWriter, status int, data pageData) {
	w.Header().Set("Content-Type", "text/html; charset=utf-8")
	w.WriteHeader(status)
	if err := page.Execute(w, data); err != nil {
		slog.Error("render", "err", err)
	}
}

func (a *app) postMessage(w http.ResponseWriter, r *http.Request) {
	r.Body = http.MaxBytesReader(w, r.Body, 4<<10)
	if err := r.ParseForm(); err != nil {
		http.Error(w, "bad request", http.StatusBadRequest)
		return
	}
	author := strings.TrimSpace(r.PostFormValue("author"))
	body := strings.TrimSpace(r.PostFormValue("body"))
	if author == "" || body == "" || utf8.RuneCountInString(author) > 64 || utf8.RuneCountInString(body) > 280 {
		http.Error(w, "author (1-64) and body (1-280) are required", http.StatusBadRequest)
		return
	}
	db, _, _, err := a.store.get()
	if err != nil {
		http.Error(w, "database unavailable", http.StatusServiceUnavailable)
		return
	}
	ctx, cancel := context.WithTimeout(r.Context(), 5*time.Second)
	defer cancel()
	if _, err := db.ExecContext(ctx, "INSERT INTO messages (author, body) VALUES (?, ?)", author, body); err != nil {
		slog.Error("insert message", "err", err)
		http.Error(w, "database error", http.StatusServiceUnavailable)
		return
	}
	http.Redirect(w, r, "/", http.StatusSeeOther)
}

// whoami is used by scripts/verify.sh.
func (a *app) whoami(w http.ResponseWriter, r *http.Request) {
	ctx, cancel := context.WithTimeout(r.Context(), 5*time.Second)
	defer cancel()
	resp := map[string]any{"pod": a.pod}
	status := http.StatusOK
	db, creds, issued, err := a.store.get()
	if err == nil {
		var user string
		err = db.QueryRowContext(ctx, "SELECT CURRENT_USER()").Scan(&user)
		resp["db_user"], resp["lease_id"], resp["issued_at"] = user, creds.LeaseID, issued.UTC().Format(time.RFC3339)
	}
	if err != nil {
		status = http.StatusServiceUnavailable
		resp["error"] = "database unavailable"
	}
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(resp)
}

func (a *app) readyz(w http.ResponseWriter, r *http.Request) {
	ctx, cancel := context.WithTimeout(r.Context(), 2*time.Second)
	defer cancel()
	db, _, _, err := a.store.get()
	if err == nil {
		err = db.PingContext(ctx)
	}
	if err != nil {
		http.Error(w, "not ready", http.StatusServiceUnavailable)
		return
	}
	_, _ = w.Write([]byte("ok"))
}

func securityHeaders(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		h := w.Header()
		h.Set("Content-Security-Policy", "default-src 'none'; style-src 'unsafe-inline'; form-action 'self'; frame-ancestors 'none'; base-uri 'none'")
		h.Set("X-Content-Type-Options", "nosniff")
		h.Set("Referrer-Policy", "no-referrer")
		h.Set("Cache-Control", "no-store")
		next.ServeHTTP(w, r)
	})
}

func env(key, def string) string {
	if v := os.Getenv(key); v != "" {
		return v
	}
	return def
}

func main() {
	slog.SetDefault(slog.New(slog.NewJSONHandler(os.Stdout, nil)))

	a := &app{
		store: &credStore{
			path:   env("DB_CREDS_FILE", "/vault/secrets/db.json"),
			dbAddr: env("DB_ADDR", "mysql.mysql.svc.cluster.local:3306"),
		},
		configPath: env("CONFIG_FILE", "/vault/secrets/config.json"),
		pod:        env("HOSTNAME", "local"),
	}

	mux := http.NewServeMux()
	mux.HandleFunc("GET /", a.index)
	mux.HandleFunc("POST /messages", a.postMessage)
	mux.HandleFunc("GET /api/whoami", a.whoami)
	mux.HandleFunc("GET /healthz", func(w http.ResponseWriter, _ *http.Request) { _, _ = w.Write([]byte("ok")) })
	mux.HandleFunc("GET /readyz", a.readyz)

	// Rejects cross-origin state-changing requests (CSRF) via Sec-Fetch-Site/Origin.
	handler := securityHeaders(http.NewCrossOriginProtection().Handler(mux))

	srv := &http.Server{
		Addr:              env("LISTEN_ADDR", ":8080"),
		Handler:           handler,
		ReadHeaderTimeout: 5 * time.Second,
		ReadTimeout:       10 * time.Second,
		WriteTimeout:      15 * time.Second,
		IdleTimeout:       60 * time.Second,
	}

	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()
	go func() {
		slog.Info("listening", "addr", srv.Addr)
		if err := srv.ListenAndServe(); err != nil && !errors.Is(err, http.ErrServerClosed) {
			slog.Error("server", "err", err)
			os.Exit(1)
		}
	}()
	<-ctx.Done()
	shutdownCtx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	_ = srv.Shutdown(shutdownCtx)
}
