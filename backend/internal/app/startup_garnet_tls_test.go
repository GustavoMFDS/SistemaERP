package app

import (
	"context"
	"crypto/tls"
	"crypto/x509"
	"errors"
	"io"
	"log"
	"net"
	"net/http"
	"net/http/httptest"
	"testing"
	"time"

	"github.com/redis/go-redis/v9"
)

func TestGarnetStartupTLSContextDeadline(t *testing.T) {
	ln, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()
	opts := &redis.Options{TLSConfig: &tls.Config{MinVersion: tls.VersionTLS12}, DialTimeout: 3 * time.Second}
	configureLocalRedisStartupDialer(opts)
	ctx, cancel := context.WithTimeout(context.Background(), 150*time.Millisecond)
	defer cancel()
	start := time.Now()
	conn, err := opts.Dialer(ctx, "tcp", ln.Addr().String())
	if conn != nil {
		conn.Close()
	}
	if !errors.Is(err, context.DeadlineExceeded) || time.Since(start) > 2*time.Second {
		t.Fatalf("TLS handshake did not honor request deadline: %v", err)
	}
	if startupPingTransient(err, false) || redisStartupPingFailureKind(err) != "deadline" {
		t.Fatal("deadline must not become a retryable transport failure")
	}
}

func TestGarnetStartupTLSIdentity(t *testing.T) {
	server := httptest.NewUnstartedServer(http.HandlerFunc(func(http.ResponseWriter, *http.Request) {}))
	server.Config.ErrorLog = log.New(io.Discard, "", 0)
	server.StartTLS()
	defer server.Close()
	roots := x509.NewCertPool()
	roots.AddCert(server.Certificate())
	for _, tc := range []struct {
		name  string
		roots *x509.CertPool
		host  string
		valid bool
	}{
		{"pinned", roots, "127.0.0.1", true},
		{"wrong-host", roots, "unrelated.invalid", false},
		{"untrusted", x509.NewCertPool(), "127.0.0.1", false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			cfg := &tls.Config{RootCAs: tc.roots, ServerName: tc.host, MinVersion: tls.VersionTLS12}
			opts := &redis.Options{TLSConfig: cfg, DialTimeout: time.Second}
			configureLocalRedisStartupDialer(opts)
			ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
			defer cancel()
			conn, err := opts.Dialer(ctx, "tcp", server.Listener.Addr().String())
			if conn != nil {
				conn.Close()
			}
			if tc.valid {
				if err != nil {
					t.Fatalf("verified TLS rejected: %v", err)
				}
			} else {
				var cert *tls.CertificateVerificationError
				if !errors.As(err, &cert) || startupPingTransient(err, false) || redisStartupPingFailureKind(err) != "certificate-validation" {
					t.Fatalf("invalid certificate must fail closed: %v", err)
				}
			}
			if opts.TLSConfig != cfg || cfg.InsecureSkipVerify {
				t.Fatal("TLS policy changed")
			}
		})
	}
}

func TestGarnetStartupDialerPreservesExplicitPolicy(t *testing.T) {
	sentinel := errors.New("custom dialer")
	opts := &redis.Options{TLSConfig: &tls.Config{MinVersion: tls.VersionTLS12}, Dialer: func(context.Context, string, string) (net.Conn, error) { return nil, sentinel }}
	configureLocalRedisStartupDialer(opts)
	if _, err := opts.Dialer(context.Background(), "tcp", "127.0.0.1:1"); err != sentinel {
		t.Fatal("explicit dialer was replaced")
	}
	plain := &redis.Options{}
	configureLocalRedisStartupDialer(plain)
	if plain.Dialer != nil {
		t.Fatal("non-TLS default was replaced")
	}
}

