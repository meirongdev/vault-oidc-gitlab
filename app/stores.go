package main

// Clients for the data stores besides MySQL. Each one has its own short-lived
// identity from Vault, rendered by the Agent sidecar into /vault/secrets/:
//
//	redis.json       database/creds/cache-rw        ACL user, keys demo:* only
//	couchbase.json   database/creds/couchbase-app   bucket_full_access[demo]
//	clickhouse.json  database/creds/clickhouse-app  role app_rw (INSERT/SELECT demo.page_views)
//	kafka.json       pki-kafka/issue/demo-app       client certificate CN=demo-app (mTLS)
//
// A store being down only affects its own card; readiness depends on MySQL only.

import (
	"context"
	"crypto/tls"
	"crypto/x509"
	"encoding/json"
	"errors"
	"fmt"
	"log/slog"
	"os"
	"sync"
	"time"

	"github.com/ClickHouse/clickhouse-go/v2"
	"github.com/couchbase/gocb/v2"
	"github.com/redis/go-redis/v9"
	"github.com/twmb/franz-go/pkg/kgo"
)

// card is what the page and /api/whoami show for one store.
type card struct {
	Name     string `json:"-"`
	Path     string `json:"vault_path"`
	User     string `json:"user,omitempty"`
	LeaseID  string `json:"lease_id,omitempty"`
	LeaseTTL int    `json:"lease_ttl,omitempty"`
	Expires  string `json:"expires,omitempty"`
	Result   string `json:"result,omitempty"`
	Error    string `json:"error,omitempty"`
}

func (c *card) fail(msg string, err error) card {
	slog.Error(msg, "store", c.Name, "err", err)
	c.Error = msg
	return *c
}

func (c *card) lease(l leaseCreds) {
	c.User, c.LeaseID, c.LeaseTTL = l.Username, l.LeaseID, l.LeaseDuration
}

// ------------------------------------------------------------------ Redis

type redisStore struct{ h *hotClient[*redis.Client] }

func newRedisStore(path, addr string) *redisStore {
	return &redisStore{h: newHotClient("redis", path, func(c leaseCreds) (*redis.Client, error) {
		return redis.NewClient(&redis.Options{
			Addr:            addr,
			Username:        c.Username,
			Password:        c.Password,
			DisableIdentity: true, // CLIENT SETINFO is not in the user's ACL
			PoolSize:        4,
			ConnMaxLifetime: 30 * time.Second, // ACL DELUSER also kills the user's connections
			DialTimeout:     3 * time.Second,
		}), nil
	}, func(c *redis.Client) { _ = c.Close() })}
}

func (s *redisStore) visit(ctx context.Context, pod string) card {
	c := card{Name: "Redis", Path: "database/creds/cache-rw"}
	cl, creds, _, err := s.h.get()
	if err != nil {
		return c.fail("Redis 凭据尚未就绪", err)
	}
	c.lease(creds)
	total, err := cl.Incr(ctx, "demo:views").Result()
	if err != nil {
		return c.fail("Redis 写入失败", err)
	}
	mine, err := cl.Incr(ctx, "demo:views:"+pod).Result()
	if err != nil {
		return c.fail("Redis 写入失败", err)
	}
	c.Result = fmt.Sprintf("INCR demo:views → %d（本 Pod %d）", total, mine)
	return c
}

// ------------------------------------------------------------------ Couchbase

type couchbaseStore struct{ h *hotClient[*gocb.Cluster] }

func newCouchbaseStore(path, connStr string) *couchbaseStore {
	return &couchbaseStore{h: newHotClient("couchbase", path, func(c leaseCreds) (*gocb.Cluster, error) {
		// A new Cluster per identity: SetAuthenticator would not re-authenticate
		// connections that are already open.
		return gocb.Connect(connStr, gocb.ClusterOptions{
			Authenticator: gocb.PasswordAuthenticator{Username: c.Username, Password: c.Password},
			TimeoutsConfig: gocb.TimeoutsConfig{
				ConnectTimeout: 5 * time.Second,
				KVTimeout:      3 * time.Second,
			},
		})
	}, func(c *gocb.Cluster) { _ = c.Close(nil) })}
}

