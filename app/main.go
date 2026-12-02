// demo-app: a tiny message board that knows nothing about Vault.
//
// Vault Agent (injected sidecar) renders files into a shared tmpfs:
//
//	/vault/secrets/db.json      short-lived MySQL credentials (database/creds/app-rw)
//	/vault/secrets/config.json  static config from kv/demo-app/config
//	/vault/secrets/*.json       Redis, Couchbase, ClickHouse, Kafka (see stores.go)
//
// The app re-reads each file whenever it changes and swaps its client, so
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

func newMySQL(path, addr string) *hotClient[*sql.DB] {
	return newHotClient("mysql", path, func(c leaseCreds) (*sql.DB, error) {
		cfg := mysql.NewConfig()
		cfg.User = c.Username
		cfg.Passwd = c.Password
		cfg.Net = "tcp"
		cfg.Addr = addr
		cfg.DBName = "demo"
		cfg.ParseTime = true
		cfg.Timeout = 5 * time.Second
		cfg.ReadTimeout = 5 * time.Second
		cfg.WriteTimeout = 5 * time.Second
		db, err := sql.Open("mysql", cfg.FormatDSN())
		if err != nil {
			return nil, err
		}
		db.SetMaxOpenConns(5)
		db.SetMaxIdleConns(2)
		db.SetConnMaxLifetime(30 * time.Second)
		return db, nil
	}, func(db *sql.DB) { _ = db.Close() })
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
	Cards       []card
	Events      []event
}

type app struct {
	store      *hotClient[*sql.DB]
	redis      *redisStore
	couchbase  *couchbaseStore
	clickhouse *clickhouseStore
	kafka      *kafkaStore
	configPath string
	pod        string
}

// storeCards touches every other data store in parallel, each with its own
// deadline, so a slow or broken store only degrades its own card.
func (a *app) storeCards(ctx context.Context, path string) []card {
	ctx, cancel := context.WithTimeout(ctx, 4*time.Second)
	defer cancel()
	cards := make([]card, 4)
	var wg sync.WaitGroup
	wg.Go(func() { cards[0] = a.redis.visit(ctx, a.pod) })
	wg.Go(func() { cards[1] = a.couchbase.visit(ctx, a.pod) })
	wg.Go(func() { cards[2] = a.clickhouse.visit(ctx, a.pod, path) })
	cards[3], _ = a.kafka.view()
	wg.Wait()
	return cards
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
	data.Cards = a.storeCards(r.Context(), r.URL.Path)
	_, data.Events = a.kafka.view()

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
	// Best effort: the message is stored; the event feeds the Kafka card.
	if err := a.kafka.publish(ctx, event{Author: author, Body: body, Pod: a.pod, At: time.Now().UTC()}); err != nil {
		slog.Error("publish message event", "err", err)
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
	stores := map[string]card{}
	for _, c := range a.storeCards(r.Context(), r.URL.Path) {
		stores[strings.ToLower(c.Name)] = c
	}
	resp["stores"] = stores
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

	secrets := env("SECRETS_DIR", "/vault/secrets")
	a := &app{
		store:      newMySQL(secrets+"/db.json", env("DB_ADDR", "mysql.mysql.svc.cluster.local:3306")),
		redis:      newRedisStore(secrets+"/redis.json", env("REDIS_ADDR", "redis.redis.svc.cluster.local:6379")),
		couchbase:  newCouchbaseStore(secrets+"/couchbase.json", env("COUCHBASE_URL", "couchbase://couchbase-0.couchbase.couchbase.svc.cluster.local")),
		clickhouse: newClickhouseStore(secrets+"/clickhouse.json", env("CLICKHOUSE_ADDR", "clickhouse.clickhouse.svc.cluster.local:9000")),
		kafka:      newKafkaStore(secrets+"/kafka.json", env("KAFKA_BROKERS", "kafka.127.0.0.1.nip.io:9093"), env("KAFKA_TOPIC", "demo.messages")),
		configPath: secrets + "/config.json",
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
		WriteTimeout:      20 * time.Second,
		IdleTimeout:       60 * time.Second,
	}

	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()
	go a.kafka.run(ctx)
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