func TestLocalGarnetTransportScope(t *testing.T) {
	for _, tc := range []struct {
		name, addr, network string
		tls, bounded        bool
	}{
		{"local TLS", "localhost:64325", "tcp", true, true},
		{"IPv4 TLS", "127.0.0.1:64325", "tcp4", true, true},
		{"IPv6 TLS", "[::1]:64325", "tcp6", true, true},
		{"remote TLS", "cache.example.invalid:6379", "tcp", true, false},
		{"local plaintext", "localhost:6379", "tcp", false, false},
		{"non-TCP", "localhost:6379", "unix", true, false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			opts := &redis.Options{Addr: tc.addr, Network: tc.network, PoolSize: 8, MaxActiveConns: 12, Username: "synthetic", Password: "synthetic", MaxRetries: -1, ContextTimeoutEnabled: true, ReadTimeout: time.Second}
			if tc.tls {
				opts.TLSConfig = &tls.Config{MinVersion: tls.VersionTLS12}
			}
			originalTLS := opts.TLSConfig
			configureLocalGarnetTransport(opts)
			wantPool, wantActive := 8, 12
			if tc.bounded {
				wantPool, wantActive = 1, 1
			}
			if opts.PoolSize != wantPool || opts.MaxActiveConns != wantActive || opts.TLSConfig != originalTLS || opts.Username != "synthetic" || opts.Password != "synthetic" || opts.MaxRetries != -1 || !opts.ContextTimeoutEnabled || opts.ReadTimeout != time.Second {
				t.Fatal("unexpected local transport policy or unrelated option change")
			}
		})
	}
	configureLocalGarnetTransport(nil)
}

func TestInstalledLocalStartupScope(t *testing.T) {
	for _, tc := range []struct {
		name, goos, web, migrations string
		prod, want                  bool
	}{
		{"installed Windows", "windows", "web", "migrations", true, true},
		{"Linux", "linux", "web", "migrations", true, false},
		{"development", "windows", "web", "migrations", false, false},
		{"API only", "windows", "", "migrations", true, false},
		{"missing migrations", "windows", "web", " ", true, false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			if got := installedLocalStartup(tc.goos, tc.prod, tc.web, tc.migrations); got != tc.want {
				t.Fatalf("installed scope = %v, want %v", got, tc.want)
			}
		})
	}
}

func TestInstalledLocalRedisTransportPolicy(t *testing.T) {
	for _, tc := range []struct {
		name, network, addr            string
		installed, tls, local, bounded bool
	}{
		{"installed loopback TLS", "tcp", "127.0.0.1:6379", true, true, true, true},
		{"installed IPv6 TLS", "tcp6", "[::1]:6379", true, true, true, true},
		{"installed plaintext", "tcp", "localhost:6379", true, false, true, false},
		{"remote TLS", "tcp", "cache.example.invalid:6379", true, true, false, false},
		{"non-installed", "tcp", "localhost:6379", false, true, false, false},
		{"non-TCP", "unix", "localhost:6379", true, true, false, false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			opts := &redis.Options{
				Addr: tc.addr, Network: tc.network,
				PoolSize: 8, MaxActiveConns: 12,
				Username: "synthetic", Password: "synthetic",
				MaxRetries: -1, ReadTimeout: time.Second, DialTimeout: 2 * time.Second,
			}
			if tc.tls {
				opts.TLSConfig = &tls.Config{MinVersion: tls.VersionTLS12, ServerName: "localhost"}
			}
			originalTLS := opts.TLSConfig
			if got := configureInstalledLocalRedisTransport(tc.installed, opts); got != tc.local {
				t.Fatalf("local policy = %v, want %v", got, tc.local)
			}
			wantPool, wantActive := 8, 12
			if tc.bounded {
				wantPool, wantActive = 1, 1
			}
			if opts.ContextTimeoutEnabled != tc.local || (opts.Dialer != nil) != tc.bounded ||
				opts.PoolSize != wantPool || opts.MaxActiveConns != wantActive ||
				opts.TLSConfig != originalTLS || opts.Username != "synthetic" || opts.Password != "synthetic" ||
				opts.MaxRetries != -1 || opts.ReadTimeout != time.Second || opts.DialTimeout != 2*time.Second {
				t.Fatal("unexpected scope or change to existing transport security policy")
			}
			if originalTLS != nil && (originalTLS.InsecureSkipVerify || originalTLS.ServerName != "localhost") {
				t.Fatal("TLS identity policy changed")
			}
		})
	}
	if configureInstalledLocalRedisTransport(true, nil) {
		t.Fatal("nil options accepted")
	}
}