func (s *couchbaseStore) visit(_ context.Context, pod string) card {
	c := card{Name: "Couchbase", Path: "database/creds/couchbase-app"}
	cluster, creds, _, err := s.h.get()
	if err != nil {
		return c.fail("Couchbase 凭据尚未就绪", err)
	}
	c.lease(creds)
	bucket := cluster.Bucket("demo")
	if err := bucket.WaitUntilReady(3*time.Second, nil); err != nil {
		return c.fail("Couchbase 连接失败", err)
	}
	col := bucket.DefaultCollection()
	res, err := col.Binary().Increment("views::"+pod, &gocb.IncrementOptions{Initial: 1, Delta: 1, Timeout: 3 * time.Second})
	if err != nil {
		return c.fail("Couchbase 写入失败", err)
	}
	c.Result = fmt.Sprintf("bucket demo，文档 views::%s 计数 %d", pod, res.Content())
	return c
}

// ------------------------------------------------------------------ ClickHouse

type clickhouseStore struct{ h *hotClient[clickhouse.Conn] }

func newClickhouseStore(path, addr string) *clickhouseStore {
	return &clickhouseStore{h: newHotClient("clickhouse", path, func(c leaseCreds) (clickhouse.Conn, error) {
		return clickhouse.Open(&clickhouse.Options{
			Addr:            []string{addr},
			Auth:            clickhouse.Auth{Database: "demo", Username: c.Username, Password: c.Password},
			DialTimeout:     3 * time.Second,
			MaxOpenConns:    2,
			MaxIdleConns:    1,
			ConnMaxLifetime: 30 * time.Second,
		})
	}, func(c clickhouse.Conn) { _ = c.Close() })}
}

func (s *clickhouseStore) visit(ctx context.Context, pod, path string) card {
	c := card{Name: "ClickHouse", Path: "database/creds/clickhouse-app"}
	conn, creds, _, err := s.h.get()
	if err != nil {
		return c.fail("ClickHouse 凭据尚未就绪", err)
	}
	c.lease(creds)
	// Many tiny inserts: let the server batch them (async insert).
	insertCtx := clickhouse.Context(ctx, clickhouse.WithSettings(clickhouse.Settings{
		"async_insert": 1, "wait_for_async_insert": 0,
	}))
	if err := conn.Exec(insertCtx, "INSERT INTO demo.page_views (pod, path, db_user) VALUES (?, ?, ?)", pod, path, creds.Username); err != nil {
		return c.fail("ClickHouse 写入失败", err)
	}
	var views, users uint64
	if err := conn.QueryRow(ctx,
		"SELECT count(), uniqExact(db_user) FROM demo.page_views WHERE ts > now() - INTERVAL 1 HOUR",
	).Scan(&views, &users); err != nil {
		return c.fail("ClickHouse 查询失败", err)
	}
	c.Result = fmt.Sprintf("最近 1 小时 %d 次访问，来自 %d 个不同的动态账号", views, users)
	return c
}

// ------------------------------------------------------------------ Kafka

// kafkaCert is the client certificate file. It is re-read on every TLS
// handshake (if it changed), so new connections always present the latest
// certificate; no client rebuild is needed for rotation.
type kafkaCert struct {
	path string

	mu      sync.Mutex
	modTime time.Time
	cert    *tls.Certificate
	info    kafkaCertFile
}

type kafkaCertFile struct {
	Certificate  string `json:"certificate"`
	PrivateKey   string `json:"private_key"`
	IssuingCA    string `json:"issuing_ca"`
	SerialNumber string `json:"serial_number"`
	Expiration   int64  `json:"expiration"`
}

func (k *kafkaCert) load() (*tls.Certificate, kafkaCertFile, error) {
	fi, err := os.Stat(k.path)
	if err != nil {
		return nil, kafkaCertFile{}, err
	}
	k.mu.Lock()
	defer k.mu.Unlock()
	if k.cert != nil && fi.ModTime().Equal(k.modTime) {
		return k.cert, k.info, nil
	}
	raw, err := os.ReadFile(k.path)
	if err != nil {
		return nil, kafkaCertFile{}, err
	}
	var f kafkaCertFile
	if err := json.Unmarshal(raw, &f); err != nil {
		return nil, kafkaCertFile{}, err
	}
	cert, err := tls.X509KeyPair([]byte(f.Certificate), []byte(f.PrivateKey))
	if err != nil {
		return nil, kafkaCertFile{}, err
	}
	k.cert, k.info, k.modTime = &cert, f, fi.ModTime()
	slog.Info("kafka client certificate loaded", "serial", f.SerialNumber, "not_after", time.Unix(f.Expiration, 0).UTC())
	return k.cert, f, nil
}

type event struct {
	Author string    `json:"author"`
	Body   string    `json:"body"`
	Pod    string    `json:"pod"`
	At     time.Time `json:"at"`
}

type kafkaStore struct {
	cert   *kafkaCert
	seed   string
	topic  string
	mu     sync.Mutex
	client *kgo.Client
	recent []event
	err    error
}

func newKafkaStore(path, seed, topic string) *kafkaStore {
	return &kafkaStore{cert: &kafkaCert{path: path}, seed: seed, topic: topic}
}

// run waits for the first certificate, then consumes the topic (no consumer
// group: every pod shows the latest events) until ctx is done.
func (s *kafkaStore) run(ctx context.Context) {
	var ca []byte
	for {
		_, f, err := s.cert.load()
		if err == nil {
			ca = []byte(f.IssuingCA)
			break
		}
		select {
		case <-ctx.Done():
			return
		case <-time.After(2 * time.Second):
		}
	}
	pool := x509.NewCertPool()
	pool.AppendCertsFromPEM(ca)
	tlsCfg := &tls.Config{
		MinVersion: tls.VersionTLS13,
		RootCAs:    pool,
		GetClientCertificate: func(*tls.CertificateRequestInfo) (*tls.Certificate, error) {
			c, _, err := s.cert.load()
			return c, err
		},
	}
	cl, err := kgo.NewClient(
		kgo.SeedBrokers(s.seed),
		kgo.DialTLSConfig(tlsCfg),
		kgo.ConsumeTopics(s.topic),
		kgo.ConsumeResetOffset(kgo.NewOffset().AtEnd().Relative(-5)),
		// Drop idle connections, so a revoked identity does not linger.
		kgo.ConnIdleTimeout(time.Minute),
	)
	if err != nil {
		s.setErr(err)
		return
	}
	s.mu.Lock()
	s.client = cl
	s.mu.Unlock()
	defer cl.Close()

	for ctx.Err() == nil {
		fetches := cl.PollFetches(ctx)
		if errs := fetches.Errors(); len(errs) > 0 && ctx.Err() == nil {
			s.setErr(errs[0].Err)
			time.Sleep(2 * time.Second)
			continue
		}
		fetches.EachRecord(func(r *kgo.Record) {
			var e event
			if json.Unmarshal(r.Value, &e) == nil {
				s.mu.Lock()
				s.recent = append([]event{e}, s.recent...)
				if len(s.recent) > 5 {
					s.recent = s.recent[:5]
				}
				s.err = nil
				s.mu.Unlock()
			}
		})
	}
}

func (s *kafkaStore) setErr(err error) {
	slog.Error("kafka", "err", err)
	s.mu.Lock()
	s.err = err
	s.mu.Unlock()
}

func (s *kafkaStore) publish(ctx context.Context, e event) error {
	s.mu.Lock()
	cl := s.client
	s.mu.Unlock()
	if cl == nil {
		return errors.New("kafka client not ready")
	}
	v, _ := json.Marshal(e)
	err := cl.ProduceSync(ctx, &kgo.Record{Topic: s.topic, Key: []byte(e.Pod), Value: v}).FirstErr()
	s.mu.Lock()
	s.err = err // shown on the card; cleared by the next success
	s.mu.Unlock()
	return err
}

func (s *kafkaStore) view() (card, []event) {
	c := card{Name: "Kafka", Path: "pki-kafka/issue/demo-app"}
	_, f, err := s.cert.load()
	if err != nil {
		return c.fail("Kafka 证书尚未就绪", err), nil
	}
	c.User = "CN=demo-app · serial " + f.SerialNumber
	c.Expires = time.Unix(f.Expiration, 0).UTC().Format(time.RFC3339)
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.err != nil {
		slog.Error("kafka", "err", s.err)
		c.Error = "Kafka 暂不可用"
	}
	c.Result = fmt.Sprintf("topic %s，最近 %d 条事件", s.topic, len(s.recent))
	return c, append([]event(nil), s.recent...)
}
